defmodule Ixway.Observe.Extract.Insights.Tools do
  @moduledoc "Tool-call intents and their share of attributed tokens by activity."

  import Ecto.Query

  alias Ixway.Gateway.Key

  alias Ixway.Observe.{
    Composition,
    ContentBlock,
    Message,
    MessageBlock,
    RequestRecord,
    TokenAttribution,
    ToolCall
  }

  alias Ixway.Observe.Extract.{CallInsight, LabeledCall, LabeledTurn, TurnInsight}

  alias Ixway.Query.{Bindings, Filter}
  alias Ixway.Repo

  # -- the tool drill-down's intent rows -------------------------------------

  @intent_limit 15
  @unlabeled "unlabeled"

  @typedoc "One labeled call of a tool: its intent, its cost, where it ran."
  @type call_intent :: %{
          tool_call_id: Ecto.UUID.t(),
          session_id: Ecto.UUID.t() | nil,
          summary: String.t(),
          tokens: non_neg_integer()
        }

  @doc """
  The labeled calls of one tool, largest first — the sampled tier's rows
  surfaced where the composition drill-down reader is looking.
  Tokens are the call's live attribution rows on its use and result block
  hashes, scoped to the call's own agent — the same rows that ranked it into
  the tier (`CallSelection`). Driven from `labeled_calls`, so every call a
  label describes lists — not just one of them (ADR-0037) — and a call whose
  anchor reingest dropped stays out until the memo re-anchors it, the
  `facts/1` discipline applied to the call tier.
  """
  @spec tool_call_intents(tool_name :: String.t(), opts :: keyword()) :: [call_intent()]
  def tool_call_intents(tool_name, opts \\ []) do
    limit = Keyword.get(opts, :limit, @intent_limit)

    # Driven FROM the small side (anchors → their labels and tool_calls rows);
    # the attribution join carries both columns in its ON clause so the
    # composite partial index `token_attributions_live_pair_idx` serves it —
    # the hot-hash lesson, applied before it can recur.
    Repo.all(
      from(lc in LabeledCall,
        join: ci in CallInsight,
        on: ci.id == lc.call_insight_id,
        join: t in ToolCall,
        on: t.id == lc.tool_call_id,
        where: t.tool_name == ^tool_name,
        # The turn the call was issued in — the same placement
        # `calls_by_turn/1` uses — so the drill lands on the turn in the
        # session's timeline rather than on the session's front page.
        left_join: um in Message,
        on: um.id == t.use_message_id,
        left_join: a in TokenAttribution,
        as: :attribution,
        on:
          a.agent_id == t.agent_id and is_nil(a.superseded_by) and
            (a.block_hash == t.use_block_hash or a.block_hash == t.result_block_hash),
        group_by: [lc.tool_call_id, t.session_id, t.tool_use_id, um.turn_id, ci.summary],
        order_by: [desc: coalesce(sum(a.tokens), 0), asc: t.tool_use_id],
        limit: ^limit,
        select: %{
          tool_call_id: type(lc.tool_call_id, Ecto.UUID),
          session_id: type(t.session_id, Ecto.UUID),
          turn_id: type(um.turn_id, Ecto.UUID),
          summary: ci.summary,
          tokens: type(coalesce(sum(a.tokens), 0), :integer)
        }
      )
      |> scope_tool_intents(opts[:filter])
    )
  end

  defp scope_tool_intents(query, nil), do: query

  defp scope_tool_intents(query, %Filter{} = filter) do
    from([attribution: a] in query,
      join: r in RequestRecord,
      as: :request,
      on: r.id == a.gateway_request_id,
      left_join: k in Key,
      as: :key,
      on: k.id == r.virtual_key_id,
      join: c in ContentBlock,
      as: :block,
      on: c.hash == a.block_hash
    )
    |> split_filter(filter)
  end

  @typedoc "One activity's share of a focused tool's attributed tokens."
  @type activity_slice :: %{activity: String.t(), tokens: non_neg_integer()}

  @doc """
  A focused tool's attributed tokens split by the labeled *activity* of the
  turn each token sat in. Reads exactly the attribution rows the composition
  tool breakdown counts for this tool — the `coalesce(block name, paired
  result name)` rule, one definition via `Composition.result_names_query/0` —
  so the split conserves: Σ slices == `Composition.tool_detail/2`'s total
  under the same scope. That identity is a test, not a hope.

  Tokens whose turn carries no attached label — or that sit in no turn at
  all, like tool definitions shipped outside any message — land in the
  explicit `"#{@unlabeled}"` slice, never dropped. That slice is the
  label-coverage meter, not an error, and it is present even at zero.

  `scope` takes the composition page's scoping keys (`:from`, `:to`,
  `:model`, `:backend_id`). Two-step with a client-side join, the
  `turn_tokens/2` precedent — no planner gambles on the attribution table.
  """
  @spec tool_activity_split(tool_name :: String.t(), scope :: keyword()) :: [activity_slice()]
  def tool_activity_split(tool_name, scope \\ []) do
    rows = tool_attribution_rows(tool_name, scope)
    turns = turns_by_block(rows |> Enum.map(& &1.block_hash) |> Enum.uniq())

    activities =
      turns
      |> Map.values()
      |> Enum.uniq()
      |> activities_by_turn()

    rows
    |> Enum.group_by(
      fn row -> Map.get(activities, turns[{row.block_hash, row.agent_id}], @unlabeled) end,
      & &1.tokens
    )
    |> Map.put_new(@unlabeled, [])
    |> Enum.map(fn {activity, tokens} -> %{activity: activity, tokens: Enum.sum(tokens)} end)
    |> Enum.sort_by(&{-&1.tokens, &1.activity})
  end

  # The tool's live attribution rows under the given scope, folded to one row
  # per (block hash, agent) — the grain the turn lookup joins at. Same name
  # rule and same row set as `Composition.tool_detail/2`, which is what makes
  # the conservation identity above checkable.
  defp tool_attribution_rows(tool_name, scope) do
    Repo.all(
      from(a in TokenAttribution,
        as: :attribution,
        join: r in RequestRecord,
        as: :request,
        on: r.id == a.gateway_request_id,
        left_join: k in Key,
        as: :key,
        on: k.id == r.virtual_key_id,
        join: c in ContentBlock,
        as: :block,
        on: c.hash == a.block_hash,
        left_join: tc in subquery(Composition.result_names_query()),
        on: tc.result_block_hash == a.block_hash,
        where: is_nil(a.superseded_by),
        where: fragment("coalesce(?, ?)", c.tool_name, tc.tool_name) == ^tool_name,
        where: ^split_scope_filter(scope),
        group_by: [a.block_hash, a.agent_id],
        select: %{
          block_hash: a.block_hash,
          agent_id: a.agent_id,
          tokens: type(coalesce(sum(a.tokens), 0), :integer)
        }
      )
      |> split_filter(scope[:filter])
    )
  end

  # The composition page's own filter, over the same bindings
  # `Composition` declares, so the split answers over the same slice.
  defp split_filter(query, nil), do: query

  defp split_filter(query, %Filter{} = filter),
    do: Filter.Ecto.apply(query, filter, Bindings.get(:composition))

  # The turn containing each (block hash, agent) pair: block → message_blocks
  # → the owning message's turn, scoped to the agent because the same
  # content-addressed hash can recur in another thread. A hash an agent
  # absorbed more than once resolves to its earliest message — deterministic,
  # and the message that introduced the content. Blocks in no message (tool
  # definitions, unaccreted traffic) simply miss the map: unlabeled.
  defp turns_by_block([]), do: %{}

  defp turns_by_block(hashes) do
    Repo.all(
      from mb in MessageBlock,
        join: m in Message,
        on: m.id == mb.message_id,
        where: mb.block_hash in ^hashes and not is_nil(m.turn_id),
        select: {mb.block_hash, m.agent_id, type(m.turn_id, Ecto.UUID), m.seq}
    )
    |> Enum.group_by(fn {hash, agent_id, _turn_id, _seq} -> {hash, agent_id} end)
    |> Map.new(fn {pair, pair_rows} ->
      {_hash, _agent, turn_id, _seq} = Enum.min_by(pair_rows, fn {_h, _a, _t, seq} -> seq end)
      {pair, turn_id}
    end)
  end

  # Attached labels only, as everywhere: the anchor row is what says a turn
  # is labeled, so a turn reingest un-anchored cannot answer here (ADR-0033).
  defp activities_by_turn([]), do: %{}

  defp activities_by_turn(turn_ids) do
    Repo.all(
      from lt in LabeledTurn,
        join: ti in TurnInsight,
        on: ti.id == lt.turn_insight_id,
        where: lt.turn_id in ^turn_ids,
        select: {type(lt.turn_id, Ecto.UUID), ti.activity}
    )
    |> Map.new()
  end

  # The subset of `Composition`'s scope keys the composition page passes to
  # its tool drill-down — the split must answer over the same slice or the
  # conservation identity is against the wrong number.
  defp split_scope_filter(scope) do
    [
      scope[:from] && dynamic([_a, r], r.requested_at >= ^scope[:from]),
      scope[:to] && dynamic([_a, r], r.requested_at < ^scope[:to]),
      scope[:model] && dynamic([_a, r], r.resolved_model == ^scope[:model]),
      scope[:backend_id] && dynamic([_a, r], r.backend_id == ^scope[:backend_id])
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce(true, fn clause, acc -> dynamic(^acc and ^clause) end)
  end
end
