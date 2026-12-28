defmodule Ixway.Efficiency.Scans do
  @moduledoc """
  Resumable, off-path scans that Ixway runs for the organization (ADR-0305).

  `Ixway.Efficiency.Detection` decides which projects are analyzed. No person's
  grants are borrowed: a scan reads the whole project's metadata, writes only
  findings, and every later read checks its own reader. A person can turn a
  project on or off and ask for a scan now; both need a recent sign-in and
  permission to configure the project.

  Reads happen outside the authority lock. Evidence, checkpoint revision and the
  next Oban job commit together under a shared lock and a scan row lock, after
  detection is checked again. Replayed jobs cannot advance another worker's
  checkpoint. A page without findings advances its checkpoint and writes no run
  or audit entry.

  Each scan runs one registered type's method, recorded in its options (scans
  without a `type_id` predate other types and run replay).
  `Ixway.Efficiency.Dispatch` decides when recurring scans start.
  """
  require Logger
  import Ecto.Query
  alias Ixway.{Access, Commands, Repo}
  alias Ixway.Efficiency.{Detection, Method, Purge, Reader, Scan, Schedule, Scope, Store, Worker}
  alias Ixway.Query.Scope, as: QueryScope

  @active ~w(pending running)
  @window_days 30
  @option_keys ~w(request_limit position_limit metadata_byte_limit witness_group_limit)a
  @scan_fields ~w(id mode status pages requests positions window_start window_end selection_start completed_at last_error coverage)a

  @doc """
  Whether the project is analyzed, for people who may configure it, with scan
  progress for readers who may see every person's findings in the project. A
  private project, and every project while the organization has detection off,
  reports its state alone: earlier scans would describe hidden traffic.
  """
  @spec coverage(term(), String.t()) :: {:ok, map()} | {:error, atom()}
  def coverage(caller, project_id) do
    scope = Scope.for_caller(caller, project_id)
    full = Scope.people?(scope, project_id)

    configurable = configurable?(caller, project_id)

    if full or configurable do
      state = Detection.state(project_id)
      shown = state in [:on, :project_off, :not_selected]

      result = %{
        detection: state,
        schedule: if(shown, do: schedule_status(Repo.get_by(Schedule, project_id: project_id))),
        scans: if(full and shown, do: recent_scans(project_id), else: []),
        progress_visible: full and shown,
        configurable: configurable,
        can_manage: manager?(caller, project_id)
      }

      if QueryScope.current?(scope), do: {:ok, result}, else: {:error, :forbidden}
    else
      {:error, :forbidden}
    end
  end

  defp recent_scans(project_id) do
    cutoff = DateTime.add(DateTime.utc_now(), -@window_days, :day)

    Repo.all(
      from s in Scan,
        where: s.project_id == ^project_id and s.window_end >= ^cutoff,
        order_by: [desc: s.inserted_at, desc: s.id],
        limit: 10
    )
    |> Enum.map(&Map.take(&1, @scan_fields))
  end

  @doc "Turns detection on or off for one project, under the organization's setting."
  @spec configure(term(), String.t(), keyword()) :: {:ok, map()} | {:error, atom()}
  def configure(caller, project_id, opts) do
    enabled = Keyword.get(opts, :enabled)
    revision = Keyword.get(opts, :expected_revision, 0)

    if is_boolean(enabled) and is_integer(revision) do
      Commands.run(
        caller,
        &manager?(&1, project_id),
        fn -> configure_checked(project_id, enabled, revision) end,
        fn -> {:error, :forbidden} end,
        %{action: :efficiency_schedule, project_id: project_id}
      )
    else
      {:error, :invalid_schedule}
    end
  end

  defp configure_checked(project_id, enabled, revision) do
    row =
      Repo.one(from s in Schedule, where: s.project_id == ^project_id, lock: "FOR UPDATE")

    if ((row && row.revision) || 0) == revision do
      updated =
        (row || %Schedule{project_id: project_id})
        |> Ecto.Changeset.change(
          enabled: enabled,
          revision: revision + 1,
          last_incremental_end: nil
        )
        |> Repo.insert_or_update!()

      Repo.update_all(
        from(s in Scan, where: s.schedule_id == ^updated.id and s.status in ^@active),
        set: [
          status: "blocked",
          last_error: "schedule_changed",
          updated_at: DateTime.utc_now()
        ]
      )

      if Detection.active?(project_id) and not Purge.pending?() do
        now = DateTime.utc_now()
        Enum.each(Method.all(), &start!(updated, &1, "incremental", now))
      end

      {:ok, schedule_status(updated)}
    else
      {:error, :conflict}
    end
  end

  @doc """
  Whether the caller may turn detection on or off for the project and ask for a
  scan: a signed-in person with recent sign-in and `project_configure`.
  """
  @spec manager?(caller :: term(), project_id :: String.t()) :: boolean()
  def manager?(caller, project_id) do
    current = Access.current(caller)

    not is_nil(current) and current.actor_type == :human and
      Access.allowed?(current, :project_configure, project_id)
  end

  # The same people before a fresh sign-in, so the page can show the control.
  defp configurable?(caller, project_id) do
    current = Access.current(caller)

    not is_nil(current) and current.actor_type == :human and
      project_id in Access.projects(current, :project_configure)
  end

  @doc """
  Create a bounded traversal of one type (`:type_id`, replay by default) that a
  person asked for; called inside Efficiency's checked command. The scan records
  who asked and runs under detection's own authority.
  """
  @spec enqueue_manual(term(), String.t(), keyword()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue_manual(caller, project_id, opts) do
    until = Keyword.get(opts, :until, DateTime.utc_now())

    since =
      Keyword.get(opts, :since) ||
        if(match?(%DateTime{}, until), do: DateTime.add(until, -@window_days, :day))

    with :on <- Detection.state(project_id),
         false <- Purge.pending?(),
         {:ok, config, _, _} <-
           Reader.configuration(Keyword.merge(opts, paged: true, since: since, until: until)) do
      method = Method.for_config(config)

      scan =
        Repo.insert!(%Scan{
          project_id: project_id,
          actor: Commands.actor(caller) || %{},
          mode: "manual",
          window_start: since,
          window_end: until,
          selection_start: since,
          options: Map.put(config, "method_version", method.method_version())
        })

      {:ok, enqueue_page!(scan)}
    else
      true -> {:error, :busy}
      state when is_atom(state) -> {:error, :detection_off}
      error -> error
    end
  end

  @doc "Process one checkpoint revision; duplicate and completed jobs are harmless."
  @spec perform(String.t(), integer()) :: :ok | {:error, term()} | {:discard, atom()}
  def perform(id, revision) do
    result = execute_page(id, revision)
    record_failure(id, revision, result)
    result
  rescue
    error in [Postgrex.Error, DBConnection.ConnectionError] ->
      Logger.warning("efficiency scan database attempt failed: #{database_error(error)}")
      record_failure(id, revision, {:error, :database_failure})
      {:error, :database_failure}
  end

  @doc "Names a database failure for the log: the server's code only, since a full message can quote stored values."
  @spec database_error(error :: Exception.t()) :: String.t()
  def database_error(%Postgrex.Error{postgres: %{code: code}}), do: "Postgrex.Error #{code}"
  def database_error(error), do: inspect(error.__struct__)

  defp execute_page(id, revision) do
    with %Scan{status: status, revision: ^revision} = scan when status in @active <-
           Repo.get(Scan, id),
         {:ok, method} <- Method.fetch(scan.options["type_id"]),
         true <-
           Map.get(scan.options, "method_version", method.method_version()) ==
             method.method_version(),
         :ok <- schedule_current(scan),
         {:ok, snapshot} <- Reader.read(scan.project_id, reader_options(scan)) do
      commit_page(scan, method, snapshot)
    else
      nil -> {:discard, :forbidden}
      false -> {:discard, :method_changed}
      :error -> {:discard, :method_changed}
      %Scan{} -> :ok
      {:error, :forbidden} -> {:discard, :forbidden}
      {:error, :schedule_changed} -> {:discard, :schedule_changed}
      {:error, reason} -> {:error, reason}
    end
  end

  # Turning a project off and on again starts a new traversal, so work queued
  # under the earlier choice stops.
  defp schedule_current(%Scan{schedule_id: nil}), do: :ok

  defp schedule_current(scan) do
    current? =
      Repo.exists?(
        from s in Schedule,
          where: s.id == ^scan.schedule_id and s.project_id == ^scan.project_id,
          where: s.revision == ^scan.schedule_revision
      )

    if current?, do: :ok, else: {:error, :schedule_changed}
  end

  defp record_failure(id, revision, {kind, reason}) when kind in [:error, :discard] do
    reason =
      if reason in [
           :forbidden,
           :method_changed,
           :schedule_changed,
           :insufficient_metadata_budget,
           :stale_evidence,
           :invalid_detector_config,
           :invalid_cursor,
           :busy,
           :database_failure
         ], do: to_string(reason), else: "scan_failed"

    changes = [last_error: reason, updated_at: DateTime.utc_now()]
    changes = if kind == :discard, do: Keyword.put(changes, :status, "blocked"), else: changes

    Repo.update_all(
      from(s in Scan, where: s.id == ^id and s.revision == ^revision and s.status in ^@active),
      set: changes
    )

    :ok
  end

  defp record_failure(_id, _revision, _result), do: :ok

  defp commit_page(scan, method, snapshot) do
    candidates = method.candidates(snapshot, snapshot.config)

    case Detection.commit(scan.project_id, fn -> commit_current(scan, snapshot, candidates) end) do
      {:error, reason} when reason in [:forbidden, :schedule_changed] -> {:discard, reason}
      result -> result
    end
  end

  defp commit_current(scan, snapshot, candidates) do
    Repo.query!("SET LOCAL statement_timeout = '5000ms'")
    Repo.query!("SET LOCAL lock_timeout = '1000ms'")
    current = Repo.one!(from s in Scan, where: s.id == ^scan.id, lock: "FOR UPDATE")

    if current.revision == scan.revision and current.status in @active do
      with :ok <- schedule_current(current),
           :ok <- persist_page(current, snapshot, candidates),
           do: advance!(current, snapshot)
    else
      :ok
    end
  end

  defp persist_page(_scan, _snapshot, []), do: :ok

  defp persist_page(scan, snapshot, candidates) do
    %{rows: [[locked]]} =
      Repo.query!("SELECT pg_try_advisory_xact_lock(hashtextextended($1, 182))", [
        "efficiency:" <> scan.project_id
      ])

    if locked do
      with {:ok, _} <-
             Store.persist(snapshot, candidates, "builtin", scan.actor["authority_actor_id"]),
           do: Detection.audit(:efficiency_scan, scan.project_id)
    else
      {:error, :busy}
    end
  end

  defp advance!(scan, snapshot) do
    complete = snapshot.exhausted
    now = DateTime.utc_now()

    updated =
      scan
      |> Ecto.Changeset.change(
        cursor: snapshot.next_cursor,
        revision: scan.revision + 1,
        status: if(complete, do: "complete", else: "running"),
        pages: scan.pages + 1,
        requests: scan.requests + Map.get(snapshot.coverage, "complete_requests_scanned", 0),
        positions: scan.positions + Map.get(snapshot.coverage, "page_positions", 0),
        coverage: snapshot.coverage,
        last_error: nil,
        completed_at: if(complete, do: now)
      )
      |> Repo.update!()

    if complete do
      complete_schedule!(updated, now)
    else
      enqueue_page!(updated)
    end

    :ok
  end

  defp complete_schedule!(%Scan{schedule_id: nil}, _now), do: :ok

  defp complete_schedule!(scan, now) do
    schedule =
      from s in Schedule,
        where: s.id == ^scan.schedule_id and s.revision == ^scan.schedule_revision

    if scan.mode == "incremental" do
      Repo.update_all(
        where(
          schedule,
          [s],
          is_nil(s.last_incremental_end) or s.last_incremental_end < ^scan.window_end
        ),
        set: [last_incremental_end: scan.window_end]
      )
    else
      Repo.update_all(schedule, set: [last_refresh_at: now])
    end
  end

  @doc """
  Starts a recurring scan of one type over the retained window, reading only
  requests from `selection_start` on. Called inside a checked transaction.
  """
  @spec start!(
          schedule :: Schedule.t(),
          method :: module(),
          mode :: String.t(),
          now :: DateTime.t(),
          selection_start :: DateTime.t() | nil
        ) :: Oban.Job.t()
  def start!(schedule, method, mode, now, selection_start \\ nil) do
    since = DateTime.add(now, -@window_days, :day)
    selection = if selection_start, do: Enum.max([since, selection_start], DateTime), else: since

    {:ok, config, _, _} =
      Reader.configuration(paged: true, since: since, until: now, type_id: method.type_id())

    enqueue_page!(
      Repo.insert!(%Scan{
        options: Map.put(config, "method_version", method.method_version()),
        project_id: schedule.project_id,
        schedule_id: schedule.id,
        schedule_revision: schedule.revision,
        mode: mode,
        window_start: since,
        window_end: now,
        selection_start: selection
      })
    )
  end

  @doc "Queues the scan's next page; an identical queued job is reused."
  @spec enqueue_page!(scan :: Scan.t()) :: Oban.Job.t()
  def enqueue_page!(scan) do
    %{"scan_id" => scan.id, "page_revision" => scan.revision, "project_id" => scan.project_id}
    |> Worker.new()
    |> Oban.insert!()
  end

  defp schedule_status(nil), do: nil

  defp schedule_status(schedule),
    do: Map.take(schedule, [:enabled, :revision, :last_incremental_end, :last_refresh_at])

  defp reader_options(scan) do
    method = Method.for_config(scan.options)

    scalar =
      for key <- [:type_id | @option_keys ++ method.option_keys()],
          value = scan.options[to_string(key)],
          not is_nil(value),
          do: {key, value}

    scalar ++
      [
        paged: true,
        since: scan.window_start,
        until: scan.window_end,
        selection_since: scan.selection_start,
        cursor: scan.cursor
      ]
  end
end
