defmodule Ixway.Demo.Analytics do
  @moduledoc """
  Runs the ordinary queued efficiency scan as a provisioned demo owner.

  Only an exact catalog/window/configuration scan is reusable. Pending work is
  bounded and confined to that scan. An interrupted manual scan whose temporary
  login expired is blocked by the normal scan authority check before replacement;
  completed scans are reused without creating another scan or finding.
  """
  import Ecto.Query
  alias Ixway.{Commands, Efficiency, Repo}
  alias Ixway.Demo.{Catalog, Personas, Safety}
  alias Ixway.Efficiency.{Finding, Occurrence, Reader, Scan}
  alias Ixway.Efficiency.Replay, as: Detector
  alias Ixway.Execution.Project
  alias Ixway.Observe.{RequestRecord, Session, ToolCall}

  @pending ~w(available scheduled retryable executing)
  @worker "Ixway.Efficiency.Worker"

  @doc "Runs bounded efficiency analysis for the replay's verified fixture sessions."
  @spec run(context :: Safety.context(), replay :: map(), opts :: keyword()) ::
          {:ok, map()} | {:error, term()}
  def run(context, replay, opts \\ []) do
    with {:ok, max_pages} <- options(opts),
         :ok <- Safety.validate_context(context, phase: :showcase),
         {:ok, sources} <- sources(context, replay),
         {:ok, config, since, until} <- configuration(context) do
      config = Map.put(config, "method_version", Detector.method_version())
      project = Project.default_id()

      matching =
        Repo.all(
          from s in Scan,
            where:
              s.project_id == ^project and s.mode == "manual" and s.window_start == ^since and
                s.window_end == ^until
        )

      owned = Enum.filter(matching, &(&1.options == config))

      run_owned(context, owned, sources, project, since, until, max_pages)
    end
  end

  defp run_owned(context, owned, sources, project, since, until, max_pages) do
    with :ok <- owned_jobs(Enum.map(owned, & &1.id)),
         :ok <- retire_stale(owned) do
      Personas.with_session(context, :owner, fn caller ->
        run_scan(owned, caller, project, since, until, max_pages, sources)
      end)
    end
  end

  defp run_scan(owned, caller, project, since, until, max_pages, sources) do
    with {:ok, scan} <- select_scan(owned, caller, project, since, until),
         {:ok, scan} <- drain(scan.id, max_pages) do
      {:ok, report(scan, sources)}
    end
  end

  defp options(opts) do
    case Keyword.validate(opts, max_pages: 100) do
      {:ok, values} ->
        value = values[:max_pages]

        if is_integer(value) and value in 1..1000,
          do: {:ok, value},
          else: {:error, :invalid_analytics_options}

      _ ->
        {:error, :invalid_analytics_options}
    end
  end

  defp configuration(context) do
    days = context.specification["days"] || 14

    Reader.configuration(
      paged: true,
      since: DateTime.add(context.anchored_at, -days, :day),
      until: context.anchored_at
    )
  end

  defp sources(context, %{dataset_id: dataset, session_ids: ids, request_ids: requests})
       when dataset == context.dataset_id do
    catalog =
      Catalog.sessions(
        anchor: context.anchored_at,
        days: context.specification["days"] || 14,
        cycles: context.specification["cycles"] || 2
      )
      |> Map.new(&{&1.id, &1})

    sessions = Repo.all(from s in Session, where: s.id in ^ids)
    rows = Repo.all(from r in RequestRecord, where: r.id in ^requests)

    if length(sessions) == length(ids) and length(rows) == length(requests) and
         Enum.all?(rows, &(&1.derived_session_id in ids)) and
         Enum.all?(sessions, &Map.has_key?(catalog, &1.asserted_key)) do
      {:ok, Map.new(sessions, &{&1.id, catalog[&1.asserted_key]})}
    else
      {:error, :foreign_analytics_source}
    end
  end

  defp sources(_, _), do: {:error, :foreign_analytics_source}

  defp pending,
    do: Repo.all(from j in Oban.Job, where: j.queue == "efficiency" and j.state in ^@pending)

  defp owned_jobs(ids) do
    if Enum.all?(
         pending(),
         &(&1.worker == @worker and &1.args["scan_id"] in ids and &1.state != "executing")
       ), do: :ok, else: {:error, :foreign_or_executing_efficiency_jobs}
  end

  defp retire_stale(scans) do
    Enum.reduce_while(scans, :ok, fn scan, :ok ->
      case retire_scan(scan) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp retire_scan(%Scan{status: status} = scan) when status in ~w(pending running) do
    if is_nil(Commands.actor_scope(scan.actor)),
      do: block_stale_scan(scan),
      else: {:error, :active_analytics_scan}
  end

  defp retire_scan(_scan), do: :ok

  # The replay that asked for this scan is gone. Close it so its queued page
  # does nothing and this replay starts from a clean traversal.
  defp block_stale_scan(scan) do
    {1, _} =
      Repo.update_all(
        from(s in Scan, where: s.id == ^scan.id and s.revision == ^scan.revision),
        set: [status: "blocked", last_error: "superseded", updated_at: DateTime.utc_now()]
      )

    pending()
    |> Enum.filter(&(&1.args["scan_id"] == scan.id))
    |> Enum.each(&Oban.cancel_job(&1.id))
  end

  defp select_scan(scans, caller, project, since, until) do
    case Enum.find(scans, &reusable?/1) do
      nil ->
        # Fresh demo imports can reach the scan before autovacuum has sampled
        # its joins. Refresh their planner statistics in the validated demo DB.
        Repo.query!("""
        ANALYZE gateway_requests, request_input_blocks, block_sequences,
                content_blocks, sessions, virtual_keys, projects
        """)

        with {:ok, job} <- Efficiency.enqueue(caller, project, since: since, until: until) do
          {:ok, Repo.get!(Scan, job.args["scan_id"])}
        end

      scan ->
        {:ok, scan}
    end
  end

  defp reusable?(%Scan{status: "complete"} = scan) do
    not Repo.exists?(
      from r in RequestRecord,
        where:
          r.project_id == ^scan.project_id and r.requested_at >= ^scan.window_start and
            r.requested_at < ^scan.window_end and
            (r.inserted_at > ^scan.completed_at or r.derived_at > ^scan.completed_at)
    )
  end

  defp reusable?(_), do: false

  defp drain(id, remaining) do
    scan = Repo.get!(Scan, id)

    cond do
      scan.status == "complete" ->
        {:ok, scan}

      remaining == 0 ->
        {:error, :analytics_page_limit}

      scan.status not in ~w(pending running) ->
        {:error, {:analytics_scan_incomplete, scan.status, scan.last_error}}

      true ->
        drain_page(id, remaining)
    end
  end

  defp drain_page(id, remaining) do
    with :ok <- owned_jobs([id]) do
      drain_jobs(pending(), id, remaining)
    end
  end

  defp drain_jobs([], _id, _remaining), do: {:error, :analytics_scan_missing_job}

  defp drain_jobs(jobs, id, remaining) do
    ids = Enum.map(jobs, & &1.id)

    Repo.update_all(from(j in Oban.Job, where: j.id in ^ids),
      set: [state: "available", scheduled_at: DateTime.utc_now()]
    )

    result =
      Oban.drain_queue(
        queue: :efficiency,
        with_limit: 1,
        with_recursion: false,
        with_scheduled: false,
        with_safety: false
      )

    if result.success == 1,
      do: drain(id, remaining - 1),
      else: {:error, {:analytics_job_incomplete, result}}
  end

  defp report(scan, sources) do
    session_ids = Map.keys(sources)

    evidence =
      Repo.all(
        from o in Occurrence,
          join: r in RequestRecord,
          on: r.id == o.request_id,
          join: f in Finding,
          on: f.id == o.finding_id,
          where: r.derived_session_id in ^session_ids and f.project_id == ^scan.project_id,
          select: %{
            finding_id: f.id,
            session_id: r.derived_session_id,
            type_id: f.type_id,
            block_hash: o.block_hash
          }
      )

    positive = for {id, source} <- sources, source.title =~ "Review AI workflow inventory", do: id

    negative =
      for {id, source} <- sources, source.title =~ "Coordinate rollout dependencies", do: id

    anchors =
      Map.new(positive ++ negative, fn id ->
        source = sources[id]
        [first | _] = source.turns

        hash =
          Repo.one(
            from c in ToolCall,
              where: c.session_id == ^id and c.tool_name == ^first.tool_name,
              select: c.result_block_hash
          )

        {id, hash}
      end)

    matched = fn id ->
      Enum.any?(
        evidence,
        &(&1.session_id == id and &1.type_id == "ixway.tool_result_replay" and
            &1.block_hash == anchors[id] and not is_nil(anchors[id]))
      )
    end

    %{
      provenance: "authored_synthetic_fixture",
      catalog_version: Catalog.version(),
      scan_id: scan.id,
      finding_scope: "supplied owned replay sessions",
      source_sessions: map_size(sources),
      status: scan.status,
      pages: scan.pages,
      requests: scan.requests,
      thresholds:
        Map.take(scan.options, ["min_result_bytes", "min_input_requests", "method_version"]),
      findings: evidence |> Enum.uniq_by(& &1.finding_id) |> length(),
      findings_by_type:
        evidence |> Enum.uniq_by(& &1.finding_id) |> Enum.frequencies_by(& &1.type_id),
      positive_sessions: length(positive),
      positive_sessions_with_findings: Enum.count(positive, matched),
      negative_sessions: length(negative),
      negative_sessions_with_findings: Enum.count(negative, matched),
      provider_calls: 0
    }
  end
end
