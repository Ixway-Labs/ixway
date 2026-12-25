defmodule Ixway.Efficiency.Dispatch do
  @moduledoc """
  Starts recurring scans only where something changed (ADR-0304).

  Every hour, each analyzed project with new requests gets one incremental scan
  per finding type. The scan starts an hour before the last completed one ended,
  which catches requests that were still running or being processed then.

  Every night, a refresh covers what that overlap missed: requests processed
  more than an hour after they arrived, including ones processed again later.
  It restarts from the earliest such request, not from the start of the retained
  window, and a project without one starts nothing. A new method version has no
  completed scan of its own, so it reads the whole retained window once.

  An idle project costs a few indexed reads: no lock, no scan and no audit
  entry. Both passes resume a scan whose job retries ran out.
  """
  require Logger
  import Ecto.Query
  alias Ixway.Efficiency.{Detection, Method, Purge, Scan, Scans, Schedule}
  alias Ixway.Repo

  @batch 100
  @active ~w(pending running)
  @overlap_seconds 3600
  @window_days 30

  @doc "Dispatches at most 100 projects, returning the project ID to continue after."
  @spec run(mode :: String.t(), after_id :: String.t() | nil, now :: DateTime.t()) ::
          String.t() | nil
  def run(mode, after_id \\ nil, now \\ DateTime.utc_now())
      when mode in ~w(incremental refresh) do
    cond do
      Detection.mode() == "off" ->
        Purge.request_if_stored()
        nil

      # Results an earlier switch-off is still deleting must not be rebuilt
      # underneath it.
      Purge.pending?() ->
        nil

      true ->
        ids = Detection.projects(after_id, @batch + 1)
        ids |> Enum.take(@batch) |> Enum.each(&project(&1, mode, now))
        if length(ids) > @batch, do: Enum.at(ids, @batch - 1)
    end
  end

  # Most projects are idle at any hour, so look before taking the lock.
  defp project(id, mode, now) do
    schedule = Repo.get_by(Schedule, project_id: id)
    plan = plan(id, schedule, mode, now)

    for {:resume, scan} <- plan, do: Scans.enqueue_page!(scan)
    if Enum.any?(plan, &match?({:start, _, _}, &1)), do: start(id, mode, now)
    :ok
  rescue
    error in [Postgrex.Error, DBConnection.ConnectionError] ->
      Logger.warning("efficiency dispatch deferred: #{Scans.database_error(error)}")
      :ok
  end

  defp start(id, mode, now) do
    Detection.commit(id, fn ->
      Repo.insert!(%Schedule{project_id: id},
        on_conflict: :nothing,
        conflict_target: :project_id
      )

      schedule = Repo.one!(from s in Schedule, where: s.project_id == ^id, lock: "FOR UPDATE")

      started =
        for {:start, method, from} <- plan(id, schedule, mode, now),
            do: Scans.start!(schedule, method, mode, now, from)

      if started != [], do: Detection.audit(:efficiency_dispatch, id)
      :ok
    end)
  end

  defp plan(id, schedule, mode, now) do
    window = DateTime.add(now, -@window_days, :day)
    active = active(schedule, mode)
    completed = completed(schedule)

    Enum.flat_map(Method.all(), fn method ->
      type = method.type_id()

      case {active[type], completed[{type, method.method_version()}]} do
        {%Scan{} = scan, _} -> [{:resume, scan}]
        {nil, done} -> next(mode, id, method, done, window, now)
      end
    end)
  end

  defp next("incremental", id, method, nil, window, now) do
    if activity?(id, window, now), do: [{:start, method, window}], else: []
  end

  defp next("incremental", id, method, %{until: until}, _window, now) do
    if activity?(id, until, now),
      do: [{:start, method, DateTime.add(until, -@overlap_seconds)}],
      else: []
  end

  # The hourly pass still owes this type its first traversal.
  defp next("refresh", _id, _method, nil, _window, _now), do: []

  defp next("refresh", id, method, done, window, _now) do
    case earliest_late(id, window, done) do
      nil -> []
      from -> [{:start, method, from}]
    end
  end

  defp activity?(id, from, to) do
    id
    |> Detection.requests()
    |> where([request: r], r.requested_at >= ^from and r.requested_at < ^to)
    |> Repo.exists?()
  end

  defp earliest_late(id, window, done) do
    id
    |> Detection.requests()
    |> where([request: r], r.requested_at >= ^window and r.requested_at < ^done.until)
    |> where([request: r], r.derived_at > ^done.reread_at)
    |> where(
      [request: r],
      fragment("? > ? + make_interval(secs => ?)", r.derived_at, r.requested_at, @overlap_seconds)
    )
    |> select([request: r], min(r.requested_at))
    |> Repo.one()
  end

  defp active(nil, _mode), do: %{}

  defp active(schedule, mode) do
    schedule
    |> scans()
    |> where([s], s.mode == ^mode and s.status in ^@active)
    |> Repo.all()
    |> Map.new(&{&1.options["type_id"] || Method.default().type_id(), &1})
  end

  # Per type and method version: how far complete scans reach, and when one last
  # reread old requests (a refresh, or a traversal of the whole window).
  defp completed(nil), do: %{}

  defp completed(schedule) do
    done =
      from s in scans(schedule),
        where: s.status == "complete",
        select: %{
          type: fragment("coalesce(?->>'type_id', ?)", s.options, ^Method.default().type_id()),
          version: fragment("?->>'method_version'", s.options),
          until: s.window_end,
          started: s.inserted_at,
          reread: s.mode == "refresh" or s.selection_start == s.window_start
        }

    from(s in subquery(done),
      group_by: [s.type, s.version],
      select: %{
        type: s.type,
        version: s.version,
        until: max(s.until),
        reread_at: coalesce(filter(max(s.started), s.reread), min(s.started))
      }
    )
    |> Repo.all()
    |> Map.new(&{{&1.type, &1.version}, &1})
  end

  defp scans(schedule) do
    from s in Scan,
      where: s.schedule_id == ^schedule.id and s.schedule_revision == ^schedule.revision
  end
end
