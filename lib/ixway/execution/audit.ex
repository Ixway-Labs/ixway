defmodule Ixway.Execution.Audit do
  @moduledoc "Mixed-source invariants for the live application execution corpus."

  import Ecto.Query

  alias Ixway.Execution.{
    Correlation,
    IngestConflict,
    Span,
    SpanContent,
    SpanEvent,
    SpanLink,
    Trace,
    Workflow
  }

  alias Ixway.Observe.RequestRecord
  alias Ixway.Repo

  @doc "Checks correlations and attribution across application telemetry and gateway observations."
  @spec findings(since :: DateTime.t() | nil) :: [String.t()]
  def findings(since \\ nil) do
    span_count_findings(since) ++
      path_fingerprint_findings(since) ++
      sampling_findings(since) ++
      cross_project_findings(since) ++
      duplicate_correlation_findings(since) ++
      orphan_parent_findings(since) ++
      duplicate_tool_findings(since) ++
      operation_classification_findings(since) ++
      event_findings(since) ++
      conflict_findings(since)
  end

  defp path_fingerprint_findings(since) do
    traces = Trace |> trace_since(since) |> Repo.all()

    span_query =
      from s in Span,
        join: t in Trace,
        on: t.project_id == s.project_id and t.trace_id == s.trace_id,
        order_by: [asc: s.started_at, asc: s.span_id],
        select: s

    link_query =
      from l in SpanLink,
        join: t in Trace,
        on: t.project_id == l.project_id and t.trace_id == l.trace_id,
        select: l

    spans = grouped_by_trace(span_query, since)
    links = grouped_by_trace(link_query, since)

    traces
    |> Enum.flat_map(fn trace ->
      key = {trace.project_id, trace.trace_id}
      analysis = Workflow.analyze(Map.get(spans, key, []), Map.get(links, key, []))

      if path_fingerprints_match?(trace, analysis) do
        []
      else
        ["trace #{hex(trace.trace_id)} has stale workflow path fingerprints"]
      end
    end)
  end

  defp grouped_by_trace(query, since) do
    query
    |> trace_join_since(since)
    |> Repo.all()
    |> Enum.group_by(&{&1.project_id, &1.trace_id})
  end

  defp trace_since(query, nil), do: query
  defp trace_since(query, since), do: from(t in query, where: t.started_at >= ^since)

  defp trace_join_since(query, nil), do: query

  defp trace_join_since(query, since),
    do: from([_item, t] in query, where: t.started_at >= ^since)

  defp path_fingerprints_match?(trace, analysis) do
    legacy? = is_nil(trace.path_fingerprint) and is_nil(trace.path_revision)

    current? =
      trace.path_fingerprint == analysis.path_fingerprint and
        trace.path_revision == analysis.path_revision

    legacy? or current?
  end

  defp sampling_findings(since) do
    query =
      from s in Span,
        left_join: c in SpanContent,
        on: c.span_id == s.id,
        where:
          (s.content_sampled and not s.detail_sampled) or
            (not s.content_sampled and not is_nil(c.id)),
        select:
          {s.trace_id, s.span_id, s.detail_sampled, s.content_sampled, not is_nil(c.id),
           s.started_at}

    query = if since, do: from([s, _c] in query, where: s.started_at >= ^since), else: query

    query
    |> Repo.all()
    |> Enum.map(fn {trace_id, span_id, detail?, content?, content_row?, _started_at} ->
      "trace #{hex(trace_id)} span #{hex(span_id)} has invalid sampling state " <>
        "detail=#{detail?} content=#{content?} content_row=#{content_row?}"
    end)
  end

  defp span_count_findings(since) do
    query =
      from t in Trace,
        left_join: s in Span,
        on: s.project_id == t.project_id and s.trace_id == t.trace_id,
        group_by: [t.id, t.trace_id, t.span_count],
        having: count(s.id) != t.span_count,
        select: {t.trace_id, t.span_count, count(s.id)}

    query
    |> since(queryable: :trace, since: since)
    |> Repo.all()
    |> Enum.map(fn {trace_id, declared, actual} ->
      "trace #{hex(trace_id)} records #{declared} span(s), but #{actual} are durable"
    end)
  end

  defp cross_project_findings(since) do
    query =
      from c in Correlation,
        join: r in RequestRecord,
        on: r.id == c.gateway_request_id,
        where: r.project_id != c.project_id,
        select: {c.gateway_request_id, c.project_id, r.project_id, c.inserted_at}

    query
    |> since(queryable: :correlation, since: since)
    |> Repo.all()
    |> Enum.map(fn {request_id, correlation_project, request_project, _inserted_at} ->
      "gateway request #{request_id} correlation crosses project #{correlation_project} -> #{request_project}"
    end)
  end

  defp orphan_parent_findings(since) do
    query =
      from s in Span,
        left_join: parent in Span,
        on:
          parent.project_id == s.project_id and parent.trace_id == s.trace_id and
            parent.span_id == s.parent_span_id,
        where: not is_nil(s.parent_span_id) and is_nil(parent.id),
        select: {s.trace_id, s.span_id, s.started_at}

    query = if since, do: from(s in query, where: s.started_at >= ^since), else: query

    query
    |> Repo.all()
    |> Enum.map(fn {trace_id, span_id, _started_at} ->
      "trace #{hex(trace_id)} span #{hex(span_id)} has an orphaned parent"
    end)
  end

  defp duplicate_tool_findings(since) do
    query =
      from s in Span,
        where: s.kind == "tool",
        group_by: [
          s.project_id,
          s.trace_id,
          s.parent_span_id,
          s.definition_name,
          s.started_at,
          s.ended_at
        ],
        having: count(s.id) > 1,
        select: {s.trace_id, s.definition_name, count(s.id), max(s.started_at)}

    query = if since, do: from(s in query, where: s.started_at >= ^since), else: query

    query
    |> Repo.all()
    |> Enum.map(fn {trace_id, definition_name, count, _started_at} ->
      "trace #{hex(trace_id)} repeats tool #{definition_name || "unknown"} #{count} times with identical bounds"
    end)
  end

  defp operation_classification_findings(since) do
    query =
      from s in Span,
        where: s.adapter == "lemieux" and not s.detail_sampled and is_nil(s.operation_name),
        select: {s.trace_id, s.span_id, s.started_at}

    query = if since, do: from(s in query, where: s.started_at >= ^since), else: query

    query
    |> Repo.all()
    |> Enum.map(fn {trace_id, span_id, _started_at} ->
      "trace #{hex(trace_id)} Lemieux span #{hex(span_id)} lost its operation classification"
    end)
  end

  defp event_findings(since) do
    cross_project =
      from e in SpanEvent,
        join: s in Span,
        on: s.id == e.span_id,
        where: s.project_id != e.project_id or s.trace_id != e.trace_id,
        select: {e.trace_id, e.owner_span_id, e.event_index, e.observed_at}

    malformed =
      from e in SpanEvent,
        where: e.name == "" or e.event_index < 0 or e.dropped_attributes_count < 0,
        select: {e.trace_id, e.owner_span_id, e.event_index, e.observed_at}

    cross_project =
      if since,
        do: from([e, _s] in cross_project, where: e.observed_at >= ^since),
        else: cross_project

    malformed =
      if since, do: from(e in malformed, where: e.observed_at >= ^since), else: malformed

    cross_project_findings =
      cross_project
      |> Repo.all()
      |> Enum.map(fn {trace_id, span_id, index, _observed_at} ->
        "trace #{hex(trace_id)} span #{hex(span_id)} event #{index} crosses project boundaries"
      end)

    malformed_findings =
      malformed
      |> Repo.all()
      |> Enum.map(fn {trace_id, span_id, index, _observed_at} ->
        "trace #{hex(trace_id)} span #{hex(span_id)} event #{index} is malformed"
      end)

    cross_project_findings ++ malformed_findings
  end

  defp duplicate_correlation_findings(since) do
    query =
      from c in Correlation,
        group_by: [c.project_id, c.gateway_request_id],
        having: count(c.span_id, :distinct) > 1,
        select: {c.gateway_request_id, count(c.span_id, :distinct), max(c.inserted_at)}

    query
    |> since(queryable: :correlation_aggregate, since: since)
    |> Repo.all()
    |> Enum.map(fn {request_id, count, _inserted_at} ->
      "gateway request #{request_id} is joined to #{count} application spans"
    end)
  end

  defp conflict_findings(since) do
    query =
      from c in IngestConflict,
        group_by: c.project_id,
        select: {c.project_id, sum(c.occurrences), max(c.last_seen_at)}

    query
    |> since(queryable: :conflict, since: since)
    |> Repo.all()
    |> Enum.map(fn {project_id, count, _last_seen_at} ->
      "project #{project_id} has #{count} conflicting execution delivery occurrence(s)"
    end)
  end

  defp since(query, opts),
    do: apply_since(query, Keyword.fetch!(opts, :queryable), Keyword.get(opts, :since))

  defp apply_since(query, _kind, nil), do: query

  defp apply_since(query, :trace, since),
    do: from(t in query, where: t.started_at >= ^since)

  defp apply_since(query, :correlation, since),
    do: from([c, _r] in query, where: c.inserted_at >= ^since)

  defp apply_since(query, :correlation_aggregate, since),
    do: from(c in query, where: c.inserted_at >= ^since)

  defp apply_since(query, :conflict, since),
    do: from(c in query, where: c.last_seen_at >= ^since)

  defp hex(value), do: Base.encode16(value, case: :lower)
end
