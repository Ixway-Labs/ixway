defmodule Ixway.Efficiency.Overview do
  @moduledoc """
  The findings themselves, of every registered type, for an overview page:
  one row per supporting finding of the recommendations the caller may
  already list, with its type, tool and that type's own measurements; counts
  by type and the requests carrying a finding per day. Re-sent tool results
  keep their token, byte and cache figures in a separate `replay` summary,
  since other types have no such figures.

  Scope is decided by `Issues`' recommendation selection, with the examples
  the detail would show, so a finding the list or the detail
  would not show never appears here, and `own_only` means
  what it means there. Only measurements are read: a tool name comes from the
  `tool_calls` row paired with the finding's block or from the block's own
  tool name (a definition), and needs no stored content. Occurrence reads go through `Scope.requests/2`, the
  authorized request base.

  Bounded: at most 20 recommendations of each type are expanded (the most
  recently seen) and at most 50 findings of each, as in the detail. `totals` come from the
  recommendations' own unioned metrics, so a request that carries several
  findings is counted once. `read_page/2` shares impact reconstruction with the
  recommendation table while preserving both selections and their limits.
  """
  import Ecto.Query

  alias Ixway.Efficiency.{Catalog, IssueImpact, Issues, Method, Occurrence, Replay, Scope}
  alias Ixway.Observe.ContentBlock
  alias Ixway.Repo

  @issue_limit 20

  @type example :: %{
          id: String.t(),
          issue_id: String.t(),
          type_id: String.t(),
          type_label: String.t(),
          metrics: map(),
          tool: String.t() | nil,
          session_id: String.t() | nil,
          result_bytes: non_neg_integer() | nil,
          resent: non_neg_integer() | nil,
          tokens: non_neg_integer() | nil,
          bytes: non_neg_integer() | nil,
          requests: non_neg_integer() | nil,
          cache_hits: non_neg_integer(),
          cache_total: non_neg_integer(),
          review_state: String.t(),
          first_seen_at: DateTime.t() | nil,
          last_seen_at: DateTime.t() | nil
        }

  @doc "Summarizes visible findings across registered methods for the selected projects."
  @spec read(caller :: term(), opts :: keyword()) :: {:ok, map()} | {:error, atom()}
  def read(caller, opts \\ []) do
    scope = Scope.for_caller(caller, opts[:project_id])

    list_opts =
      opts
      |> Keyword.take([:own_only, :project_id, :status, :principal_id, :type_id, :bounds])
      |> Keyword.put(:limit, @issue_limit)

    with {:ok, listed} <- list(caller, list_opts),
         {:ok, counts} <- Issues.type_counts(caller, opts) do
      Ixway.Efficiency.deliver(scope, {:ok, summarize(caller, listed, counts, opts[:bounds])})
    end
  end

  @doc "The findings overview and recommendations, without reconstructing shared impacts twice."
  @spec read_page(caller :: term(), opts :: keyword()) :: {:ok, map()} | {:error, atom()}
  def read_page(caller, opts \\ []) do
    scope = Scope.for_caller(caller, opts[:project_id])

    with {:ok, listed} <- Issues.list_with_overview(caller, opts, @issue_limit),
         {:ok, counts} <- Issues.type_counts(caller, opts) do
      result = %{
        issues: listed.issues,
        overview: summarize(caller, listed.overview, counts, opts[:bounds])
      }

      Ixway.Efficiency.deliver(scope, {:ok, result})
    end
  end

  defp summarize(caller, listed, counts, bounds) do
    labels = type_labels()
    issues = Enum.map(listed, &elem(&1, 0))
    examples = Enum.flat_map(listed, fn {issue, examples} -> rows(issue, examples, labels) end)
    located = locate(caller, examples, bounds)
    examples = Enum.map(examples, &Map.merge(&1, Map.get(located.by_finding, &1.id, %{})))
    replay_issues = Enum.filter(issues, &(&1.type_id == Replay.type_id()))
    replay_rows = Enum.filter(examples, &(&1.type_id == Replay.type_id()))

    %{
      examples: examples,
      by_type: by_type(examples, labels, counts),
      by_day: by_day(located.days, labels),
      totals: totals(issues, examples, counts),
      replay: replay(replay_issues, replay_rows)
    }
  end

  # Each type is listed on its own, so a busy type cannot crowd the others out
  # of the expanded recommendations.
  defp list(caller, opts) do
    methods =
      case opts[:type_id] do
        types when is_binary(types) or is_list(types) ->
          Enum.filter(Method.all(), &(&1.type_id() in List.wrap(types)))

        _ ->
          Method.all()
      end

    Enum.reduce_while(methods, {:ok, []}, fn method, {:ok, acc} ->
      case Issues.list_with_examples(caller, Keyword.put(opts, :type_id, method.type_id())) do
        {:ok, listed} -> {:cont, {:ok, acc ++ listed}}
        error -> {:halt, error}
      end
    end)
  end

  @doc "Each registered type's display name: its finding library title."
  @spec type_labels() :: %{String.t() => String.t()}
  def type_labels do
    titles = Map.new(Catalog.definitions(), &{&1["type_id"], &1["title"]})
    Map.new(Method.type_ids(), &{&1, Map.get(titles, &1, &1)})
  end

  defp label(labels, type_id), do: Map.get(labels, type_id, type_id)

  defp rows(issue, examples, labels) do
    for example <- examples do
      m = example.metrics
      classes = known_classes(m["cache_classes"])

      %{
        id: example.id,
        issue_id: issue.id,
        type_id: issue.type_id,
        type_label: label(labels, issue.type_id),
        metrics: m,
        tool: nil,
        session_id: nil,
        result_bytes: m["result_bytes"],
        resent: m["later_requests_in_retained_window"],
        tokens: m["local_token_occurrences"],
        bytes: m["stored_byte_occurrences"],
        requests: m["distinct_requests"],
        cache_hits: Map.get(classes, "hit", 0),
        cache_total: classes |> Map.values() |> Enum.sum(),
        review_state: example.review_state,
        first_seen_at: example.first_seen_at,
        last_seen_at: example.last_seen_at,
        project_id: example.project_id,
        owner: Map.get(issue, :owner)
      }
    end
  end

  # Tool and latest session for each finding, and the requests carrying each
  # type per day, read through the authorized request base of its own project.
  defp locate(caller, examples, bounds) do
    examples
    |> Enum.group_by(& &1.project_id)
    |> Enum.reduce(%{by_finding: %{}, days: []}, fn {project_id, rows}, acc ->
      scope = Scope.for_caller(caller, project_id)

      base =
        Scope.requests(scope, project_id)
        |> IssueImpact.within(:requested_at, bounds)

      %{
        by_finding: Map.merge(acc.by_finding, latest(base, Enum.map(rows, & &1.id))),
        days: acc.days ++ type_days(base, rows)
      }
    end)
  end

  defp type_days(base, rows) do
    rows
    |> Enum.group_by(& &1.type_id, & &1.id)
    |> Enum.flat_map(fn {type_id, ids} ->
      for {day, requests} <- days(base, ids), do: {type_id, day, requests}
    end)
  end

  defp latest(base, ids) do
    # Pick the latest authorized occurrence before joining tool metadata. A
    # retained result can have thousands of occurrences and tool-call matches;
    # joining the full history first multiplies work that DISTINCT discards.
    latest =
      from(o in Occurrence,
        join: r in subquery(base),
        on: r.id == o.request_id,
        where: o.finding_id in ^ids,
        distinct: o.finding_id,
        order_by: [asc: o.finding_id, desc: o.requested_at, desc: o.id],
        select: %{
          finding_id: o.finding_id,
          block_hash: o.block_hash,
          session_id: r.derived_session_id,
          agent_id: r.derived_agent_id
        }
      )

    from(o in subquery(latest),
      left_join: t in "tool_calls",
      on:
        t.session_id == o.session_id and t.agent_id == o.agent_id and
          t.result_block_hash == o.block_hash,
      left_join: c in ContentBlock,
      on: c.hash == o.block_hash,
      distinct: o.finding_id,
      order_by: [asc: o.finding_id],
      select:
        {o.finding_id,
         %{
           tool: fragment("left(coalesce(?, ?), 256)", t.tool_name, c.tool_name),
           session_id: o.session_id
         }}
    )
    |> Repo.all(timeout: 5_000, prepare: :unnamed)
    |> Map.new()
  end

  # A request carrying several findings of one type counts once that day.
  defp days(base, ids) do
    from(o in Occurrence,
      join: r in subquery(base),
      on: r.id == o.request_id,
      where: o.finding_id in ^ids,
      group_by: fragment("(? AT TIME ZONE 'UTC')::date", o.requested_at),
      select: {
        fragment("(? AT TIME ZONE 'UTC')::date", o.requested_at),
        count(o.request_id, :distinct)
      }
    )
    |> Repo.all(timeout: 5_000, prepare: :unnamed)
  end

  # `findings` and `recommendations` are true counts (a count query over every
  # listable recommendation), not the capped examples; `requests` sums only
  # the listed examples, so it is a lower bound when `listed < findings`.
  defp by_type(examples, labels, counts) do
    listed = Enum.group_by(examples, & &1.type_id)

    (Map.keys(listed) ++ Map.keys(counts))
    |> Enum.uniq()
    |> Enum.map(fn type_id ->
      rows = Map.get(listed, type_id, [])
      count = Map.get(counts, type_id, %{})

      %{
        type_id: type_id,
        label: label(labels, type_id),
        findings: Map.get(count, :findings, length(rows)),
        recommendations: Map.get(count, :recommendations),
        listed: length(rows),
        requests: sum(rows, :requests)
      }
    end)
    |> Enum.sort_by(&{-&1.findings, &1.label})
  end

  # Projects are disjoint request sets, so their per-day counts add.
  defp by_day(days, labels) do
    days
    |> Enum.group_by(fn {type_id, day, _} -> {day, type_id} end, fn {_, _, n} -> n end)
    |> Enum.map(fn {{day, type_id}, counts} ->
      %{day: day, type_id: type_id, label: label(labels, type_id), requests: Enum.sum(counts)}
    end)
    |> Enum.sort_by(&{&1.day, &1.label}, fn {d1, l1}, {d2, l2} ->
      Date.compare(d1, d2) == :lt or (d1 == d2 and l1 <= l2)
    end)
  end

  # Findings and recommendations are the same true counts By type shows, so
  # the tiles and the chart agree; with no counts (none listable) they fall
  # back to the listed rows. Requests sum each listed recommendation's own
  # union, so a request carrying findings of two types counts once for each.
  defp totals(issues, examples, counts) do
    %{
      findings: count_total(counts, :findings, length(examples)),
      recommendations: count_total(counts, :recommendations, length(issues)),
      types: examples |> Enum.map(& &1.type_id) |> Enum.uniq() |> length(),
      requests: sum(issues, fn i -> i.metrics["distinct_requests"] end),
      sessions:
        examples |> Enum.map(& &1.session_id) |> Enum.reject(&is_nil/1) |> Enum.uniq() |> length()
    }
  end

  defp count_total(counts, _key, fallback) when map_size(counts) == 0, do: fallback

  defp count_total(counts, key, _fallback),
    do: counts |> Map.values() |> Enum.map(&Map.get(&1, key, 0)) |> Enum.sum()

  # Re-sent tool results only: token, byte and cache figures no other type has.
  defp replay([], []), do: nil

  defp replay(issues, examples) do
    classes = Enum.map(issues, &known_classes(&1.metrics["cache_classes"]))
    cache_total = classes |> Enum.flat_map(&Map.values/1) |> Enum.sum()
    hits = classes |> Enum.map(&Map.get(&1, "hit", 0)) |> Enum.sum()

    %{
      findings: length(examples),
      requests: sum(issues, fn i -> i.metrics["distinct_requests"] end),
      tokens: sum(issues, fn i -> i.metrics["local_token_occurrences"] end),
      bytes: sum(issues, fn i -> i.metrics["stored_byte_occurrences"] end),
      cache_hit_share: if(cache_total > 0, do: hits / cache_total)
    }
  end

  # A request whose cache outcome was never classified is neither a hit nor a
  # miss, so it stays out of the share rather than lowering it.
  defp known_classes(nil), do: %{}
  defp known_classes(classes), do: Map.delete(classes, "unknown")

  # nil when nothing contributed a figure, so unknown never reads as zero.
  defp sum(rows, key) do
    get = if is_function(key), do: key, else: &Map.get(&1, key)

    case rows |> Enum.map(get) |> Enum.reject(&is_nil/1) do
      [] -> nil
      values -> Enum.sum(values)
    end
  end
end
