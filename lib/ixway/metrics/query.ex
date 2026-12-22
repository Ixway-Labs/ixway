defmodule Ixway.Metrics.Query do
  @moduledoc """
  The query feed into `Ixway.Metrics` (ADR-0068): every run of the query
  surface, folded from the `[:ixway, :query, :run]` telemetry
  `Ixway.Query.Executor` emits.

  Three names, chosen once (ADR-0019: `/metrics` names are a
  compatibility surface): `ixway_query_runs_total{entity,outcome}`,
  `ixway_query_run_seconds` (a histogram of completed runs — `ok`,
  `timeout` and `error`; a `busy` refusal took no time and is not
  observed) and `ixway_query_rows_total{entity}`. Labels are bounded:
  the entity is one of the model's, the outcome one of four. Nothing here
  is labelled by user, result or query.
  """

  alias Ixway.Metrics

  @handler_id "ixway-metrics-query"

  @doc "Attaches the feed. Idempotent, like the other feeds'."
  @spec attach() :: :ok
  def attach do
    :telemetry.detach(@handler_id)
    :telemetry.attach(@handler_id, [:ixway, :query, :run], &__MODULE__.handle_event/4, nil)
    :ok
  end

  @doc false
  @spec handle_event(
          event :: [atom()],
          measurements :: map(),
          metadata :: map(),
          config :: term()
        ) :: :ok | nil
  def handle_event([:ixway, :query, :run], measurements, metadata, _config) do
    entity = Atom.to_string(metadata.entity)
    outcome = Atom.to_string(metadata.outcome)

    Metrics.inc("ixway_query_runs_total", entity: entity, outcome: outcome)

    if metadata.outcome != :busy do
      seconds = System.convert_time_unit(measurements.duration, :native, :microsecond) / 1_000_000
      Metrics.observe("ixway_query_run_seconds", [], seconds)
    end

    if measurements.rows > 0 do
      Metrics.inc("ixway_query_rows_total", [entity: entity], measurements.rows)
    end
  end
end
