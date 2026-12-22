defmodule Ixway.Metrics.Gateway do
  @moduledoc """
  The gateway feed into `Ixway.Metrics`: telemetry handlers over the events
  the request path already fires.

  Nothing new is emitted for these. The settled-request handler runs in the
  request process, attached to the same
  `[:ixway, :gateway, :request, :settled]` event `Ixway.Observe.Pipeline`
  subscribes to, after the last byte has reached the client — the same
  position, and the same cost class (a bounded number of atomic increments),
  as the pipeline's own `cast`.

  One event exists for this feed alone: `[:ixway, :gateway, :refused]`, fired
  by the plug's refusal branches and nowhere else, so a request that is served
  never pays for it. It counts refusals that write no ledger row (an
  unauthenticated sender must not be able to write to the ledger) beside the
  ones that do.

  `mix bench.overhead` deliberately does **not** detach this handler the way
  it detaches the observation pipeline's. The pipeline needs a database and
  is measured by its own telemetry; this is unconditional request-path work
  that ships, so it belongs inside the ratchet's measurement.
  """

  alias Ixway.Metrics
  alias Ixway.Observe.Envelope

  alias Ixway.Routing.Intelligence.Telemetry, as: SystemOneTelemetry

  @handler_id "ixway-metrics-gateway"

  # `{metric name, [{exposed label, metadata key}]}`. The two names are kept
  # separate because the emitting event's vocabulary is not the exposition's:
  # the diversion event carries `backend_id`, and every metric here labels a
  # backend `backend`, so a scrape stays joinable across metrics.
  @counter_events %{
    [:ixway, :gateway, :shed] => {"ixway_gateway_shed_total", [{:reason, :reason}]},
    [:ixway, :gateway, :refused] => {"ixway_gateway_refusals_total", [{:reason, :reason}]},
    [:ixway, :gateway, :diverted] => {"ixway_gateway_diverted_total", [{:backend, :backend_id}]},
    [:ixway, :gateway, :body_rewrite_fallback] =>
      {"ixway_gateway_body_rewrite_fallback_total", []},
    [:ixway, :gateway, :identity_truncated] => {"ixway_gateway_identity_truncated_total", []},
    [:ixway, :egress, :copy_truncated] => {"ixway_egress_copy_truncated_total", []},
    [:ixway, :egress, :translation_loss] =>
      {"ixway_egress_translation_loss_total", [{:dropped, :dropped}]},
    [:ixway, :shape, :retrieve] => {"ixway_shape_retrieve_total", [{:outcome, :outcome}]},
    [:ixway, :shape, :lossy_rejected] =>
      {"ixway_shape_lossy_rejected_total", [{:family, :family}, {:reason, :reason}]},
    [:ixway, :observe, :envelope_dropped] =>
      {"ixway_observe_envelope_dropped_total", [{:reason, :reason}]},
    [:ixway, :observe, :envelope_degraded] => {"ixway_observe_envelope_degraded_total", []}
  }

  @doc "The telemetry handler id, exported so a bench or test can detach it by name."
  @spec handler_id() :: String.t()
  def handler_id, do: @handler_id

  @doc "Attaches every handler this feed owns. Idempotent."
  @spec attach() :: :ok
  def attach do
    :telemetry.detach(@handler_id)

    :telemetry.attach_many(
      @handler_id,
      [Ixway.Observe.event() | Map.keys(@counter_events)],
      &__MODULE__.handle_event/4,
      nil
    )
  end

  @doc false
  @spec handle_event(
          event :: [atom()],
          measurements :: map(),
          metadata :: map(),
          config :: term()
        ) :: :ok
  def handle_event(event, measurements, metadata, config)

  def handle_event(
        [:ixway, :gateway, :request, :settled],
        _measurements,
        %{envelope: envelope},
        _config
      ) do
    record(envelope)
  end

  def handle_event(event, _measurements, metadata, _config) do
    {name, label_keys} = Map.fetch!(@counter_events, event)
    Metrics.inc(name, labels_from(metadata, label_keys))
  end

  @doc """
  Folds one settled envelope into the registry.

  Public so the exposition tests can drive it with a hand-built envelope
  instead of a live request — the numbers are the same either way, and a
  golden scrape assembled from real envelopes is the only kind worth pinning.
  """
  @spec record(Envelope.t()) :: :ok
  def record(%Envelope{} = envelope) do
    path = to_string(envelope.egress_path || :passthrough)

    Metrics.inc("ixway_gateway_requests_total",
      ingress_dialect: to_string(envelope.ingress_dialect),
      egress_path: path,
      backend: envelope.backend_id || "none",
      status: to_string(envelope.status)
    )

    if envelope.http_status do
      Metrics.inc("ixway_gateway_upstream_responses_total",
        backend: envelope.backend_id || "none",
        code: status_class(envelope.http_status)
      )
    end

    if envelope.stream, do: Metrics.inc("ixway_gateway_streams_total", egress_path: path)

    SystemOneTelemetry.routing(envelope.routing_decision)
    observe_added_ttft(envelope, path)
    observe_upstream_ttft(envelope, path)
    observe_duration(envelope, path)
    observe_relay(envelope, path)

    :ok
  end

  # ADR-0014 metric 1: everything the gateway did before the upstream call —
  # auth, budget, routing, and reading the request body. The body read is the
  # honest caveat and is stated in the metric's own HELP: a client uploading
  # a megabyte over a slow link inflates this, and the paired bench (where
  # the client is local) is the number that isolates the gateway.
  defp observe_added_ttft(
         %Envelope{requested_at: %DateTime{} = from, upstream_started_at: %DateTime{} = to},
         path
       ) do
    Metrics.observe("ixway_gateway_added_ttft_seconds", [egress_path: path], seconds(from, to))
  end

  defp observe_added_ttft(_envelope, _path), do: :ok

  defp observe_upstream_ttft(
         %Envelope{upstream_started_at: %DateTime{} = from, first_byte_at: %DateTime{} = to},
         path
       ) do
    Metrics.observe("ixway_gateway_upstream_ttft_seconds", [egress_path: path], seconds(from, to))
  end

  defp observe_upstream_ttft(_envelope, _path), do: :ok

  defp observe_duration(
         %Envelope{requested_at: %DateTime{} = from, completed_at: %DateTime{} = to},
         path
       ) do
    Metrics.observe(
      "ixway_gateway_request_duration_seconds",
      [egress_path: path],
      seconds(from, to)
    )
  end

  defp observe_duration(_envelope, _path), do: :ok

  # Two shapes from one measurement, because they answer different questions
  # and only one of them can answer either exactly. The histogram's
  # observation is this response's *mean* per-chunk relay cost, so its
  # quantiles rank responses; the counter pair is exact for the fleet mean.
  # Reporting only the histogram would invite reading a per-chunk p99 off
  # something that is not a per-chunk distribution.
  defp observe_relay(%Envelope{relay: %{us: us, chunks: chunks}}, path) when chunks > 0 do
    Metrics.observe(
      "ixway_gateway_relay_seconds_per_chunk",
      [egress_path: path],
      us / chunks / 1_000_000
    )

    Metrics.add_micro("ixway_gateway_relay_seconds_total", [egress_path: path], us / 1_000_000)
    Metrics.inc("ixway_gateway_relay_chunks_total", [egress_path: path], chunks)
  end

  defp observe_relay(_envelope, _path), do: :ok

  defp seconds(%DateTime{} = from, %DateTime{} = to) do
    max(DateTime.diff(to, from, :microsecond), 0) / 1_000_000
  end

  defp status_class(status) when is_integer(status), do: "#{div(status, 100)}xx"

  defp labels_from(metadata, pairs) do
    for {label, key} <- pairs, do: {label, metadata |> Map.get(key, "unknown") |> to_string()}
  end
end
