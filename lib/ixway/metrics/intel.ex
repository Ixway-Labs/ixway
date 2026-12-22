defmodule Ixway.Metrics.Intel do
  @moduledoc """
  The intel feed into `Ixway.Metrics`: fingerprint derivation,
  serving inference and lifecycle, ladder decisions, and sidecar
  contribution outcomes, folded from the `[:ixway, :intel, *]` telemetry the
  intel tier already emits.

  Same posture as the other feeds: node-local counters, bounded labels
  (rung × tier and small closed enums — never a model or session), ETS
  writes only, and a missing table is a no-op rather than a crashed worker.
  """

  alias Ixway.Metrics

  @handler_id "ixway-metrics-intel"

  @events [
    [:ixway, :intel, :inference],
    [:ixway, :intel, :inference_stop],
    [:ixway, :intel, :fingerprinted],
    [:ixway, :intel, :ladder],
    [:ixway, :intel, :contributed],
    [:ixway, :intel, :contribution_failed],
    [:ixway, :intel, :serving_up],
    [:ixway, :intel, :serving_failed]
  ]

  @doc "Attaches the feed. Idempotent, like the gateway feed's."
  @spec attach() :: :ok
  def attach do
    :telemetry.detach(@handler_id)
    :telemetry.attach_many(@handler_id, @events, &__MODULE__.handle_event/4, nil)
    :ok
  end

  @doc false
  @spec handle_event(
          event :: [atom()],
          measurements :: map(),
          metadata :: map(),
          config :: term()
        ) :: :ok
  def handle_event([:ixway, :intel, :inference], %{count: _n}, _metadata, _config) do
    Metrics.inc("ixway_intel_inference_total")
  end

  def handle_event([:ixway, :intel, :inference_stop], measurements, _metadata, _config) do
    Metrics.observe("ixway_intel_inference_seconds", [], measurements.duration_ms / 1_000)
  end

  def handle_event([:ixway, :intel, :fingerprinted], %{count: n}, _metadata, _config) do
    Metrics.inc("ixway_intel_fingerprints_total", [], n)
  end

  def handle_event([:ixway, :intel, :ladder], %{count: n}, metadata, _config) do
    Metrics.inc(
      "ixway_intel_ladder_total",
      [rung: Atom.to_string(metadata.rung), tier: Atom.to_string(metadata.tier)],
      n
    )
  end

  def handle_event([:ixway, :intel, :contributed], %{count: n}, _metadata, _config) do
    Metrics.inc("ixway_intel_contributions_total", [outcome: "sent"], n)
  end

  def handle_event([:ixway, :intel, :contribution_failed], %{count: n}, _metadata, _config) do
    Metrics.inc("ixway_intel_contributions_total", [outcome: "failed"], n)
  end

  def handle_event([:ixway, :intel, :serving_up], %{count: n}, _metadata, _config) do
    Metrics.inc("ixway_intel_serving_events_total", [event: "up"], n)
  end

  def handle_event([:ixway, :intel, :serving_failed], %{count: n}, _metadata, _config) do
    Metrics.inc("ixway_intel_serving_events_total", [event: "failed"], n)
  end
end
