defmodule Ixway.Execution.WorkflowTest do
  use ExUnit.Case, async: true

  alias Ixway.Execution.Workflow

  test "normalizes a stable topology across random identities and revisions" do
    first = fixture_spans(:crypto.strong_rand_bytes(16), "1")
    second = fixture_spans(:crypto.strong_rand_bytes(16), "2")

    first_analysis = Workflow.analyze(first)
    second_analysis = Workflow.analyze(second)

    assert first_analysis.path_fingerprint == second_analysis.path_fingerprint
    refute first_analysis.path_revision == second_analysis.path_revision

    assert Enum.map(first_analysis.nodes, & &1.name) == [
             "approval",
             "draft",
             "retrieve",
             "support"
           ]

    assert Enum.any?(first_analysis.edges, &(&1.from_name == "support" and &1.to_name == "draft"))
  end

  test "a rootless trace's elapsed time runs from its earliest start on the clock" do
    # Erlang compares DateTime structs field by field and `microsecond` comes
    # before `minute`, so a structural `min_by` picked the span whose start
    # had the smaller microseconds — the later one here — and the elapsed time
    # lost the minute between them.
    trace = :crypto.strong_rand_bytes(16)
    earlier = ~U[2026-10-07 10:01:00.900000Z]
    later = ~U[2026-10-07 10:02:00.100000Z]

    spans = [
      span(trace, "a", "absent-parent", "fetch", "tool", earlier, 100_000, version: "1"),
      span(trace, "b", "absent-parent", "answer", "model", later, 180_000_000, version: "1")
    ]

    # From 10:01:00.900 to 10:05:00.100.
    assert Workflow.analyze(spans).elapsed_us == 239_200_000
  end

  test "derives a causal critical path and non-overlapping wait decomposition" do
    analysis = Workflow.analyze(fixture_spans(:crypto.strong_rand_bytes(16), "1"))

    assert analysis.elapsed_us == 9_000_000
    assert analysis.critical_path_us == 5_600_000
    assert analysis.critical_active_us == 5_600_000
    assert analysis.critical_names == ["support", "draft"]
    assert analysis.decomposition.retrieval_us == 1_000_000
    assert analysis.decomposition.approval_us == 2_400_000
    assert analysis.decomposition.wait_us == 2_400_000
    assert analysis.decomposition.unattributed_us == 1_900_000
  end

  test "span links extend the causal chain across sequential sibling stages" do
    spans = fixture_spans(:crypto.strong_rand_bytes(16), "1")
    by_name = Map.new(spans, &{&1.name, &1})

    links = [
      link(by_name["retrieve"], by_name["draft"]),
      link(by_name["draft"], by_name["approval"])
    ]

    analysis = Workflow.analyze(spans, links)

    assert analysis.critical_active_us == 9_000_000
    assert analysis.critical_names == ["support", "retrieve", "draft", "approval"]
    assert Enum.count(analysis.edges, &(&1.relation == "link")) == 2
  end

  test "reports retry, recovery, branch fallout, and recurrence without a blended score" do
    spans = fixture_spans(:crypto.strong_rand_bytes(16), "1") ++ retry_spans()
    analysis = Workflow.analyze(spans)

    assert Enum.any?(analysis.findings, &(&1.kind == :retry and &1.node == "update-ticket"))

    assert Enum.any?(
             analysis.findings,
             &(&1.kind == :tool_recovery and &1.node == "update-ticket")
           )

    assert Enum.any?(analysis.findings, &(&1.kind == :branch_fallout and &1.branch == "policy"))
    refute Map.has_key?(analysis, :score)
  end

  defp fixture_spans(trace_id, version) do
    start = ~U[2026-08-23 12:00:00Z]
    root = :crypto.strong_rand_bytes(8)

    [
      span(trace_id, root, nil, "support", "workflow", start, 9_000_000, version: version),
      span(
        trace_id,
        :crypto.strong_rand_bytes(8),
        root,
        "retrieve",
        "retrieval",
        offset(start, 1_200_000),
        1_000_000,
        version: version
      ),
      span(
        trace_id,
        :crypto.strong_rand_bytes(8),
        root,
        "draft",
        "agent",
        offset(start, 2_300_000),
        3_700_000,
        version: version
      ),
      span(
        trace_id,
        :crypto.strong_rand_bytes(8),
        root,
        "approval",
        "approval",
        offset(start, 6_100_000),
        2_400_000,
        version: version
      )
    ]
  end

  defp retry_spans do
    trace_id = :crypto.strong_rand_bytes(16)
    start = ~U[2026-08-23 12:00:10Z]
    root = :crypto.strong_rand_bytes(8)

    [
      span(trace_id, root, nil, "retry-workflow", "workflow", start, 2_000_000, version: "1"),
      span(
        trace_id,
        :crypto.strong_rand_bytes(8),
        root,
        "update-ticket",
        "tool",
        start,
        400_000,
        version: "1",
        retry_attempt: 1,
        status_code: 2
      ),
      span(
        trace_id,
        :crypto.strong_rand_bytes(8),
        root,
        "update-ticket",
        "tool",
        offset(start, 500_000),
        300_000,
        version: "1",
        retry_attempt: 2
      ),
      span(
        trace_id,
        :crypto.strong_rand_bytes(8),
        root,
        "policy-check",
        "guardrail",
        offset(start, 900_000),
        200_000,
        version: "1",
        branch_name: "policy",
        attributes: %{"ixway.branch.outcome" => "abandoned"}
      )
    ]
  end

  defp span(trace_id, id, parent, name, kind, started_at, duration, opts) do
    %{
      trace_id: trace_id,
      span_id: id,
      parent_span_id: parent,
      name: name,
      definition_name: name,
      definition_version: Keyword.fetch!(opts, :version),
      kind: kind,
      started_at: started_at,
      ended_at: offset(started_at, duration),
      status_code: Keyword.get(opts, :status_code, 1),
      attributes: Keyword.get(opts, :attributes, %{}),
      branch_name: Keyword.get(opts, :branch_name),
      retry_attempt: Keyword.get(opts, :retry_attempt)
    }
  end

  defp offset(datetime, microseconds), do: DateTime.add(datetime, microseconds, :microsecond)

  defp link(from, to) do
    %{
      trace_id: to.trace_id,
      span_id: to.span_id,
      linked_trace_id: from.trace_id,
      linked_span_id: from.span_id,
      attributes: %{}
    }
  end
end
