defmodule Ixway.Efficiency.Purge do
  @moduledoc """
  Deletes stored detection results after the organization turns detection off
  (ADR-0305): findings with their occurrences, assessments, comparisons and
  reviews, then recommendations, runs and scan history.

  Saving the setting queues this in the same transaction. The hourly dispatch
  also queues it whenever detection is off and results remain, which covers an
  installation that turns detection off through its environment. Reads stop with
  the setting itself and do not wait for the deletion.

  A purge deletes everything created before it was requested, in bounded
  batches. It finishes even when detection is turned on again first. Until it
  has, `Ixway.Efficiency.Dispatch` starts nothing and
  `Ixway.Efficiency.Detection.storable?/1` refuses every new result, so turning
  detection off twice in a row needs no second deletion. A failing deletion is
  retried at least hourly for weeks rather than given up, because giving up
  would let new results join the old ones. `overdue_since/1` lets the
  Data & Privacy settings page tell an owner or security admin about it.
  """
  use Oban.Worker,
    queue: :efficiency,
    max_attempts: 1_000,
    unique: [
      period: :infinity,
      fields: [:worker],
      states: [:available, :scheduled, :executing, :retryable]
    ]

  import Ecto.Query
  alias Ixway.Efficiency.{Detection, Finding, Issue, Run, Scan, Schedule}
  alias Ixway.Repo

  @pending ~w(available scheduled executing retryable)
  @batch 200
  @budget_ms 20_000
  @overdue_seconds 3_600

  @doc "Queues deletion of every result that exists now."
  @spec request() :: :ok
  def request do
    %{"before" => DateTime.to_iso8601(DateTime.utc_now())} |> new() |> Oban.insert!()
    :ok
  end

  @doc "Queues deletion only when results remain, for the recurring check."
  @spec request_if_stored() :: :ok
  def request_if_stored do
    if Enum.any?([Finding, Issue, Run, Scan], &Repo.exists?/1), do: request(), else: :ok
  end

  @doc "Whether a requested deletion has not finished."
  @spec pending?() :: boolean()
  def pending? do
    worker = Oban.Worker.to_string(__MODULE__)
    Repo.exists?(from j in Oban.Job, where: j.worker == ^worker and j.state in ^@pending)
  end

  @doc """
  When the unfinished deletion was requested, if that is over an hour ago; nil
  otherwise. It covers a deletion that keeps failing and one no worker picks up.
  """
  @spec overdue_since(now :: DateTime.t()) :: DateTime.t() | nil
  def overdue_since(now \\ DateTime.utc_now()) do
    worker = Oban.Worker.to_string(__MODULE__)
    cutoff = DateTime.add(now, -@overdue_seconds)

    Repo.one(
      from j in Oban.Job,
        where: j.worker == ^worker and j.state in ^@pending and j.inserted_at <= ^cutoff,
        select: min(j.inserted_at)
    )
  end

  @impl Oban.Worker
  def timeout(_job), do: 60_000

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}), do: min(15 * attempt * attempt, 3_600)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"before" => raw}}) do
    {:ok, before, _} = DateTime.from_iso8601(raw)
    restart_schedules(before)

    if sweep(before, System.monotonic_time(:millisecond) + @budget_ms) do
      Detection.audit(:efficiency_purge, nil)
      :ok
    else
      {:snooze, 1}
    end
  end

  # A scan started under an earlier revision stops, and the next one after
  # detection returns reads the whole retained window.
  defp restart_schedules(before) do
    Repo.update_all(from(s in Schedule, where: s.updated_at <= ^before),
      inc: [revision: 1],
      set: [last_incremental_end: nil, last_refresh_at: nil, updated_at: DateTime.utc_now()]
    )
  end

  # Findings first: removing runs or issues before them would update or delete
  # the same rows twice through their foreign keys.
  defp sweep(before, deadline) do
    Enum.all?([Finding, Issue, Run, Scan], &drain(&1, before, deadline))
  end

  defp drain(schema, before, deadline) do
    ids = from r in schema, where: r.inserted_at <= ^before, limit: @batch, select: r.id
    {count, _} = Repo.delete_all(from r in schema, where: r.id in subquery(ids))

    cond do
      count < @batch -> true
      System.monotonic_time(:millisecond) >= deadline -> false
      true -> drain(schema, before, deadline)
    end
  end
end
