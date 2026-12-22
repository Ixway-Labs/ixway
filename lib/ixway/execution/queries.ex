defmodule Ixway.Execution.Queries do
  @moduledoc "Project-isolated reads for application execution pages and audits."

  import Ecto.Query

  alias Ixway.Execution.{
    App,
    Artifact,
    Correlation,
    Feedback,
    IngestConflict,
    Outcome,
    Span,
    SpanEvent,
    SpanLink,
    Trace
  }

  alias Ixway.Execution.Workflow

  alias Ixway.Observe.RequestRecord
  alias Ixway.Query.{Bindings, Filter}
  alias Ixway.Repo

  @doc "Lists applications observed within one project."
  @spec applications(project_id :: Ecto.UUID.t()) :: [map()]
  def applications(project_id) do
    rows =
      Repo.all(
        from a in App,
          left_join: t in Trace,
          on: t.application_id == a.id and t.project_id == ^project_id,
          where: a.project_id == ^project_id,
          group_by: [a.id],
          order_by: [desc: max(a.last_seen_at)],
          select: %{
            app: a,
            runs: count(t.id),
            last_run_at: max(t.started_at),
            sampled_runs: fragment("count(?) FILTER (WHERE ?)", t.id, t.detail_sampled),
            content_runs: fragment("count(?) FILTER (WHERE ?)", t.id, t.content_sampled)
          }
      )

    costs = application_costs(project_id)
    outcomes = application_outcomes(project_id)

    Enum.map(rows, fn row ->
      cost = Map.get(costs, row.app.id, %{cost_usd: nil, unpriced_requests: 0})

      Map.merge(row, %{
        cost_usd: cost.cost_usd,
        unpriced_requests: cost.unpriced_requests,
        eligible_outcomes: get_in(outcomes, [row.app.id, :eligible]) || 0,
        successful_outcomes: get_in(outcomes, [row.app.id, :successful]) || 0
      })
    end)
  end

  @doc """
  One application's runs, newest first. `opts[:filter]` is the runs page's
  `%Ixway.Query.Filter{}` over the `:runs` vocabulary (environment,
  release, workflow version, experiment, cohort, path, node, outcome, and
  a window on `started_at`), composed through `Ixway.Query.Filter.Ecto`
  on the `:trace` binding; `:environment`/`:release` stay as keyword
  options for callers that name one value.
  """
  @spec runs(project_id :: Ecto.UUID.t(), app_id :: Ecto.UUID.t(), opts :: keyword()) :: [map()]
  def runs(project_id, app_id, opts \\ []) do
    query =
      from t in Trace,
        as: :trace,
        where: t.project_id == ^project_id and t.application_id == ^app_id,
        order_by: [desc: t.started_at],
        limit: ^Keyword.get(opts, :limit, 100)

    query
    |> maybe_where(:environment, opts[:environment])
    |> maybe_where(:release, opts[:release])
    |> maybe_filter(opts[:filter])
    |> Repo.all()
    |> attach_run_aggregates(project_id)
  end

  @doc "Resolves a trace by its application and hexadecimal ID within the project."
  @spec run(project_id :: Ecto.UUID.t(), app_id :: Ecto.UUID.t(), trace_hex :: String.t()) ::
          {:ok, map()} | :error
  def run(project_id, app_id, trace_hex) do
    with {:ok, trace_id} <- decode_trace_id(trace_hex),
         %Trace{} = trace <-
           Repo.get_by(Trace, project_id: project_id, application_id: app_id, trace_id: trace_id) do
      {:ok, load_run(project_id, trace_id, trace)}
    else
      _missing -> :error
    end
  end

  defp load_run(project_id, trace_id, trace) do
    spans = run_spans(project_id, trace_id)
    links = run_links(project_id, trace_id)
    workflow = Workflow.analyze(spans, links)

    %{
      trace: trace,
      spans: spans,
      events: run_events(project_id, trace_id),
      links: links,
      correlations: run_correlations(project_id, trace_id),
      outcomes: run_annotations(Outcome, project_id, trace_id),
      feedback: run_annotations(Feedback, project_id, trace_id),
      artifacts: run_annotations(Artifact, project_id, trace_id),
      elapsed_us: workflow.elapsed_us,
      critical_path_us: workflow.critical_path_us,
      workflow: workflow
    }
  end

  defp run_spans(project_id, trace_id) do
    Repo.all(
      from s in Span,
        where: s.project_id == ^project_id and s.trace_id == ^trace_id,
        order_by: [asc: s.started_at, asc: s.span_id]
    )
  end

  defp run_links(project_id, trace_id) do
    Repo.all(
      from l in SpanLink,
        where: l.project_id == ^project_id and l.trace_id == ^trace_id
    )
  end

  defp run_events(project_id, trace_id) do
    Repo.all(
      from e in SpanEvent,
        where: e.project_id == ^project_id and e.trace_id == ^trace_id,
        order_by: [asc: e.occurred_at, asc: e.owner_span_id, asc: e.event_index]
    )
  end

  defp run_correlations(project_id, trace_id) do
    Repo.all(
      from c in Correlation,
        join: r in RequestRecord,
        on: r.id == c.gateway_request_id and r.project_id == c.project_id,
        left_join: s in Span,
        on: s.project_id == c.project_id and s.trace_id == c.trace_id and s.span_id == c.span_id,
        where: c.project_id == ^project_id and c.trace_id == ^trace_id,
        order_by: [asc: r.requested_at],
        select: %{correlation: c, request: r, span: s}
    )
  end

  defp run_annotations(schema, project_id, trace_id) do
    Repo.all(
      from item in schema,
        where: item.project_id == ^project_id and item.trace_id == ^trace_id,
        order_by: item.observed_at
    )
  end

  @doc "Builds normalized workflow maps, rubric-safe comparisons, findings, and debt candidates."
  @spec workflow_intelligence(
          project_id :: Ecto.UUID.t(),
          app_id :: Ecto.UUID.t(),
          opts :: keyword()
        ) :: map()
  def workflow_intelligence(project_id, app_id, opts \\ []) do
    records = workflow_records(project_id, app_id, opts)

    %{
      runs: length(records),
      paths: path_rows(records),
      comparisons: %{
        workflow_version: comparison_rows(records, :workflow_version),
        release: comparison_rows(records, :release),
        experiment: comparison_rows(records, :experiment),
        cohort: comparison_rows(records, :cohort)
      },
      findings: intelligence_findings(records),
      debt_candidates: debt_candidates(records, Keyword.get(opts, :min_occurrences, 3))
    }
  end

  @doc "Summarizes execution data quality for a single project."
  @spec quality(project_id :: Ecto.UUID.t()) :: map()
  def quality(project_id) do
    traces = Repo.aggregate(from(t in Trace, where: t.project_id == ^project_id), :count)
    spans = Repo.aggregate(from(s in Span, where: s.project_id == ^project_id), :count)

    correlated_traces =
      nil_to_zero(
        Repo.one(
          from c in Correlation,
            where: c.project_id == ^project_id,
            select: count(c.trace_id, :distinct)
        )
      )

    outcome_traces =
      nil_to_zero(
        Repo.one(
          from o in Outcome,
            where: o.project_id == ^project_id,
            select: count(o.trace_id, :distinct)
        )
      )

    outcomes = Repo.aggregate(from(o in Outcome, where: o.project_id == ^project_id), :count)

    detail_spans =
      Repo.aggregate(
        from(s in Span, where: s.project_id == ^project_id and s.detail_sampled),
        :count
      )

    content_spans =
      Repo.aggregate(
        from(s in Span, where: s.project_id == ^project_id and s.content_sampled),
        :count
      )

    conflicts =
      Repo.aggregate(from(c in IngestConflict, where: c.project_id == ^project_id), :count)

    orphans =
      nil_to_zero(
        Repo.one(
          from s in Span,
            left_join: p in Span,
            on:
              p.project_id == s.project_id and p.trace_id == s.trace_id and
                p.span_id == s.parent_span_id,
            where: s.project_id == ^project_id and not is_nil(s.parent_span_id) and is_nil(p.id),
            select: count(s.id)
        )
      )

    %{
      traces: traces,
      spans: spans,
      detail_spans: detail_spans,
      detail_coverage: ratio(detail_spans, spans),
      content_spans: content_spans,
      content_coverage: ratio(content_spans, spans),
      correlated_traces: correlated_traces,
      correlation_coverage: ratio(correlated_traces, traces),
      outcomes: outcomes,
      outcome_traces: outcome_traces,
      outcome_coverage: ratio(outcome_traces, traces),
      conflicts: conflicts,
      orphan_spans: orphans
    }
  end

  defp nil_to_zero(nil), do: 0
  defp nil_to_zero(value), do: value

  defp application_costs(project_id) do
    Repo.all(
      from t in Trace,
        join: c in Correlation,
        on: c.project_id == t.project_id and c.trace_id == t.trace_id,
        join: r in RequestRecord,
        on: r.id == c.gateway_request_id and r.project_id == c.project_id,
        where: t.project_id == ^project_id,
        group_by: t.application_id,
        select:
          {t.application_id,
           %{
             cost_usd: sum(r.cost_usd),
             unpriced_requests: fragment("count(*) FILTER (WHERE ?)", r.unpriced)
           }}
    )
    |> Map.new()
  end

  defp application_outcomes(project_id) do
    Repo.all(
      from t in Trace,
        join: o in Outcome,
        on: o.project_id == t.project_id and o.trace_id == t.trace_id,
        where: t.project_id == ^project_id,
        group_by: t.application_id,
        select: {
          t.application_id,
          %{
            eligible: fragment("count(DISTINCT ?) FILTER (WHERE ?)", o.trace_id, o.eligible),
            successful:
              fragment(
                "count(DISTINCT ?) FILTER (WHERE ? AND COALESCE(?, false))",
                o.trace_id,
                o.eligible,
                o.value_boolean
              )
          }
        }
    )
    |> Map.new()
  end

  defp attach_run_aggregates(traces, project_id) do
    trace_ids = Enum.map(traces, & &1.trace_id)

    aggregates =
      Repo.all(
        from c in Correlation,
          join: r in RequestRecord,
          on: r.id == c.gateway_request_id and r.project_id == c.project_id,
          where: c.project_id == ^project_id and c.trace_id in ^trace_ids,
          group_by: c.trace_id,
          select:
            {c.trace_id,
             %{
               requests: count(r.id),
               cost_usd: sum(r.cost_usd),
               unpriced_requests: fragment("count(*) FILTER (WHERE ?)", r.unpriced)
             }}
      )
      |> Map.new()

    outcome_counts =
      Repo.all(
        from o in Outcome,
          where: o.project_id == ^project_id and o.trace_id in ^trace_ids,
          group_by: o.trace_id,
          select: {o.trace_id, count(o.id)}
      )
      |> Map.new()

    Enum.map(traces, fn trace ->
      aggregate =
        Map.get(aggregates, trace.trace_id, %{
          requests: 0,
          cost_usd: nil,
          unpriced_requests: 0
        })

      %{
        trace: trace,
        requests: aggregate.requests,
        cost_usd: aggregate.cost_usd,
        unpriced_requests: aggregate.unpriced_requests,
        outcomes: Map.get(outcome_counts, trace.trace_id, 0)
      }
    end)
  end

  defp maybe_where(query, _field, nil), do: query

  defp maybe_where(query, :environment, value),
    do: from(t in query, where: t.environment == ^value)

  defp maybe_where(query, :release, value), do: from(t in query, where: t.release == ^value)

  defp maybe_filter(query, nil), do: query

  defp maybe_filter(query, %Filter{} = filter),
    do: Filter.Ecto.apply(query, filter, Bindings.get(:runs))

  ## The runs page's computed and correlated dimensions (`Ixway.Query.Bindings` `:runs`)

  @doc """
  The `experiment` dimension: the `name:variant` composite the comparison
  rows show (`dimension_value/2`), spelled in SQL so a row's value is the
  filter that finds it. Handles every string operator.
  """
  @spec experiment_clause(binding :: atom(), :experiment, op :: atom(), value :: term()) ::
          Ecto.Query.dynamic_expr()
  def experiment_clause(binding, :experiment, op, value) do
    text_clause(op, value, fn ->
      dynamic(
        [{^binding, t}],
        fragment(
          "NULLIF(concat_ws(':', ?, ?), '')",
          t.experiment_name,
          t.experiment_variant
        )
      )
    end)
  end

  @doc "The `path` dimension: the workflow path fingerprint as lowercase hex."
  @spec path_clause(binding :: atom(), :path, op :: atom(), value :: term()) ::
          Ecto.Query.dynamic_expr()
  def path_clause(binding, :path, op, value) do
    text_clause(op, value, fn ->
      dynamic([{^binding, t}], fragment("encode(?, 'hex')", t.path_fingerprint))
    end)
  end

  @doc """
  Spans of the run whose normalized name satisfies the clause — the `node`
  dimension, correlated to `:trace`. Positive operators only; the negatives
  are `NOT EXISTS` of these (`Ixway.Query.Bindings`).
  """
  @spec node_scope(op :: atom(), value :: term()) :: Ecto.Query.t()
  def node_scope(op, value) do
    from(s in Span,
      as: :span,
      where: s.project_id == parent_as(:trace).project_id,
      where: s.trace_id == parent_as(:trace).trace_id,
      select: 1
    )
    |> where(
      ^text_clause(op, value, fn ->
        dynamic([span: s], fragment("coalesce(?, ?)", s.definition_name, s.name))
      end)
    )
  end

  @doc "Outcomes the run reported whose name satisfies the clause — correlated to `:trace`."
  @spec outcome_scope(op :: atom(), value :: term()) :: Ecto.Query.t()
  def outcome_scope(op, value) do
    from(o in Outcome,
      as: :outcome,
      where: o.project_id == parent_as(:trace).project_id,
      where: o.trace_id == parent_as(:trace).trace_id,
      select: 1
    )
    |> where(^Filter.Ecto.clause(op, :outcome, :name, value))
  end

  # A string operator over a computed text expression: the expression is
  # built by `expr` (a dynamic), and compared as the plain-column clause
  # would compare a column.
  defp text_clause(op, value, expr) do
    e = expr.()

    case op do
      :eq -> dynamic(^e == ^value)
      :neq -> dynamic(^e != ^value)
      :in -> dynamic(^e in ^value)
      :nin -> dynamic(^e not in ^value)
      :exists -> if value, do: dynamic(not is_nil(^e)), else: dynamic(is_nil(^e))
      :contains -> dynamic(ilike(^e, ^Filter.Ecto.pattern(:contains, value)))
      :starts_with -> dynamic(ilike(^e, ^Filter.Ecto.pattern(:starts_with, value)))
    end
  end

  defp decode_trace_id(hex) when is_binary(hex) do
    case Base.decode16(hex, case: :mixed) do
      {:ok, id} when byte_size(id) == 16 -> {:ok, id}
      _invalid -> :error
    end
  end

  defp ratio(_part, 0), do: nil
  defp ratio(part, total), do: part / total

  defp workflow_records(project_id, app_id, opts) do
    traces =
      from(t in Trace,
        as: :trace,
        where: t.project_id == ^project_id and t.application_id == ^app_id,
        order_by: [desc: t.started_at],
        limit: ^Keyword.get(opts, :limit, 500)
      )
      |> maybe_where(:environment, opts[:environment])
      |> maybe_where(:release, opts[:release])
      |> maybe_filter(opts[:filter])
      |> Repo.all()

    trace_ids = Enum.map(traces, & &1.trace_id)

    spans =
      Repo.all(
        from s in Span,
          where: s.project_id == ^project_id and s.trace_id in ^trace_ids,
          order_by: [asc: s.started_at, asc: s.span_id]
      )
      |> Enum.group_by(& &1.trace_id)

    links =
      Repo.all(
        from l in SpanLink, where: l.project_id == ^project_id and l.trace_id in ^trace_ids
      )
      |> Enum.group_by(& &1.trace_id)

    correlations =
      Repo.all(
        from c in Correlation,
          join: r in RequestRecord,
          on: r.id == c.gateway_request_id and r.project_id == c.project_id,
          left_join: s in Span,
          on:
            s.project_id == c.project_id and s.trace_id == c.trace_id and s.span_id == c.span_id,
          where: c.project_id == ^project_id and c.trace_id in ^trace_ids,
          select: %{correlation: c, request: r, span: s}
      )
      |> Enum.group_by(& &1.correlation.trace_id)

    outcomes =
      Repo.all(from o in Outcome, where: o.project_id == ^project_id and o.trace_id in ^trace_ids)
      |> Enum.group_by(& &1.trace_id)

    Enum.map(traces, fn trace ->
      trace_spans = Map.get(spans, trace.trace_id, [])
      trace_correlations = Map.get(correlations, trace.trace_id, [])

      %{
        trace: trace,
        spans: trace_spans,
        correlations: trace_correlations,
        outcomes: Map.get(outcomes, trace.trace_id, []),
        analysis: Workflow.analyze(trace_spans, Map.get(links, trace.trace_id, [])),
        cost: correlation_cost(trace_correlations)
      }
    end)
  end

  defp path_rows(records) do
    records
    |> Enum.group_by(fn record ->
      {record.trace.workflow_name || record.trace.name, record.analysis.path_fingerprint}
    end)
    |> Enum.map(fn {{workflow_name, fingerprint}, members} ->
      %{
        workflow_name: workflow_name,
        path_fingerprint: fingerprint,
        revisions: members |> Enum.map(& &1.analysis.path_revision) |> Enum.uniq() |> length(),
        workflow_versions:
          members
          |> Enum.map(& &1.trace.workflow_version)
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq()
          |> Enum.sort(),
        runs: length(members),
        nodes: aggregate_nodes(members),
        edges: aggregate_edges(members),
        elapsed_p50_us: percentile(members, & &1.analysis.elapsed_us, 0.50),
        elapsed_p95_us: percentile(members, & &1.analysis.elapsed_us, 0.95),
        critical_p50_us: percentile(members, & &1.analysis.critical_active_us, 0.50),
        critical_p95_us: percentile(members, & &1.analysis.critical_active_us, 0.95),
        decomposition: aggregate_decomposition(members),
        cost: aggregate_cost(members)
      }
    end)
    |> Enum.sort_by(&{-&1.runs, &1.workflow_name || ""})
  end

  defp aggregate_nodes(records) do
    records
    |> Enum.flat_map(fn record ->
      Enum.map(record.analysis.nodes, &Map.put(&1, :run_trace_id, record.trace.trace_id))
    end)
    |> Enum.group_by(& &1.id)
    |> Enum.map(fn {_id, nodes} ->
      first = hd(nodes)

      %{
        id: first.id,
        name: first.name,
        kind: first.kind,
        versions: nodes |> Enum.flat_map(& &1.versions) |> Enum.uniq() |> Enum.sort(),
        runs: nodes |> Enum.map(& &1.run_trace_id) |> Enum.uniq() |> length(),
        calls: Enum.sum(Enum.map(nodes, & &1.calls)),
        duration_us: Enum.sum(Enum.map(nodes, & &1.duration_us)),
        errors: Enum.sum(Enum.map(nodes, & &1.errors)),
        retries: Enum.sum(Enum.map(nodes, & &1.retries)),
        branches: nodes |> Enum.flat_map(& &1.branches) |> Enum.uniq() |> Enum.sort()
      }
    end)
    |> Enum.sort_by(&{&1.name, &1.kind})
  end

  defp aggregate_edges(records) do
    records
    |> Enum.flat_map(& &1.analysis.edges)
    |> Enum.group_by(&{&1.from_id, &1.to_id, &1.relation})
    |> Enum.map(fn {_key, edges} ->
      first = hd(edges)
      %{first | calls: Enum.sum(Enum.map(edges, & &1.calls))}
    end)
    |> Enum.sort_by(&{&1.from_name, &1.to_name, &1.relation})
  end

  defp aggregate_decomposition(records) do
    keys =
      records
      |> List.first(%{analysis: %{decomposition: %{}}})
      |> get_in([:analysis, :decomposition])
      |> Map.keys()

    Map.new(keys, fn key ->
      {key, Enum.sum(Enum.map(records, &Map.get(&1.analysis.decomposition, key, 0)))}
    end)
  end

  defp comparison_rows(records, dimension) do
    records
    |> Enum.group_by(&dimension_value(&1.trace, dimension))
    |> Enum.flat_map(fn {value, members} -> comparison_group(dimension, value, members) end)
    |> Enum.sort_by(&{&1.value || "", &1.name || "", &1.rubric_name || ""})
  end

  defp comparison_group(dimension, value, records) do
    outcome_groups =
      records
      |> Enum.flat_map(fn record -> Enum.map(record.outcomes, &{record, &1}) end)
      |> Enum.group_by(fn {_record, outcome} ->
        {outcome.name, outcome.value_type, outcome.unit, outcome.rubric_name,
         outcome.rubric_version}
      end)

    if outcome_groups == %{} do
      [comparison_row(dimension, value, records, nil, [])]
    else
      Enum.map(outcome_groups, fn {key, outcomes} ->
        comparison_row(dimension, value, records, key, outcomes)
      end)
    end
  end

  defp comparison_row(dimension, value, records, outcome_key, outcome_records) do
    reported_ids =
      outcome_records
      |> Enum.map(fn {record, _outcome} -> record.trace.trace_id end)
      |> Enum.uniq()

    eligible_records =
      outcome_records
      |> Enum.filter(fn {_record, outcome} -> outcome.eligible end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.uniq_by(& &1.trace.trace_id)

    successful_records =
      outcome_records
      |> Enum.filter(fn {_record, outcome} ->
        outcome.eligible and outcome.value_boolean == true
      end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.uniq_by(& &1.trace.trace_id)

    {name, value_type, unit, rubric_name, rubric_version} =
      outcome_key || {nil, nil, nil, nil, nil}

    %{
      dimension: dimension,
      value: value,
      runs: length(records),
      name: name,
      value_type: value_type,
      unit: unit,
      rubric_name: rubric_name,
      rubric_version: rubric_version,
      reported_runs: length(reported_ids),
      denominator: length(records),
      coverage: ratio(length(reported_ids), length(records)) || 0.0,
      eligible_runs: length(eligible_records),
      successful_runs:
        if(value_type in [nil, "boolean"], do: length(successful_records), else: nil),
      outcome_sources:
        outcome_records
        |> Enum.map(fn {_record, outcome} -> outcome.source_kind end)
        |> Enum.uniq()
        |> Enum.sort(),
      elapsed_p50_us: percentile(records, & &1.analysis.elapsed_us, 0.50),
      elapsed_p95_us: percentile(records, & &1.analysis.elapsed_us, 0.95),
      critical_p50_us: percentile(records, & &1.analysis.critical_active_us, 0.50),
      critical_p95_us: percentile(records, & &1.analysis.critical_active_us, 0.95),
      cost: aggregate_cost(records),
      eligible_cost: aggregate_cost(eligible_records),
      cost_per_eligible_outcome: cost_per(eligible_records, length(eligible_records)),
      cost_per_successful_outcome: cost_per(successful_records, length(successful_records)),
      window_start:
        records |> Enum.map(& &1.trace.started_at) |> Enum.min(DateTime, fn -> nil end),
      window_end:
        records
        |> Enum.map(& &1.trace.ended_at)
        |> Enum.reject(&is_nil/1)
        |> Enum.max(DateTime, fn -> nil end)
    }
  end

  defp intelligence_findings(records) do
    direct =
      Enum.flat_map(records, fn record ->
        Enum.map(record.analysis.findings, &Map.put(&1, :trace_id, record.trace.trace_id))
      end)

    efficiency =
      records
      |> path_rows()
      |> Enum.flat_map(fn path ->
        for node <- path.nodes, node.kind in ~w(agent tool retrieval) do
          %{
            kind: efficiency_kind(node.kind),
            node: node.name,
            path_fingerprint: path.path_fingerprint,
            evidence: %{
              runs: node.runs,
              calls: node.calls,
              errors: node.errors,
              retries: node.retries,
              observed_duration_us: node.duration_us,
              share_of_elapsed: ratio(node.duration_us, max(path.decomposition.observed_us, 1))
            }
          }
        end
      end)

    direct ++ efficiency
  end

  defp efficiency_kind("agent"), do: :agent_node_efficiency
  defp efficiency_kind("tool"), do: :tool_efficiency
  defp efficiency_kind("retrieval"), do: :retrieval_efficiency

  defp debt_candidates(records, min_occurrences) do
    records
    |> Enum.flat_map(fn record ->
      Enum.map(record.spans, &{record, &1})
    end)
    |> Enum.filter(fn {_record, span} -> span.kind in ~w(agent model) end)
    |> Enum.group_by(fn {_record, span} -> {span.kind, Workflow.normalized_name(span)} end)
    |> Enum.map(fn {{kind, name}, members} -> debt_candidate(kind, name, members) end)
    |> Enum.filter(&(&1.occurrences >= min_occurrences and &1.runs >= 2))
    |> Enum.sort_by(&{-&1.occurrences, &1.name})
  end

  defp debt_candidate(kind, name, members) do
    records = members |> Enum.map(&elem(&1, 0)) |> Enum.uniq_by(& &1.trace.trace_id)

    span_ids =
      MapSet.new(members, fn {record, span} -> {record.trace.trace_id, span.span_id} end)

    correlations =
      records
      |> Enum.flat_map(& &1.correlations)
      |> Enum.filter(fn entry ->
        MapSet.member?(span_ids, {entry.correlation.trace_id, entry.correlation.span_id})
      end)

    %{
      id: debt_id(kind, name),
      status: :candidate,
      kind: kind,
      name: name,
      occurrences: length(members),
      runs: length(records),
      cost: correlation_cost(correlations),
      replacement_build_cost: :unknown,
      replacement_runtime_cost: :unknown,
      outcome_evidence: outcome_evidence(records)
    }
  end

  defp outcome_evidence(records) do
    denominator = length(records)

    records
    |> Enum.flat_map(& &1.outcomes)
    |> Enum.group_by(&{&1.name, &1.value_type, &1.unit, &1.rubric_name, &1.rubric_version})
    |> Enum.map(fn {{name, value_type, unit, rubric_name, rubric_version}, outcomes} ->
      reported_ids = outcomes |> Enum.map(& &1.trace_id) |> Enum.uniq()

      eligible_ids =
        outcomes |> Enum.filter(& &1.eligible) |> Enum.map(& &1.trace_id) |> Enum.uniq()

      successful_ids =
        outcomes
        |> Enum.filter(&(&1.eligible and &1.value_boolean == true))
        |> Enum.map(& &1.trace_id)
        |> Enum.uniq()

      %{
        name: name,
        value_type: value_type,
        unit: unit,
        rubric_name: rubric_name,
        rubric_version: rubric_version,
        reported_runs: length(reported_ids),
        eligible_runs: length(eligible_ids),
        successful_runs: if(value_type == "boolean", do: length(successful_ids), else: nil),
        denominator: denominator,
        coverage: ratio(length(reported_ids), denominator)
      }
    end)
    |> Enum.sort_by(&{&1.name, &1.rubric_name, &1.rubric_version})
  end

  defp dimension_value(trace, :workflow_version), do: trace.workflow_version
  defp dimension_value(trace, :release), do: trace.release

  defp dimension_value(trace, :experiment) do
    case {trace.experiment_name, trace.experiment_variant} do
      {nil, nil} -> nil
      {name, nil} -> name
      {nil, variant} -> variant
      {name, variant} -> name <> ":" <> variant
    end
  end

  defp dimension_value(trace, :cohort), do: trace.cohort

  defp aggregate_cost(records),
    do: records |> Enum.flat_map(& &1.correlations) |> correlation_cost()

  defp correlation_cost(correlations) do
    priced = for %{request: %{cost_usd: %Decimal{} = cost}} <- correlations, do: cost
    unpriced = Enum.count(correlations, & &1.request.unpriced)

    %{
      requests: length(correlations),
      unpriced_requests: unpriced,
      cost_usd: complete_decimal_sum(priced, unpriced)
    }
  end

  defp cost_per(_records, 0), do: nil

  defp cost_per(records, denominator) do
    case aggregate_cost(records) do
      %{cost_usd: %Decimal{} = amount} -> Decimal.div(amount, denominator)
      _incomplete -> nil
    end
  end

  defp complete_decimal_sum(_priced, unpriced) when unpriced > 0, do: nil
  defp complete_decimal_sum([], 0), do: nil
  defp complete_decimal_sum(priced, 0), do: Enum.reduce(priced, Decimal.new(0), &Decimal.add/2)

  defp percentile([], _mapper, _percentile), do: nil

  defp percentile(records, mapper, percentile) do
    values = records |> Enum.map(mapper) |> Enum.reject(&is_nil/1) |> Enum.sort()

    case values do
      [] -> nil
      _ -> Enum.at(values, max(ceil(length(values) * percentile) - 1, 0))
    end
  end

  defp debt_id(kind, name) do
    :crypto.hash(:sha256, [kind, "\0", name])
    |> Base.encode16(case: :lower)
    |> binary_part(0, 20)
  end
end
