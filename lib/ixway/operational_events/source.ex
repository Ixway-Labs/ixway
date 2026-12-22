defmodule Ixway.OperationalEvents.Source do
  @moduledoc false

  alias Ixway.Observe.Envelope

  @events [
    [:ixway, :gateway, :refused],
    [:ixway, :gateway, :shed],
    [:ixway, :gateway, :request, :settled],
    [:ixway, :observe, :envelope_dropped],
    [:ixway, :observe, :envelope_degraded],
    [:ixway, :observe, :side_effect_failed],
    [:ixway, :repo, :query],
    [:ixway, :query_repo, :query],
    [:oban, :job, :exception]
  ]

  @refusals ~w(auth authority_unavailable budget qualification model profile rpm tpm)
  @shed_reasons ~w(gateway_draining node_saturated observe_backlog)a
  @observation_stages ~w(storage capture_prepare blocks captures mcp_servers derive rollup receipt)a
  @sql_pressure System.convert_time_unit(25, :millisecond, :native)

  @doc "Lists the Telemetry events the operational exporter subscribes to."
  @spec events() :: [[atom()]]
  def events, do: @events

  @doc "Maps an eligible event to a bounded severity, reason and count for export."
  @spec classify([atom()], map(), map()) ::
          {String.t(), integer(), String.t(), pos_integer()} | nil
  def classify([:ixway, :gateway, :refused], _, %{reason: reason}),
    do: event("gateway.refused", 13, known(reason, @refusals))

  def classify([:ixway, :gateway, :shed], _, %{reason: reason}),
    do: event("gateway.shed", 13, known(reason, @shed_reasons))

  def classify([:ixway, :gateway, :request, :settled], _, %{envelope: %Envelope{} = envelope}),
    do: gateway_failure(envelope)

  def classify([:ixway, :observe, :envelope_dropped], %{count: count}, _)
      when is_integer(count) and count > 0,
      do: {"observe.dropped", 17, "envelope", min(count, 1_000_000)}

  def classify([:ixway, :observe, :envelope_degraded], _, _),
    do: event("observe.degraded", 13, "envelope")

  def classify([:ixway, :observe, :side_effect_failed], _, %{stage: stage}),
    do: event("observe.failed", 17, known(stage, @observation_stages))

  def classify([:ixway, repo, :query], measurements, metadata) when repo in [:repo, :query_repo],
    do: database_event(measurements, metadata, if(repo == :repo, do: "primary", else: "query"))

  def classify([:oban, :job, :exception], _, _), do: event("worker.failed", 17, "oban")
  def classify(_, _, _), do: nil

  defp gateway_failure(%Envelope{status: :upstream_error, interrupted: true}),
    do: event("gateway.upstream_interrupted", 13, "stream")

  defp gateway_failure(%Envelope{status: :upstream_error}),
    do: event("gateway.upstream_failed", 13, "upstream")

  defp gateway_failure(%Envelope{status: :gateway_error, http_status: status})
       when status in [502, 504],
       do: event("gateway.transport_failed", 13, "upstream")

  defp gateway_failure(_), do: nil

  defp database_event(_, %{result: {:error, _}}, pool),
    do: event("database.query_failed", 17, pool)

  defp database_event(%{queue_time: time}, _, pool)
       when is_integer(time) and time >= @sql_pressure,
       do: event("database.checkout_slow", 13, pool)

  defp database_event(_, _, _), do: nil

  defp event(code, severity, category), do: {code, severity, category, 1}

  defp known(value, allowed) do
    if value in allowed, do: to_string(value), else: "other"
  end
end
