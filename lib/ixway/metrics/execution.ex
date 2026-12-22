defmodule Ixway.Metrics.Execution do
  @moduledoc "Low-cardinality counters for the external execution-telemetry lane."

  alias Ixway.Metrics

  @handler_id "ixway-metrics-execution"
  @events [
    [:ixway, :execution, :span],
    [:ixway, :execution, :sampling],
    [:ixway, :execution, :ingest],
    [:ixway, :execution, :batch],
    [:ixway, :execution, :export]
  ]

  @doc "Subscribes execution counters to the span, sampling, ingestion and export events."
  @spec attach() :: :ok
  def attach do
    :telemetry.detach(@handler_id)
    :telemetry.attach_many(@handler_id, @events, &__MODULE__.handle_event/4, nil)
  end

  @doc false
  @spec handle_event(
          event :: [atom()],
          measurements :: map(),
          metadata :: map(),
          config :: term()
        ) :: :ok
  def handle_event([:ixway, :execution, :span], measurements, metadata, _config),
    do:
      Metrics.inc(
        "ixway_execution_spans_total",
        [event: to_string(metadata.event)],
        measurements.count
      )

  def handle_event([:ixway, :execution, :sampling], measurements, metadata, _config),
    do:
      Metrics.inc(
        "ixway_execution_sampling_total",
        [
          retention: to_string(metadata.retention),
          content: to_string(metadata.content),
          reason: to_string(metadata.reason)
        ],
        measurements.count
      )

  def handle_event([:ixway, :execution, :ingest], measurements, metadata, _config),
    do:
      Metrics.inc(
        "ixway_execution_ingest_batches_total",
        [outcome: to_string(metadata.outcome)],
        measurements.count
      )

  def handle_event([:ixway, :execution, :batch], measurements, metadata, _config),
    do:
      Metrics.inc(
        "ixway_execution_ingest_batches_total",
        [outcome: to_string(metadata.event)],
        measurements.count
      )

  def handle_event([:ixway, :execution, :export], measurements, metadata, _config),
    do:
      Metrics.inc(
        "ixway_execution_exports_total",
        [outcome: to_string(metadata.event)],
        measurements.count
      )
end
