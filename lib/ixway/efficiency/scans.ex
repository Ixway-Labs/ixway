defmodule Ixway.Efficiency.Scans do
  @moduledoc """
  Resumable, off-path scans with explicit recurring authority (ADR-0202).

  Manual work retains its initiating session. Recurring work uses a separately
  opted-in human custodian, refreshed without a browser session on every page and
  import. Losing project administration, disclosure or account access stops work.
  No service credential is minted and no universal read scope is used.

  Reads happen outside the authority lock. Evidence, checkpoint revision and the
  next Oban job commit together under that lock and a scan row lock. Replayed jobs
  cannot advance another worker's checkpoint. Hourly dispatch also recovers an
  unfinished traversal after exhausted job retries. Nightly traversal revisits
  all retained requests, including ones derived behind an earlier cursor.

  Each scan runs one registered type's method, recorded in its options (scans
  without a `type_id` predate other types and run replay). A schedule runs one
  scan per registered type and mode. Each successful method resumes from its
  own window end. The schedule displays the furthest completed incremental
  window. Blocked methods can recover their missing coverage at nightly refresh.
  """
  require Logger
  import Ecto.Query
  alias Ixway.{Access, Commands, Repo}
  alias Ixway.Accounts.Scope, as: AccountScope
  alias Ixway.Efficiency.{Method, Reader, Scan, Schedule, Scope, Store, Worker}
  alias Ixway.Query.Scope, as: QueryScope

  @active ~w(pending running)
  @option_keys ~w(request_limit position_limit metadata_byte_limit witness_group_limit)a

  @doc "Reports scan progress and coverage gaps for a project the caller can inspect."
  @spec coverage(term(), String.t()) :: {:ok, map()} | {:error, atom()}
  def coverage(caller, project_id) do
    scope = Scope.for_caller(caller, project_id)

    if full_scope?(scope, project_id) do
      schedule = Repo.get_by(Schedule, project_id: project_id)
      cutoff = DateTime.add(DateTime.utc_now(), -30, :day)

      scans =
        Repo.all(
          from s in Scan,
            where: s.project_id == ^project_id and s.window_end >= ^cutoff,
            order_by: [desc: s.inserted_at, desc: s.id],
            limit: 10
        )

      result = %{
        schedule: schedule_status(schedule),
        scans:
          Enum.map(
            scans,
            &Map.take(&1, [
              :id,
              :mode,
              :status,
              :pages,
              :requests,
              :positions,
              :window_start,
              :window_end,
              :selection_start,
              :completed_at,
              :last_error,
              :coverage
            ])
          ),
        can_manage: manager?(caller, project_id, true)
      }

      if QueryScope.current?(scope), do: {:ok, result}, else: {:error, :forbidden}
    else
      {:error, :forbidden}
    end
  end

  @doc "Updates recurring scan authority and settings for a project."
  @spec configure(term(), String.t(), keyword()) :: {:ok, map()} | {:error, atom()}
  def configure(caller, project_id, opts) do
    enabled = Keyword.get(opts, :enabled)
    revision = Keyword.get(opts, :expected_revision, 0)

    if is_boolean(enabled) and is_integer(revision) do
      Commands.run(
        caller,
        &manager?(&1, project_id, true),
        fn -> configure_checked(caller, project_id, enabled, revision) end,
        fn -> {:error, :forbidden} end,
        %{action: :efficiency_schedule, project_id: project_id}
      )
    else
      {:error, :invalid_schedule}
    end
  end

  @doc "Trusted deployment maintenance only: provision explicitly selected human custody without borrowing a browser session."
  @spec configure_for_custodian(term(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, atom()}
  def configure_for_custodian(
        %AccountScope{actor_type: :system, role: "deployment_operator"} = operator,
        custodian_id,
        project_id,
        opts
      ) do
    enabled = Keyword.get(opts, :enabled)
    revision = Keyword.get(opts, :expected_revision, 0)

    if is_boolean(enabled) and is_integer(revision) do
      Commands.run(
        operator,
        fn current ->
          Access.allowed?(current, :maintenance_run) and
            manager?(Access.scope(%{id: custodian_id}), project_id, false)
        end,
        fn ->
          configure_checked(Access.scope(%{id: custodian_id}), project_id, enabled, revision)
        end,
        fn -> {:error, :forbidden} end,
        %{action: :efficiency_schedule_provision, project_id: project_id, resource: custodian_id}
      )
    else
      {:error, :invalid_schedule}
    end
  end

  def configure_for_custodian(_, _, _, _), do: {:error, :forbidden}

  defp configure_checked(caller, project_id, enabled, revision) do
    row =
      Repo.one(from s in Schedule, where: s.project_id == ^project_id, lock: "FOR UPDATE")

    if ((row && row.revision) || 0) == revision do
      updated =
        (row || %Schedule{project_id: project_id})
        |> Ecto.Changeset.change(
          enabled: enabled,
          custodian_id: caller.actor_id,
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

      if enabled do
        now = DateTime.utc_now()
        Enum.each(Method.all(), &start_scheduled!(updated, &1, "incremental", now))
      end

      {:ok, schedule_status(updated)}
    else
      {:error, :conflict}
    end
  end

  @doc """
  Create a bounded manual traversal of one type (`:type_id`, replay by
  default); called inside Efficiency's checked command.
  """
  @spec enqueue_manual(term(), String.t(), keyword()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue_manual(caller, project_id, opts) do
    actor = Commands.actor(caller)
    until = Keyword.get(opts, :until, DateTime.utc_now())

    since =
      Keyword.get(opts, :since) ||
        if(match?(%DateTime{}, until), do: DateTime.add(until, -30, :day))

    with true <- not is_nil(actor) and not is_nil(Commands.actor_scope(actor)),
         {:ok, config, _, _} <-
           Reader.configuration(Keyword.merge(opts, paged: true, since: since, until: until)) do
      method = Method.for_config(config)

      scan =
        Repo.insert!(%Scan{
          project_id: project_id,
          actor: actor,
          mode: "manual",
          window_start: since,
          window_end: until,
          selection_start: since,
          options: Map.put(config, "method_version", method.method_version())
        })

      {:ok, enqueue_page!(scan)}
    else
      false -> {:error, :forbidden}
      error -> error
    end
  end

  @doc "Dispatch at most 100 schedules, returning the next project-independent schedule cursor."
  @spec dispatch(String.t(), String.t() | nil, DateTime.t()) :: String.t() | nil
  def dispatch(mode, after_id \\ nil, now \\ DateTime.utc_now())
      when mode in ~w(incremental refresh) do
    query = from s in Schedule, where: s.enabled, order_by: s.id, limit: 101
    query = if after_id, do: where(query, [s], s.id > ^after_id), else: query
    rows = Repo.all(query)

    Enum.each(Enum.take(rows, 100), &dispatch_one(&1, mode, now))

    if length(rows) > 100, do: Enum.at(rows, 99).id
  end

  defp dispatch_one(schedule, mode, now) do
    case schedule_caller(schedule) do
      nil ->
        :ok

      caller ->
        Commands.run(
          caller,
          &manager?(&1, schedule.project_id, false),
          fn -> dispatch_current(schedule, mode, now) end,
          fn -> :ok end,
          %{action: :efficiency_dispatch, project_id: schedule.project_id}
        )
    end
  rescue
    error in [Postgrex.Error, DBConnection.ConnectionError] ->
      Logger.warning("efficiency schedule dispatch deferred: #{inspect(error.__struct__)}")
      :ok
  end

  defp dispatch_current(schedule, mode, now) do
    current = Repo.get!(Schedule, schedule.id)

    if current.enabled and current.revision == schedule.revision,
      do: Enum.each(Method.all(), &resume_or_start!(current, &1, mode, now))

    :ok
  end

  @doc "Process one checkpoint revision; duplicate and completed jobs are harmless."
  @spec perform(String.t(), integer()) :: :ok | {:error, term()} | {:discard, atom()}
  def perform(id, revision) do
    result = execute_page(id, revision)
    record_failure(id, revision, result)
    result
  rescue
    error in [Postgrex.Error, DBConnection.ConnectionError] ->
      Logger.warning("efficiency scan database attempt failed: #{inspect(error.__struct__)}")
      record_failure(id, revision, {:error, :database_failure})
      {:error, :database_failure}
  end

  defp execute_page(id, revision) do
    with %Scan{status: status, revision: ^revision} = scan when status in @active <-
           Repo.get(Scan, id),
         {:ok, method} <- Method.fetch(scan.options["type_id"]),
         true <-
           Map.get(scan.options, "method_version", method.method_version()) ==
             method.method_version(),
         caller when not is_nil(caller) <- scan_caller(scan),
         scope = Scope.for_caller(caller, scan.project_id),
         {:ok, snapshot} <- Reader.read(scope, scan.project_id, reader_options(scan)) do
      commit_page(caller, scope, scan, snapshot)
    else
      nil -> {:discard, :forbidden}
      false -> {:discard, :method_changed}
      :error -> {:discard, :method_changed}
      %Scan{} -> :ok
      {:error, :forbidden} -> {:discard, :forbidden}
      {:error, reason} -> {:error, reason}
    end
  end

  defp record_failure(id, revision, {kind, reason}) when kind in [:error, :discard] do
    reason =
      if reason in [
           :forbidden,
           :method_changed,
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

  defp commit_page(caller, scope, scan, snapshot) do
    Commands.run(
      caller,
      fn _ -> QueryScope.current?(scope) and not is_nil(scan_caller(scan)) end,
      fn -> commit_current(caller, scan, snapshot) end,
      fn -> {:discard, :forbidden} end,
      %{action: :efficiency_scan, project_id: scan.project_id}
    )
  end

  defp commit_current(caller, scan, snapshot) do
    Repo.query!("SET LOCAL statement_timeout = '5000ms'")
    Repo.query!("SET LOCAL lock_timeout = '1000ms'")
    current = Repo.one!(from s in Scan, where: s.id == ^scan.id, lock: "FOR UPDATE")

    if current.revision == scan.revision and current.status in @active,
      do: persist_page(caller, current, snapshot),
      else: :ok
  end

  defp persist_page(caller, scan, snapshot) do
    %{rows: [[locked]]} =
      Repo.query!("SELECT pg_try_advisory_xact_lock(hashtextextended($1, 182))", [
        "efficiency:" <> scan.project_id
      ])

    if locked do
      method = Method.for_config(snapshot.config)

      case Store.persist(
             Access.current(caller),
             snapshot,
             method.candidates(snapshot, snapshot.config),
             "builtin"
           ) do
        {:ok, _} -> advance!(scan, snapshot)
        {:error, reason} -> {:error, reason}
      end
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

  defp resume_or_start!(schedule, method, mode, now) do
    latest =
      Repo.one(
        from s in Scan,
          where: s.schedule_id == ^schedule.id and s.schedule_revision == ^schedule.revision,
          where: s.mode == ^mode,
          where:
            fragment("coalesce(?->>'type_id', ?)", s.options, ^Method.default().type_id()) ==
              ^method.type_id(),
          order_by: [desc: s.status in ^@active, desc: s.window_end, desc: s.inserted_at],
          limit: 1
      )

    case latest do
      %{status: status} = scan when status in @active ->
        enqueue_page!(scan)

      _ when mode == "incremental" ->
        since =
          case latest do
            %{status: "complete", window_end: until} -> until
            _ -> schedule.last_incremental_end
          end

        if new_activity?(schedule, since, now),
          do: start_scheduled!(schedule, method, mode, now, since)

      _ ->
        start_scheduled!(schedule, method, mode, now)
    end
  end

  defp new_activity?(_schedule, nil, _now), do: true

  defp new_activity?(schedule, since, now) do
    scope = Scope.for_caller(schedule_caller(schedule), schedule.project_id)

    Scope.requests(scope, schedule.project_id)
    |> where([request: r], r.requested_at >= ^since and r.requested_at < ^now)
    |> Repo.exists?()
  end

  defp start_scheduled!(schedule, method, mode, now, frontier \\ nil) do
    since = DateTime.add(now, -30, :day)

    selection = if frontier, do: Enum.max([since, frontier], DateTime), else: since

    {:ok, config, _, _} =
      Reader.configuration(paged: true, since: since, until: now, type_id: method.type_id())

    scan =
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

    enqueue_page!(scan)
  end

  defp enqueue_page!(scan) do
    scan.actor
    |> Map.merge(%{
      "scan_id" => scan.id,
      "page_revision" => scan.revision,
      "project_id" => scan.project_id
    })
    |> Worker.new()
    |> Oban.insert!()
  end

  defp scan_caller(%Scan{schedule_id: nil} = scan), do: Commands.actor_scope(scan.actor)

  defp scan_caller(scan) do
    case Repo.get(Schedule, scan.schedule_id) do
      %Schedule{enabled: true, revision: revision, project_id: project} = schedule
      when revision == scan.schedule_revision and project == scan.project_id ->
        schedule_caller(schedule)

      _ ->
        nil
    end
  end

  defp schedule_caller(schedule) do
    caller = Access.scope(%{id: schedule.custodian_id})
    if schedule.enabled and manager?(caller, schedule.project_id, false), do: caller
  end

  defp manager?(caller, project_id, assured) do
    current = Access.current(caller)

    current && current.actor_type == :human &&
      full_scope?(Scope.for_caller(current, project_id), project_id) &&
      if(assured,
        do: Access.allowed?(current, :project_configure, project_id),
        else: project_id in Access.projects(current, :project_configure)
      )
  end

  defp full_scope?(scope, project_id),
    do:
      Scope.allowed?(scope, project_id) and project_id in scope.aggregate_projects and
        scope.people

  defp schedule_status(nil), do: nil

  defp schedule_status(schedule),
    do:
      schedule
      |> Map.take([:enabled, :revision, :last_incremental_end, :last_refresh_at])
      |> Map.put(:authorized, not is_nil(schedule_caller(schedule)))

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
