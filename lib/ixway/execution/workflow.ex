defmodule Ixway.Execution.Workflow do
  @moduledoc """
  Source-neutral workflow topology, causal timing, and factual efficiency findings.

  Topology fingerprints use normalized definition names and edges, never trace
  or span IDs. Revision fingerprints add declared definition versions. Timing
  uses interval unions and exclusive parent time so nested and parallel spans
  are not double-counted.
  """

  @wait_kinds ~w(queue approval)
  @decomposition_kinds [
    {"queue", :queue_us},
    {"approval", :approval_us},
    {"retrieval", :retrieval_us},
    {"tool", :tool_us},
    {"model", :model_us},
    {"agent", :agent_us},
    {"guardrail", :guardrail_us},
    {"evaluator", :evaluator_us},
    {"embedding", :embedding_us},
    {"reranker", :reranker_us},
    {"prompt", :prompt_us},
    {"parser", :parser_us},
    {"custom", :custom_us}
  ]

  @type analysis :: map()

  @doc "Builds the workflow graph, causal timing and efficiency findings from spans and optional links."
  @spec analyze(spans :: [map()], links :: [map()]) :: analysis()
  def analyze(spans, links \\ []) do
    # On the clock: a tuple holding the DateTime itself compares structurally,
    # where `microsecond` sorts before `minute`.
    spans = Enum.sort_by(spans, &{DateTime.to_unix(&1.started_at, :microsecond), &1.span_id})
    indexed = Map.new(spans, &{&1.span_id, &1})
    node_keys = Map.new(spans, &{&1.span_id, topology_key(&1)})
    edges = edges(spans, links, indexed, node_keys)
    nodes = nodes(spans)
    root = observed_root(spans)
    elapsed_us = if(root, do: duration_us(root), else: observed_elapsed_us(spans))
    {critical_active_us, critical_ids} = critical_chain(spans, links, indexed)
    decomposition = decomposition(spans, root, elapsed_us)

    %{
      path_fingerprint:
        fingerprint({Enum.map(nodes, &topology_projection/1), edge_projection(edges)}),
      path_revision:
        fingerprint({Enum.map(nodes, &revision_projection/1), edge_projection(edges)}),
      nodes: nodes,
      edges: edges,
      elapsed_us: elapsed_us,
      critical_path_us: critical_active_us,
      critical_active_us: critical_active_us,
      critical_span_ids: critical_ids,
      critical_names: Enum.map(critical_ids, &definition_name(Map.fetch!(indexed, &1))),
      decomposition: decomposition,
      findings: findings(spans)
    }
  end

  @doc "Stable display name for a workflow definition, with volatile identity tokens removed."
  @spec normalized_name(span_or_name :: map() | String.t()) :: String.t()
  def normalized_name(span) when is_map(span), do: span |> definition_name() |> normalized_name()

  def normalized_name(name) when is_binary(name) do
    name
    |> String.trim()
    |> String.downcase()
    |> String.replace(~r/[0-9a-f]{8}-[0-9a-f-]{27,}/i, "{id}")
    |> String.replace(~r/\b[0-9a-f]{16,}\b/i, "{id}")
    |> String.replace(~r/\b\d{4,}\b/, "{n}")
    |> String.replace(~r/[^a-z0-9{}]+/, "-")
    |> String.trim("-")
  end

  def normalized_name(_missing), do: "unnamed"

  defp nodes(spans) do
    spans
    |> Enum.group_by(&topology_key/1)
    |> Enum.map(fn {{kind, name}, members} ->
      versions =
        members
        |> Enum.map(&definition_version/1)
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()
        |> Enum.sort()

      %{
        id: stable_id({kind, name}),
        name: name,
        kind: kind,
        versions: versions,
        calls: length(members),
        duration_us: interval_union_us(Enum.map(members, &interval/1)),
        errors: Enum.count(members, &error?/1),
        retries: Enum.count(members, &(retry_attempt(&1) > 1)),
        branches:
          members
          |> Enum.map(&branch_name/1)
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq()
          |> Enum.sort()
      }
    end)
    |> Enum.sort_by(&{&1.name, &1.kind})
  end

  defp edges(spans, links, indexed, node_keys) do
    parent_edges =
      for span <- spans,
          parent_id = Map.get(span, :parent_span_id),
          not is_nil(parent_id),
          Map.has_key?(indexed, parent_id),
          do: {Map.fetch!(node_keys, parent_id), Map.fetch!(node_keys, span.span_id), "parent"}

    link_edges =
      for link <- links,
          link.linked_trace_id == link.trace_id,
          link.trace_id == Map.get(indexed[link.span_id] || %{}, :trace_id),
          Map.has_key?(indexed, link.linked_span_id),
          Map.has_key?(indexed, link.span_id),
          do:
            {Map.fetch!(node_keys, link.linked_span_id), Map.fetch!(node_keys, link.span_id),
             "link"}

    (parent_edges ++ link_edges)
    |> Enum.frequencies()
    |> Enum.map(fn {{{from_kind, from_name}, {to_kind, to_name}, relation}, calls} ->
      %{
        from_id: stable_id({from_kind, from_name}),
        from_name: from_name,
        to_id: stable_id({to_kind, to_name}),
        to_name: to_name,
        relation: relation,
        calls: calls
      }
    end)
    |> Enum.sort_by(&{&1.from_name, &1.to_name, &1.relation})
  end

  defp observed_root(spans) do
    spans
    |> Enum.filter(&is_nil(Map.get(&1, :parent_span_id)))
    |> Enum.max_by(&duration_us/1, fn -> nil end)
  end

  defp observed_elapsed_us([]), do: 0

  defp observed_elapsed_us(spans) do
    first = spans |> Enum.min_by(& &1.started_at, DateTime) |> Map.fetch!(:started_at)
    last = spans |> Enum.max_by(& &1.ended_at, DateTime) |> Map.fetch!(:ended_at)
    DateTime.diff(last, first, :microsecond)
  end

  defp critical_chain([], _links, _indexed), do: {0, []}

  defp critical_chain(spans, links, indexed) do
    parent_dependencies =
      spans
      |> Enum.filter(&Map.has_key?(indexed, Map.get(&1, :parent_span_id)))
      |> Enum.map(&{&1.parent_span_id, &1.span_id})

    link_dependencies =
      for link <- links,
          link.linked_trace_id == link.trace_id,
          Map.has_key?(indexed, link.linked_span_id),
          Map.has_key?(indexed, link.span_id),
          do: {link.linked_span_id, link.span_id}

    children =
      (parent_dependencies ++ link_dependencies)
      |> Enum.uniq()
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    roots = Enum.filter(spans, &is_nil(Map.get(&1, :parent_span_id)))
    roots = if roots == [], do: spans, else: roots

    roots
    |> Enum.map(&critical_from(&1.span_id, indexed, children, %{}))
    |> Enum.max_by(&elem(&1, 0), fn -> {0, []} end)
  end

  @spec critical_from(
          span_id :: binary(),
          indexed :: %{binary() => map()},
          children :: %{binary() => [binary()]},
          visiting :: %{optional(binary()) => true}
        ) :: {non_neg_integer(), [binary()]}
  defp critical_from(span_id, indexed, children, visiting) do
    if Map.has_key?(visiting, span_id) do
      {0, []}
    else
      span = Map.fetch!(indexed, span_id)
      child_ids = Map.get(children, span_id, [])
      child_intervals = Enum.map(child_ids, &interval(Map.fetch!(indexed, &1)))
      exclusive = max(duration_us(span) - clipped_union_us(child_intervals, interval(span)), 0)
      visiting = Map.put(visiting, span_id, true)

      {child_score, child_path} =
        child_ids
        |> Enum.map(&critical_from(&1, indexed, children, visiting))
        |> Enum.max_by(&elem(&1, 0), fn -> {0, []} end)

      {exclusive + child_score, [span_id | child_path]}
    end
  end

  defp decomposition(spans, root, elapsed_us) do
    detailed = if(root, do: Enum.reject(spans, &(&1.span_id == root.span_id)), else: spans)

    by_kind =
      Map.new(@decomposition_kinds, fn {kind, key} ->
        intervals = for span <- detailed, Map.get(span, :kind) == kind, do: interval(span)
        {key, interval_union_us(intervals)}
      end)

    observed_intervals = Enum.map(detailed, &interval/1)
    wait_intervals = for span <- detailed, Map.get(span, :kind) in @wait_kinds, do: interval(span)
    wait_us = interval_union_us(wait_intervals)
    observed_us = interval_union_us(observed_intervals)

    by_kind
    |> Map.put(:wait_us, wait_us)
    |> Map.put(:observed_us, observed_us)
    |> Map.put(:unattributed_us, max(elapsed_us - observed_us, 0))
  end

  defp findings(spans) do
    node_findings =
      spans
      |> Enum.group_by(&topology_key/1)
      |> Enum.flat_map(fn {{kind, name}, members} -> node_findings(kind, name, members) end)

    branch_findings =
      for span <- spans,
          branch = branch_name(span),
          is_binary(branch),
          Map.get(span, :attributes, %{})["ixway.branch.outcome"] == "abandoned" do
        %{
          kind: :branch_fallout,
          branch: branch,
          node: normalized_name(span),
          evidence: %{spans: 1, status: "abandoned"}
        }
      end

    node_findings ++ branch_findings
  end

  defp node_findings(kind, name, members) do
    attempts = Enum.map(members, &retry_attempt/1)
    errors = Enum.count(members, &error?/1)
    successes = length(members) - errors

    retry =
      if Enum.max(attempts, fn -> 0 end) > 1 or length(members) > trace_count(members) do
        [
          %{
            kind: :retry,
            node: name,
            evidence: %{calls: length(members), traces: trace_count(members)}
          }
        ]
      else
        []
      end

    recovery =
      if kind == "tool" and errors > 0 and successes > 0 do
        [%{kind: :tool_recovery, node: name, evidence: %{errors: errors, successes: successes}}]
      else
        []
      end

    failure =
      if kind == "tool" and errors > 0 do
        [%{kind: :tool_failure, node: name, evidence: %{errors: errors, calls: length(members)}}]
      else
        []
      end

    retry ++ recovery ++ failure
  end

  defp trace_count(members), do: members |> Enum.map(& &1.trace_id) |> Enum.uniq() |> length()
  defp error?(span), do: (Map.get(span, :status_code) || 0) > 1
  defp retry_attempt(span), do: Map.get(span, :retry_attempt) || 0
  defp branch_name(span), do: Map.get(span, :branch_name)
  defp definition_version(span), do: Map.get(span, :definition_version)
  defp definition_name(span), do: Map.get(span, :definition_name) || Map.get(span, :name)
  defp topology_key(span), do: {Map.get(span, :kind) || "custom", normalized_name(span)}

  defp topology_projection(node),
    do: {node.kind, node.name, node.calls, node.branches}

  defp revision_projection(node),
    do: {node.kind, node.name, node.calls, node.branches, node.versions}

  defp edge_projection(edges),
    do: Enum.map(edges, &{&1.from_name, &1.to_name, &1.relation, &1.calls})

  defp duration_us(span), do: DateTime.diff(span.ended_at, span.started_at, :microsecond)
  defp interval(span), do: {span.started_at, span.ended_at}

  defp clipped_union_us(intervals, {lower, upper}) do
    intervals
    |> Enum.map(fn {start, finish} -> {later(start, lower), earlier(finish, upper)} end)
    |> Enum.filter(fn {start, finish} -> DateTime.before?(start, finish) end)
    |> interval_union_us()
  end

  defp interval_union_us([]), do: 0

  defp interval_union_us(intervals) do
    intervals
    |> Enum.sort_by(&elem(&1, 0), DateTime)
    |> Enum.reduce([], &merge_interval/2)
    |> Enum.reduce(0, fn {start, finish}, total ->
      total + DateTime.diff(finish, start, :microsecond)
    end)
  end

  defp merge_interval(interval, []), do: [interval]

  defp merge_interval({start, finish}, [{current_start, current_finish} | rest]) do
    if DateTime.compare(start, current_finish) in [:lt, :eq] do
      [{current_start, later(finish, current_finish)} | rest]
    else
      [{start, finish}, {current_start, current_finish} | rest]
    end
  end

  defp earlier(left, right), do: if(DateTime.before?(left, right), do: left, else: right)
  defp later(left, right), do: if(DateTime.after?(left, right), do: left, else: right)

  defp fingerprint(term),
    do: :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))

  defp stable_id(term),
    do: term |> fingerprint() |> Base.encode16(case: :lower) |> binary_part(0, 16)
end
