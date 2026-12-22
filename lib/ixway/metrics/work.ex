defmodule Ixway.Metrics.Work do
  @moduledoc """
  Content-free SQL and background-work diagnostics in the existing bounded registry.

  Handlers consume existing telemetry, without IO, messages or retained event
  metadata. Pool, stage, queue, worker class and outcome labels have finite
  vocabularies. Missing timing is counted separately, never observed as zero.
  These node-local counters reset with the registry and are not durable receipt,
  billing or derivation-completion authority.
  """
  alias Ixway.Metrics

  @handler "ixway-metrics-work"
  @events [
    [:ixway, :repo, :query],
    [:ixway, :query_repo, :query],
    [:oban, :job, :stop],
    [:oban, :job, :exception]
  ]
  @queues ~w(default efficiency derive intel route_advisory system_one inference_batch extract)
  @workers %{
    "Ixway.Observe.Derive" => "derive",
    "Ixway.Observe.DeriveBatch" => "derive_batch",
    "Ixway.Observe.TokenizeWorker" => "tokenize",
    "Ixway.Observe.RepinWorker" => "repin"
  }

  @doc "Subscribes to database query and background job timing events."
  @spec attach() :: :ok
  def attach do
    :telemetry.detach(@handler)
    :ok = :telemetry.attach_many(@handler, @events, &__MODULE__.handle_event/4, nil)
  end

  @doc false
  @spec handle_event(
          event :: [atom()],
          measurements :: map(),
          metadata :: map(),
          config :: term()
        ) :: :ok
  def handle_event([:ixway, pool, :query], measurements, metadata, _)
      when pool in [:repo, :query_repo] do
    labels = [pool: if(pool == :repo, do: "primary", else: "query")]

    outcome =
      case metadata[:result] do
        {:ok, _} -> "ok"
        {:error, _} -> "error"
        _ -> "unknown"
      end

    Metrics.inc("ixway_sql_queries_total", labels ++ [outcome: outcome])

    for stage <- [:queue, :query, :total] do
      field =
        case stage do
          :queue -> :queue_time
          :query -> :query_time
          :total -> :total_time
        end

      observe("ixway_sql_seconds", labels ++ [stage: Atom.to_string(stage)], measurements[field])
    end

    :ok
  end

  def handle_event([:oban, :job, event], measurements, %{job: job} = metadata, _)
      when event in [:stop, :exception] do
    queue = if job.queue in @queues, do: job.queue, else: "other"
    labels = [queue: queue, worker: Map.get(@workers, job.worker, "other")]
    outcome = outcome(event, metadata[:state])
    Metrics.inc("ixway_jobs_finished_total", labels ++ [outcome: outcome])
    observe("ixway_job_seconds", labels ++ [stage: "run"], measurements[:duration])
    observe("ixway_job_seconds", labels ++ [stage: "wait"], measurements[:queue_time])
    :ok
  end

  defp outcome(:exception, _), do: "exception"

  defp outcome(:stop, state) when state in [:success, :failure, :cancelled, :discard, :snoozed],
    do: Atom.to_string(state)

  defp outcome(_, _), do: "unknown"

  defp observe(name, labels, value) when is_integer(value) and value >= 0 do
    seconds = System.convert_time_unit(value, :native, :microsecond) / 1_000_000
    Metrics.observe(name, labels, seconds)
  end

  defp observe(name, labels, _),
    do: Metrics.inc(name <> "_missing_total", labels)
end
