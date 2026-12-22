defmodule Ixway.Observe.Composition do
  @moduledoc """
  What all attributed tokens *were*, across every session at once.

  The session tree answers "where did this conversation's tokens go"; this
  answers the aggregate question an operator actually budgets against — how
  much of everything is tool definitions, how much is tool results, how much
  is thinking — merged over whatever window of traffic the reader asks about.
  The design is a set of composition buckets:
  every live attribution row lands in **exactly one** bucket, with a trailing
  `other` guaranteeing no tokens are dropped, so the breakdown conserves by
  construction:

      Σ buckets == Σ live attributions in the window

  ## Precedence is load-bearing

  `utility` is checked first, before anything content-shaped: the per-Bash
  security monitor re-sends a ~36k-token persona on every call, and bucketed by
  content it masquerades as "system prompt". A reference implementation hit
  exactly this. Everything after that is content: the tools section, the tool
  block types, thinking, the system section (and in-messages `role: "system"`
  reminders), then role.

  ## One shape feeds every rendering

  `breakdown/1` is the single source; `flame/1` reshapes it into synthetic
  `FlameNode`s for the existing flame-graph component. The pie-vs-flame
  disagreement other tools show cannot happen here because there is
  nothing to disagree — both are projections of one row set.

  Children exist where blocks carry a name: tool definitions and calls name
  themselves, and results are named through the `tool_calls` pairing
  (ADR-0026) — the result block's hash embeds the wire's `tool_use_id`, so
  the join is exact, not heuristic.
  """

  import Ecto.Query

  import Ixway.Observe.UsageSQL,
    only: [total_input: 1, uncached_input: 1, cache_read: 1, cache_write: 1]

  alias Ixway.Gateway.Key
  alias Ixway.Observe.Composition.Spend

  alias Ixway.Observe.{
    Agent,
    ContentBlock,
    FlameNode,
    Message,
    RequestRecord,
    Session,
    SkillText,
    TokenAttribution,
    ToolCall
  }

  alias Ixway.Query.{Bindings, Filter}
  alias Ixway.Repo

  # Fixed order, so the page reads stably as traffic shifts. Labels are the
  # rendered names; keys are the CASE's outputs.
  @buckets [
    {"system_prompt", "system prompt"},
    {"tool_defs", "tool definitions"},
    {"tool_results", "tool results"},
    {"user", "user"},
    {"assistant", "assistant text"},
    {"thinking", "thinking"},
    {"tool_use", "tool calls"},
    {"utility", "utility"},
    {"other", "other"}
  ]

  # Every method that names a *measured* count rather than a share of one.
  # `usage_exact` and `delta_exact` read a number the provider billed;
  # `repeat` is exact at zero by the replay rule; `cache_zone_exact` reads a
  # cache breakpoint's own count; `image_formula` is closed-form from the
  # image's dimensions; `count_tokens` is an L2 pin (ADR-0028). Anything not
  # listed here apportions a span by character length, which is an estimate.
  # Omitting a method here does not lose tokens — it understates how much of
  # the breakdown was actually measured, which is the one number a reader
  # uses to decide whether to trust the rest.
  @exact_methods ~w(usage_exact delta_exact repeat cache_zone_exact image_formula count_tokens)

  @bucket_case """
  CASE
    WHEN ? = 'utility' THEN 'utility'
    WHEN ? = 'tools' THEN 'tool_defs'
    WHEN ? IN ('tool_result','server_tool_result','mcp_tool_result') THEN 'tool_results'
    WHEN ? IN ('thinking','redacted_thinking') THEN 'thinking'
    WHEN ? IN ('tool_use','server_tool_use','mcp_tool_use') THEN 'tool_use'
    WHEN ? = 'system' OR ? = 'system' THEN 'system_prompt'
    WHEN ? = 'assistant' THEN 'assistant'
    WHEN ? IN ('text','image','document') THEN 'user'
    ELSE 'other'
  END
  """

  @doc """
  Every attribution method that names a measured count.

  Public because it is a contract, not an implementation detail: a method
  added to the system has to decide whether it belongs here, and the day
  something locally-counted quietly joined this list is the day the "measured
  exactly" column started lying.
  """
  @spec exact_methods() :: [String.t()]
  def exact_methods, do: @exact_methods

  @doc "The bucket keys in display order — the `bucket` dimension's vocabulary."
  @spec bucket_keys() :: [String.t()]
  def bucket_keys, do: Enum.map(@buckets, &elem(&1, 0))

  @doc """
  Each bucket key with the name the breakdown prints for it. The stored key
  is `tool_defs`; a reader has always seen "tool definitions" in the table,
  and a filter chip naming the same bucket has to say the same words.
  """
  @spec bucket_labels() :: %{String.t() => String.t()}
  def bucket_labels, do: Map.new(@buckets)

  @doc """
  The `bucket` dimension as a clause over the `:request` and `:block`
  bindings — the same CASE the breakdown groups by, so filtering by a bucket
  selects exactly the attributions that bucket counts. Named by
  `Ixway.Query.Bindings` for the composition dashboard; the binding argument
  is the bindings' `:block`, and the request row rides along by name.
  """
  @spec bucket_clause(binding :: atom(), field :: :bucket, op :: atom(), value :: term()) ::
          Ecto.Query.dynamic_expr()
  def bucket_clause(_binding, :bucket, :eq, value), do: bucket_in([value])
  def bucket_clause(_binding, :bucket, :in, values), do: bucket_in(values)
  def bucket_clause(_binding, :bucket, :neq, value), do: dynamic(not (^bucket_in([value])))
  def bucket_clause(_binding, :bucket, :nin, values), do: dynamic(not (^bucket_in(values)))
  # Every live attribution lands in a bucket, `other` included.
  def bucket_clause(_binding, :bucket, :exists, true), do: dynamic(fragment("true"))
  def bucket_clause(_binding, :bucket, :exists, false), do: dynamic(fragment("false"))

  defp bucket_in(values) do
    dynamic(
      [request: r, block: c],
      fragment(
        @bucket_case,
        r.request_class,
        c.section,
        c.block_type,
        c.block_type,
        c.block_type,
        c.section,
        c.role,
        c.role,
        c.block_type
      ) in ^values
    )
  end

  @doc "The calls behind an attribution that ran under the selected skill."
  @spec skill_scope(op :: Filter.op(), value :: term()) :: Ecto.Query.t()
  def skill_scope(op, value) do
    from(t in ToolCall,
      as: :call,
      where: t.agent_id == parent_as(:attribution).agent_id,
      where:
        t.use_block_hash == parent_as(:attribution).block_hash or
          t.result_block_hash == parent_as(:attribution).block_hash,
      where: ^skill_call_clause(op, value),
      select: 1
    )
  end

  defp skill_call_clause(op, value) do
    name = Filter.Ecto.clause(op, :call, :attributed_name, value)

    dynamic(
      [call: t],
      t.attributed_kind == "skill" and
        (is_nil(t.attributed_source) or t.attributed_source != "self") and
        ^name
    )
  end

  @typedoc "One bucket of the breakdown, children largest-first."
  @type bucket :: %{
          key: String.t(),
          label: String.t(),
          tokens: non_neg_integer(),
          exact_tokens: non_neg_integer(),
          children: [
            %{name: String.t(), tokens: non_neg_integer(), exact_tokens: non_neg_integer()}
          ]
        }

  @typedoc """
  Scoping for a breakdown: a time window (`:from`/`:to`, either side open),
  one session (`:session_id`), exact requests (`:request_ids` — the session
  page's filter, same contract as `Tree.compute/2`), or the routing
  dimensions (`:model` on the resolved model, `:backend_id`) — which is what
  lets the spend page's by-model table drill into a composition. `:filter`
  is the composition page's own `Ixway.Query.Filter`, composed over the
  `:request`, `:key` and `:block` bindings (`Ixway.Query.Bindings`
  `:composition`); its window, key, class, person and bucket clauses narrow
  the same attribution rows the keyword scopes do.
  """
  @type scope :: [
          from: DateTime.t() | nil,
          to: DateTime.t() | nil,
          session_id: Ecto.UUID.t() | nil,
          request_ids: [Ecto.UUID.t()] | nil,
          model: String.t() | nil,
          backend_id: String.t() | nil,
          filter: Filter.t() | nil
        ]

  @doc """
  The composition of every live attribution in scope, in fixed bucket order.
  """
  @spec breakdown(scope()) :: %{total: non_neg_integer(), buckets: [bucket()]}
  def breakdown(opts \\ []) do
    rows = rows(opts)
    by_bucket = Enum.group_by(rows, & &1.bucket)

    buckets =
      for {key, label} <- @buckets,
          bucket_rows = Map.get(by_bucket, key, []),
          bucket_rows != [] do
        children =
          for row <- bucket_rows, row.child != nil do
            %{name: row.child, tokens: row.tokens, exact_tokens: row.exact_tokens}
          end
          # Ties break on identity, never on row order: the same list narrowed by
          # a session must sort identically to the whole, and two tools at the
          # same token count arrive from the database in whichever order the
          # plan produced them.
          |> Enum.sort_by(&{-&1.tokens, &1.name})

        %{
          key: key,
          label: label,
          tokens: bucket_rows |> Enum.map(& &1.tokens) |> Enum.sum(),
          exact_tokens: bucket_rows |> Enum.map(& &1.exact_tokens) |> Enum.sum(),
          children: children
        }
      end

    %{total: buckets |> Enum.map(& &1.tokens) |> Enum.sum(), buckets: buckets}
  end

  @typedoc "A bucket's children, one level of grouping deeper."
  @type child_group :: %{
          key: String.t(),
          label: String.t(),
          server: String.t() | nil,
          tokens: non_neg_integer(),
          exact_tokens: non_neg_integer(),
          children: [
            %{
              name: String.t(),
              label: String.t(),
              tokens: non_neg_integer(),
              exact_tokens: non_neg_integer()
            }
          ]
        }

  @doc """
  A bucket's flat children regrouped under the MCP server that defines them.

  A tool definition is named on the wire as `mcp__<server>__<tool>`, so a
  reader with twenty servers connected sees two hundred rows where they
  budget against twenty. Grouping is by that prefix and nothing else: a name
  without it is its own group with no children, so every name still appears
  and the grouped tokens sum to the flat ones. Builtin tools (`Bash`, `Read`)
  carry no server and stay individual rows — deliberately, because they are
  the ones that dominate.

  Purely a projection of `breakdown/1`'s children; the flat list stays the
  shape `flame/1` draws, so the two renderings cannot disagree.
  """
  @spec group_children([
          %{name: String.t(), tokens: non_neg_integer(), exact_tokens: non_neg_integer()}
        ]) ::
          [child_group()]
  def group_children(children) do
    children
    |> Enum.group_by(&mcp_server(&1.name))
    |> Enum.flat_map(fn
      {nil, loose} ->
        Enum.map(loose, fn child ->
          %{
            key: "tool:" <> child.name,
            label: child.name,
            server: nil,
            tokens: child.tokens,
            exact_tokens: child.exact_tokens,
            children: []
          }
        end)

      {server, tools} ->
        [
          %{
            key: "mcp:" <> server,
            label: server,
            server: server,
            tokens: tools |> Enum.map(& &1.tokens) |> Enum.sum(),
            exact_tokens: tools |> Enum.map(& &1.exact_tokens) |> Enum.sum(),
            children:
              tools
              |> Enum.map(&Map.put(&1, :label, mcp_tool(&1.name)))
              |> Enum.sort_by(&{-&1.tokens, &1.name})
          }
        ]
    end)
    |> Enum.sort_by(&{-&1.tokens, &1.server})
  end

  @doc """
  The MCP server a tool definition belongs to, or `nil` for a builtin.

  The wire name is `mcp__<server>__<tool>`; the tool half may itself contain
  `__`, so only the first two separators are structural.
  """
  @spec mcp_server(name :: String.t()) :: String.t() | nil
  def mcp_server("mcp__" <> rest) do
    case String.split(rest, "__", parts: 2) do
      [server, tool] when server != "" and tool != "" -> server
      _not_a_server_qualified_name -> nil
    end
  end

  def mcp_server(_builtin), do: nil

  # The tool half of a server-qualified name, for a row already nested under
  # its server. Falls back to the whole name so a row is never blank.
  defp mcp_tool("mcp__" <> rest = name) do
    case String.split(rest, "__", parts: 2) do
      [_server, tool] when tool != "" -> tool
      _unqualified -> name
    end
  end

  defp mcp_tool(name), do: name

  @doc """
  The breakdown as synthetic `FlameNode`s for `IxwayWeb.FlameGraph.layout/1`.

  Kinds encode level, exactly as they do in a session's tree (root, then one
  ring of containers, then leaves): `session` → `agent` → `block`. A node's
  `method` carries only the channel the graph actually renders — the dashed
  "mostly estimated" border — set from whether most of its tokens were
  attributed exactly.
  """
  @spec flame(breakdown :: %{total: non_neg_integer(), buckets: [bucket()]}) :: [FlameNode.t()]
  def flame(%{total: total, buckets: buckets}) do
    root = node("0000", nil, 0, "session", "all attributed tokens", 0, total, nil)

    nodes =
      buckets
      |> Enum.with_index(1)
      |> Enum.flat_map(fn {bucket, index} ->
        key = "0000." <> pad(index)
        named = bucket.children |> Enum.map(& &1.tokens) |> Enum.sum()

        children =
          bucket.children
          |> Enum.with_index(1)
          |> Enum.map(fn {child, child_index} ->
            node(
              key <> "." <> pad(child_index),
              key,
              2,
              "block",
              child.name,
              child.tokens,
              child.tokens,
              method(child)
            )
          end)

        [
          node(
            key,
            "0000",
            1,
            "agent",
            bucket.label,
            bucket.tokens - named,
            bucket.tokens,
            method(bucket)
          )
          | children
        ]
      end)

    [root | nodes]
  end

  defp node(sort_key, parent_key, depth, kind, name, self, total, method) do
    %FlameNode{
      id: sort_key,
      parent_id: parent_key,
      sort_key: sort_key,
      depth: depth,
      kind: kind,
      name: name,
      self_tokens: self,
      total_tokens: total,
      method: method
    }
  end

  # Only the channel the graph draws: a frame is dashed when most of what it
  # holds was not attributed exactly. Any exact method name serves; the label
  # is not shown as provenance here.
  defp method(%{tokens: 0}), do: nil
  defp method(%{tokens: tokens, exact_tokens: exact}) when exact * 2 >= tokens, do: "usage_exact"
  defp method(_mostly_estimated), do: "estimate"

  defp rows(opts) do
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
        left_join: tc in subquery(result_names_query()),
        on: tc.result_block_hash == a.block_hash,
        where: is_nil(a.superseded_by),
        where: ^scope_filter(opts),
        group_by: [
          fragment(
            @bucket_case,
            r.request_class,
            c.section,
            c.block_type,
            c.block_type,
            c.block_type,
            c.section,
            c.role,
            c.role,
            c.block_type
          ),
          fragment("coalesce(?, ?)", c.tool_name, tc.tool_name)
        ],
        select: %{
          bucket:
            fragment(
              @bucket_case,
              r.request_class,
              c.section,
              c.block_type,
              c.block_type,
              c.block_type,
              c.section,
              c.role,
              c.role,
              c.block_type
            ),
          child: fragment("coalesce(?, ?)", c.tool_name, tc.tool_name),
          tokens: type(coalesce(sum(a.tokens), 0), :integer),
          exact_tokens:
            type(
              fragment(
                "coalesce(sum(?) FILTER (WHERE ? = ANY(?)), 0)",
                a.tokens,
                a.method,
                ^@exact_methods
              ),
              :integer
            )
        }
      )
      |> filter_spec(opts[:filter])
    )
  end

  @typedoc "One row of the agent split."
  @type agent_slice :: %{
          kind: String.t(),
          agents: non_neg_integer(),
          tokens: non_neg_integer()
        }

  @doc """
  The same attributions split by *who* consumed them: the main loops, the
  subagents they spawned, and rows belonging to no agent at all (utility
  one-shots and probes, billed but never accreted into a thread). The bucket
  map cannot show this — a subagent's system prompt and a main loop's land
  in the same bucket — and it is the number "how much of this is subagent
  work" reads off. Conserves: Σ slices == the breakdown's total under the
  same scope.
  """
  @spec by_agent(scope()) :: [agent_slice()]
  def by_agent(opts \\ []) do
    # The block join is for the `bucket` clause only — every live attribution
    # has its block, so the join changes no total, and the split conserves
    # against the breakdown under the same filter.
    rows =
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
          left_join: ag in Agent,
          on: ag.id == a.agent_id,
          where: is_nil(a.superseded_by),
          where: ^scope_filter(opts),
          group_by: ag.kind,
          select: %{
            kind: ag.kind,
            agents: count(ag.id, :distinct),
            tokens: type(coalesce(sum(a.tokens), 0), :integer)
          }
        )
        |> filter_spec(opts[:filter])
      )

    order = %{"main" => 0, "subagent" => 1}

    rows
    |> Enum.map(fn row -> %{row | kind: row.kind || "outside any thread"} end)
    |> Enum.sort_by(fn row -> {Map.get(order, row.kind, 2), row.kind} end)
  end

  @typedoc """
  One row of the invocation split. `kind` and `name` are nil on the remainder
  row. `skill_text_tokens` is the part of `tokens` that was the skill's own
  injected instructions; the rest is the results and uses of calls that ran
  under it.
  """
  @type invocation_slice :: %{
          kind: String.t() | nil,
          name: String.t() | nil,
          tokens: non_neg_integer(),
          skill_text_tokens: non_neg_integer()
        }

  @doc """
  The same attributions split by what they ran *under* (ADR-0289): the skill,
  workflow or agent type of the tool call whose use or result block they are,
  or the skill whose injected text they are. Everything else lands in one
  remainder row (`kind` and `name` nil), so the split conserves: Σ slices ==
  the breakdown's total under the same scope.

  Only tool-call blocks and skill text can be attributed. A skill's effect on
  the assistant's own output, thinking or the conversation around it cannot be
  separated from the rest, so those tokens stay in the remainder and the
  split understates what a skill cost. The call-naming joins return one row
  per block hash and agent, so shared blocks keep their own agent's attribution.
  """
  @spec by_invocation(scope()) :: [invocation_slice()]
  def by_invocation(opts \\ []) do
    kind = invocation_kind()
    name = invocation_name()

    rows =
      opts
      |> invocation_query()
      |> group_by(^[kind, name])
      |> select(
        ^%{
          kind: kind,
          name: name,
          tokens: dynamic([a], type(coalesce(sum(a.tokens), 0), :integer)),
          skill_text_tokens:
            dynamic(
              [a, block: c],
              type(
                fragment(
                  "coalesce(sum(?) FILTER (WHERE ? = 'skill_body' AND ? IS NOT NULL), 0)",
                  a.tokens,
                  c.invoked_kind,
                  c.invoked_name
                ),
                :integer
              )
            )
        }
      )
      |> Repo.all()

    {remainder, named} = Enum.split_with(rows, &(is_nil(&1.name) or is_nil(&1.kind)))
    kind_order = %{"skill" => 0, "workflow" => 1, "agent_type" => 2}
    named = Enum.sort_by(named, &{-&1.tokens, Map.get(kind_order, &1.kind, 9), &1.name})

    case remainder do
      [] ->
        named

      parts ->
        named ++
          [
            %{
              kind: nil,
              name: nil,
              tokens: parts |> Enum.map(& &1.tokens) |> Enum.sum(),
              skill_text_tokens: parts |> Enum.map(& &1.skill_text_tokens) |> Enum.sum()
            }
          ]
    end
  end

  @typedoc """
  One request's share of what ran under one invocation, priced. `usd` is nil
  when the request recorded no price for that direction, never zero.
  """
  @type invocation_charge :: %{
          request_id: Ecto.UUID.t(),
          direction: String.t(),
          name: String.t(),
          tokens: non_neg_integer(),
          usd: Decimal.t() | nil
        }

  @doc """
  `by_invocation/1`'s tokens for one `kind`, one row per request and name,
  priced exactly as `spend/1` prices attributions: input at the request's
  blended fresh rate, output at its output rate, from its own recorded
  `cost_line_items`. The same estimate, never an invoice, and with the same
  understatement: only tool-call blocks and skill text are attributed.

  Rows keep their request so a caller can fold them by who sent it.
  """
  @spec invocation_charges(scope(), kind :: String.t()) :: [invocation_charge()]
  def invocation_charges(opts, kind) when is_binary(kind) do
    kind_expr = invocation_kind()
    name_expr = invocation_name()

    rows =
      opts
      |> invocation_query()
      |> where([a], a.tokens > 0)
      |> where(^dynamic(^kind_expr == ^kind))
      |> where(^dynamic(not is_nil(^name_expr)))
      |> group_by(^[dynamic([a], a.gateway_request_id), dynamic([a], a.direction), name_expr])
      |> select(
        ^%{
          request_id: dynamic([a], type(a.gateway_request_id, Ecto.UUID)),
          direction: dynamic([a], a.direction),
          name: name_expr,
          tokens: dynamic([a], type(sum(a.tokens), :integer))
        }
      )
      |> Repo.all()

    rates = rates(rows |> Enum.map(& &1.request_id) |> Enum.uniq())

    Enum.map(rows, fn row ->
      rate = Spend.rate_for(rates, row)

      %{
        request_id: row.request_id,
        direction: row.direction,
        name: row.name,
        tokens: row.tokens,
        usd: rate && Decimal.mult(rate, row.tokens)
      }
    end)
  end

  # Live attributions in scope, joined to their own agent's call. A block
  # can be shared across agents whose calls ran under different skills.
  # Each join returns at most one row for an agent and block hash.
  defp invocation_query(opts) do
    uses =
      from t in ToolCall,
        where: not is_nil(t.use_block_hash),
        distinct: [t.use_block_hash, t.agent_id],
        order_by: [asc: t.attributed_kind, asc: t.attributed_name],
        select: %{
          hash: t.use_block_hash,
          agent_id: t.agent_id,
          kind: t.attributed_kind,
          name: t.attributed_name
        }

    results =
      from t in ToolCall,
        where: not is_nil(t.result_block_hash),
        distinct: [t.result_block_hash, t.agent_id],
        order_by: [asc: t.attributed_kind, asc: t.attributed_name],
        select: %{
          hash: t.result_block_hash,
          agent_id: t.agent_id,
          kind: t.attributed_kind,
          name: t.attributed_name
        }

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
      left_join: u in subquery(uses),
      as: :use,
      on: u.hash == a.block_hash and u.agent_id == a.agent_id,
      left_join: rs in subquery(results),
      as: :result,
      on: rs.hash == a.block_hash and rs.agent_id == a.agent_id,
      where: is_nil(a.superseded_by),
      where: ^scope_filter(opts)
    )
    |> filter_spec(opts[:filter])
  end

  # What an attribution ran under: the skill whose injected text it is, else
  # the attribution of the call whose result or use block it is.
  defp invocation_kind do
    dynamic(
      [block: c, use: u, result: rs],
      fragment(
        "CASE WHEN ? = 'skill_body' AND ? IS NOT NULL THEN 'skill' ELSE coalesce(?, ?) END",
        c.invoked_kind,
        c.invoked_name,
        rs.kind,
        u.kind
      )
    )
  end

  # Skill text is named as `SkillText.block_name/0` names it, so a plugin
  # skill's text joins the `plugin:skill` name its calls carry.
  defp invocation_name do
    dynamic(
      [block: c, use: u, result: rs],
      fragment(
        "CASE WHEN ? = 'skill_body' AND ? IS NOT NULL THEN ? ELSE coalesce(?, ?) END",
        c.invoked_kind,
        c.invoked_name,
        ^SkillText.block_name(),
        rs.name,
        u.name
      )
    )
  end

  @typedoc "Where one named tool's tokens sat, session by session."
  @type tool_detail :: %{
          total_tokens: non_neg_integer(),
          total_sessions: non_neg_integer(),
          sessions: [
            %{
              session_id: Ecto.UUID.t() | nil,
              asserted_key: String.t() | nil,
              started_at: DateTime.t() | nil,
              tokens: non_neg_integer(),
              calls: non_neg_integer(),
              errors: non_neg_integer(),
              unknown: non_neg_integer()
            }
          ],
          elided: %{count: non_neg_integer(), tokens: non_neg_integer()} | nil
        }

  # Sessions shown per expanded tool before eliding — said out loud, as ever.
  @tool_sessions_shown 10

  @doc """
  The drill-down behind one name in the tool breakdown: which sessions this
  tool's tokens sat in, largest first, with how often it was called there
  and how often it failed. Tokens come from the same attribution rows as
  the breakdown under the same scope, so a tool's sessions sum to its
  components; calls and errors come from the `tool_calls` pairing
  (ADR-0026). A `nil` session is real — attributions on requests that never
  derived a session — and is listed rather than dropped.
  """
  @spec tool_detail(name :: String.t(), scope()) :: tool_detail()
  def tool_detail(name, opts \\ []) do
    opts = with_bounds(opts)
    rows = tool_session_rows(name, opts)

    session_ids = for %{session_id: id} <- rows, not is_nil(id), do: id
    calls = calls_by_session(name, session_ids, opts)

    ranked =
      rows
      |> Enum.map(fn row ->
        call = Map.get(calls, row.session_id, %{calls: 0, errors: 0, unknown: 0})
        Map.merge(row, call)
      end)
      |> Enum.sort_by(&{-&1.tokens, &1.session_id})

    {shown, rest} = Enum.split(ranked, @tool_sessions_shown)

    %{
      total_tokens: ranked |> Enum.map(& &1.tokens) |> Enum.sum(),
      total_sessions: length(ranked),
      sessions: shown,
      elided:
        case rest do
          [] -> nil
          _some -> %{count: length(rest), tokens: rest |> Enum.map(& &1.tokens) |> Enum.sum()}
        end
    }
  end

  defp tool_session_rows(name, opts) do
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
        left_join: tc in subquery(result_names_query()),
        on: tc.result_block_hash == a.block_hash,
        left_join: s in Session,
        on: s.id == r.derived_session_id,
        where: is_nil(a.superseded_by) and a.tokens > 0,
        where: fragment("coalesce(?, ?)", c.tool_name, tc.tool_name) == ^name,
        where: ^scope_filter(opts),
        group_by: [type(r.derived_session_id, Ecto.UUID), s.asserted_key, s.started_at],
        select: %{
          session_id: type(r.derived_session_id, Ecto.UUID),
          asserted_key: s.asserted_key,
          started_at: type(s.started_at, :utc_datetime_usec),
          tokens: type(coalesce(sum(a.tokens), 0), :integer)
        }
      )
      |> filter_spec(opts[:filter])
    )
  end

  # Apply the filter's window to the request that placed the call.
  defp with_bounds(opts) do
    case opts[:filter] do
      %Filter{} = filter ->
        {from, to} = Filter.time_bounds(filter)
        opts |> Keyword.put_new(:from, from) |> Keyword.put_new(:to, to)

      nil ->
        opts
    end
  end

  defp calls_by_session(_name, [], _opts), do: %{}

  # Calls and errors answer over the same window the tokens do. A tool call
  # carries no timestamp of its own — `inserted_at` is when derivation ran —
  # so it is placed by the request that carried a half of it, preferring the
  # use. Unplaceable calls fall outside a bounded window and are counted in
  # an open one, which is the honest reading either way; counting them all
  # regardless put an all-time call count beside a 24-hour token count in the
  # same row.
  defp calls_by_session(name, session_ids, opts) do
    Repo.all(
      from(t in ToolCall,
        as: :call,
        left_join: m in Message,
        on: m.id == coalesce(t.use_message_id, t.result_message_id),
        left_join: r in RequestRecord,
        as: :request,
        on: r.id == type(m.first_request_id, :binary_id),
        left_join: k in Key,
        as: :key,
        on: k.id == r.virtual_key_id,
        where: t.tool_name == ^name and type(t.session_id, Ecto.UUID) in ^session_ids,
        where: ^call_window(opts),
        group_by: t.session_id,
        select: {
          type(t.session_id, Ecto.UUID),
          %{
            calls: count(t.id),
            errors: fragment("count(*) FILTER (WHERE ? = true)", t.is_error),
            # Answered, but in no convention that says how (ADR-0285).
            unknown:
              fragment(
                "count(*) FILTER (WHERE ? IS NOT NULL AND ? IS NULL)",
                t.result_block_hash,
                t.is_error
              )
          }
        }
      )
      |> filter_calls(opts[:filter])
    )
    |> Map.new()
  end

  defp filter_calls(query, nil), do: query

  defp filter_calls(query, %Filter{} = filter) do
    bindings = Bindings.get(:insights)

    bindings = %{
      bindings
      | fields:
          Map.put(bindings.fields, :skill, %{clause: {__MODULE__, :call_clause}, binding: :call})
    }

    Filter.Ecto.apply_clauses(query, Filter.drop(filter, :bucket), bindings)
  end

  @doc false
  @spec call_clause(atom(), :skill, Filter.op(), term()) :: Ecto.Query.dynamic_expr()
  def call_clause(:call, :skill, :neq, value), do: call_clause(:call, :skill, :nin, [value])

  def call_clause(:call, :skill, :nin, values),
    do: dynamic(not coalesce(^skill_call_clause(:in, values), false))

  def call_clause(:call, :skill, :exists, false),
    do: dynamic(not coalesce(^skill_call_clause(:exists, true), false))

  def call_clause(:call, :skill, op, value), do: skill_call_clause(op, value)

  defp call_window(opts) do
    [
      opts[:from] && dynamic([_t, _m, r], r.requested_at >= ^opts[:from]),
      opts[:to] && dynamic([_t, _m, r], r.requested_at < ^opts[:to])
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce(true, fn clause, acc -> dynamic(^acc and ^clause) end)
  end

  @fresh_tiers ~w(input cache_write cache_write_5m cache_write_1h)
  @write_tiers ~w(cache_write cache_write_5m cache_write_1h)

  # The provider usage parts, in the order every token view draws them: one
  # Input total, then the four additive tiers — Uncached input, Cache read
  # and Cache write make up Input, and Output sits beside it. Each names the
  # recorded price tiers it covers and its columns in the one-pass breakdown.
  @usage_parts [
    {"input", "Input", :total, ["input", "cache_read" | @write_tiers],
     %{tokens: :input_tokens, usd: :input_usd, priced: :input_priced}},
    {"uncached_input", "Uncached input", :part, ["input"],
     %{tokens: :uncached_tokens, usd: :uncached_usd, priced: :uncached_priced}},
    {"cache_read", "Cache read", :part, ["cache_read"],
     %{tokens: :read_tokens, usd: :read_usd, priced: :read_priced}},
    {"cache_write", "Cache write", :part, @write_tiers,
     %{tokens: :write_tokens, usd: :write_usd, priced: :write_priced}},
    {"output", "Output", :part, ["output"],
     %{tokens: :output_tokens, usd: :output_usd, priced: :output_priced}}
  ]

  @usage_keys for {key, _label, _role, _tiers, _columns} <- @usage_parts, do: key

  @doc "The usage part keys `usage_breakdown/1` returns and `usage_detail/3` accepts."
  @spec usage_keys() :: [String.t()]
  def usage_keys, do: @usage_keys

  @doc """
  Provider token and recorded price-tier totals for requests with live
  attributions in scope, as one Input total and four additive parts.

  `"input"` (role `:total`) is **Input**: uncached input plus cache reads
  plus cache writes (`Ixway.Pricing.total_input/1`). The parts (role
  `:part`) do not overlap: `"uncached_input"` is the input neither read from
  nor written to the cache (`Ixway.Pricing.uncached_input/1`),
  `"cache_read"` and `"cache_write"` are those meters (every write tier
  summed), and `"output"` is generated tokens. A bucket filter selects whole
  requests containing that bucket, rather than inventing provider usage for
  a fraction of a request. Missing meters and tier prices remain unknown and
  are counted beside each part: a request that did not report a meter
  contributes nothing to it.
  """
  @spec usage_breakdown(opts :: scope()) :: [map()]
  def usage_breakdown(opts \\ []) do
    # One pass over the attributed requests computes every part, and one walk
    # of each request's line items prices every tier. Per-part subqueries were
    # re-evaluated for every reference: a scan and a walk per part per row.
    values =
      Enum.reduce(@usage_parts, %{}, fn {key, _label, _role, _tiers, columns}, acc ->
        Map.merge(acc, %{
          columns.tokens => usage_tokens(key),
          columns.usd => dynamic([items: i], field(i, ^columns.usd)),
          columns.priced => dynamic([items: i], field(i, ^columns.priced))
        })
      end)

    requests =
      from([request: r] in attributed_requests(opts),
        left_lateral_join:
          i in fragment(
            """
            SELECT
              sum((item->>'usd')::numeric) FILTER (WHERE item->>'usage_type' = ANY(?)) AS input_usd,
              sum((item->>'tokens')::bigint) FILTER (WHERE item->>'usage_type' = ANY(?)) AS input_priced,
              sum((item->>'usd')::numeric) FILTER (WHERE item->>'usage_type' = ANY(?)) AS uncached_usd,
              sum((item->>'tokens')::bigint) FILTER (WHERE item->>'usage_type' = ANY(?)) AS uncached_priced,
              sum((item->>'usd')::numeric) FILTER (WHERE item->>'usage_type' = ANY(?)) AS read_usd,
              sum((item->>'tokens')::bigint) FILTER (WHERE item->>'usage_type' = ANY(?)) AS read_priced,
              sum((item->>'usd')::numeric) FILTER (WHERE item->>'usage_type' = ANY(?)) AS write_usd,
              sum((item->>'tokens')::bigint) FILTER (WHERE item->>'usage_type' = ANY(?)) AS write_priced,
              sum((item->>'usd')::numeric) FILTER (WHERE item->>'usage_type' = ANY(?)) AS output_usd,
              sum((item->>'tokens')::bigint) FILTER (WHERE item->>'usage_type' = ANY(?)) AS output_priced
            FROM jsonb_array_elements(CASE WHEN jsonb_typeof(?) = 'array' THEN ? ELSE '[]'::jsonb END) item
            WHERE item->>'usd' IS NOT NULL
            """,
            ^usage_tiers("input"),
            ^usage_tiers("input"),
            ^usage_tiers("uncached_input"),
            ^usage_tiers("uncached_input"),
            ^usage_tiers("cache_read"),
            ^usage_tiers("cache_read"),
            ^usage_tiers("cache_write"),
            ^usage_tiers("cache_write"),
            ^usage_tiers("output"),
            ^usage_tiers("output"),
            r.cost_line_items,
            r.cost_line_items
          ),
        as: :items,
        on: true,
        select: ^values
      )

    totals =
      Repo.one(
        from(v in subquery(requests),
          select:
            ^Map.new(@usage_parts, fn {key, _label, _role, _tiers, columns} ->
              {key, part_totals(columns)}
            end)
        )
      )

    for {key, label, role, _tiers, _columns} <- @usage_parts,
        do: totals |> Map.fetch!(key) |> Map.merge(%{key: key, label: label, role: role})
  end

  defp part_totals(%{tokens: tokens, usd: usd, priced: priced}) do
    %{
      tokens: dynamic([v], type(sum(field(v, ^tokens)), :integer)),
      usd: dynamic([v], sum(field(v, ^usd))),
      requests: dynamic([v], count()),
      unknown_tokens: dynamic([v], filter(count(), is_nil(field(v, ^tokens)))),
      unpriced:
        dynamic(
          [v],
          filter(
            count(),
            is_nil(field(v, ^usd)) or is_nil(field(v, ^tokens)) or is_nil(field(v, ^priced)) or
              field(v, ^priced) < field(v, ^tokens)
          )
        )
    }
  end

  @doc """
  Bounded request evidence for one provider usage tier, over exactly the
  attributed-request population used by `usage_breakdown/1`. Zero and unknown
  meters remain separate; prices come only from the recorded tier items.
  """
  @spec usage_detail(key :: String.t(), opts :: scope(), page :: pos_integer()) :: map()
  def usage_detail(key, opts \\ [], page \\ 1) when key in @usage_keys do
    {label, tiers} = usage_definition(key)
    query = attributed_requests(opts)
    total = Repo.aggregate(query, :count)
    page = min(max(page, 1), max(1, ceil(total / 25)))

    values =
      Map.merge(usage_values(key, tiers), %{
        id: dynamic([request: r], type(r.id, Ecto.UUID)),
        at: dynamic([request: r], r.requested_at),
        model: dynamic([request: r], coalesce(r.resolved_model, r.requested_model)),
        backend: dynamic([request: r], r.backend_id)
      })

    rows =
      query
      |> order_by([request: r], desc: r.requested_at, desc: r.id)
      |> limit(25)
      |> offset(^((page - 1) * 25))
      |> select(^values)
      |> Repo.all()

    %{
      key: key,
      label: label,
      rows: rows,
      total: total,
      page: page,
      pages: max(1, ceil(total / 25))
    }
  end

  for {key, label, _role, tiers, _columns} <- @usage_parts do
    defp usage_definition(unquote(key)), do: {unquote(label), unquote(tiers)}
  end

  defp usage_tiers(key), do: key |> usage_definition() |> elem(1)

  defp usage_values(key, tiers) do
    tokens = usage_tokens(key)

    tier =
      dynamic(
        [request: r],
        fragment(
          "(SELECT sum((item->>'usd')::numeric) FROM jsonb_array_elements(CASE WHEN jsonb_typeof(?) = 'array' THEN ? ELSE '[]'::jsonb END) item WHERE item->>'usage_type' = ANY(?) AND item->>'usd' IS NOT NULL)",
          r.cost_line_items,
          r.cost_line_items,
          ^tiers
        )
      )

    priced_tokens =
      dynamic(
        [request: r],
        type(
          fragment(
            "(SELECT sum((item->>'tokens')::bigint) FROM jsonb_array_elements(CASE WHEN jsonb_typeof(?) = 'array' THEN ? ELSE '[]'::jsonb END) item WHERE item->>'usage_type' = ANY(?) AND item->>'usd' IS NOT NULL)",
            r.cost_line_items,
            r.cost_line_items,
            ^tiers
          ),
          :integer
        )
      )

    %{tokens: tokens, usd: tier, priced_tokens: priced_tokens}
  end

  defp attributed_request_ids(opts) do
    opts
    |> spend_rows_query()
    |> exclude(:group_by)
    |> exclude(:select)
    |> select([a], %{id: type(a.gateway_request_id, Ecto.UUID)})
    |> distinct(true)
  end

  defp attributed_requests(opts) do
    from(r in RequestRecord, as: :request, where: r.id in subquery(attributed_request_ids(opts)))
  end

  defp usage_tokens("input"), do: dynamic([request: r], total_input(r.usage))
  defp usage_tokens("uncached_input"), do: dynamic([request: r], uncached_input(r.usage))
  defp usage_tokens("cache_read"), do: dynamic([request: r], cache_read(r.usage))
  defp usage_tokens("cache_write"), do: dynamic([request: r], cache_write(r.usage))

  defp usage_tokens("output"),
    do: dynamic([request: r], fragment("(?->>'output_tokens')::bigint", r.usage))

  @doc """
  Attributed activation content for named skills and workflows: the loading
  call, its paired result, and injected skill text. Estimates use each
  request's recorded tier prices, exactly as `spend/1` does. This does not
  assign later work to an activation or claim its full execution cost.
  """
  @spec invocations(opts :: scope()) :: [map()]
  def invocations(opts \\ []) do
    # Resolve scoped activations once. A nested loop over a derived table can
    # otherwise repeat the full attribution lookup for every candidate block
    # when Postgres underestimates the number of attributions.
    results =
      from(t in ToolCall,
        join: m in Message,
        on: m.id == t.use_message_id,
        join: request in "activation_requests",
        on: request.id == m.first_request_id,
        where: not is_nil(t.result_block_hash) and t.invoked_kind in ["skill", "workflow"],
        distinct: [t.result_block_hash, t.agent_id],
        select: %{
          hash: t.result_block_hash,
          kind: t.invoked_kind,
          name: t.invoked_name,
          agent_id: t.agent_id
        }
      )

    kind =
      dynamic(
        [block: c, invocation: invocation],
        fragment("coalesce(?, ?)", c.invoked_kind, invocation.kind)
      )

    # Skill text is named as `SkillText.block_name/0` names it.
    name =
      dynamic(
        [block: c, invocation: invocation],
        fragment(
          "CASE WHEN ? = 'skill_body' THEN ? ELSE coalesce(?, ?) END",
          c.invoked_kind,
          ^SkillText.block_name(),
          c.invoked_name,
          invocation.name
        )
      )

    rows =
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
        left_join: invocation in "invocation_results",
        as: :invocation,
        on: invocation.hash == c.hash and invocation.agent_id == a.agent_id,
        where: is_nil(a.superseded_by) and a.tokens > 0,
        where: ^scope_filter(opts),
        where:
          c.invoked_kind in ["skill", "skill_body", "workflow"] or not is_nil(invocation.kind)
      )
      |> with_cte("activation_requests", as: ^attributed_request_ids(opts), materialized: true)
      |> with_cte("invocation_results", as: ^results, materialized: true)
      |> group_by(^[dynamic([a], a.gateway_request_id), dynamic([a], a.direction), kind, name])
      |> select(
        ^%{
          request_id: dynamic([a], a.gateway_request_id),
          direction: dynamic([a], a.direction),
          kind: kind,
          name: name,
          tokens: dynamic([a], type(sum(a.tokens), :integer))
        }
      )
      |> filter_spec(opts[:filter])
      |> Repo.all()

    rates = rates(Enum.map(rows, & &1.request_id) |> Enum.uniq())

    rows
    |> Enum.group_by(&{if(&1.kind == "skill_body", do: "skill", else: &1.kind), &1.name})
    |> Enum.map(fn {{kind, name}, parts} ->
      Enum.reduce(
        parts,
        %{kind: kind, name: name, tokens: 0, usd: nil, unpriced_tokens: 0},
        fn part, acc ->
          rate = Spend.rate_for(rates, part)

          %{
            acc
            | tokens: acc.tokens + part.tokens,
              usd: Spend.add_decimal(acc.usd, if(rate, do: Decimal.mult(rate, part.tokens))),
              unpriced_tokens: acc.unpriced_tokens + if(rate, do: 0, else: part.tokens)
          }
        end
      )
    end)
    |> Enum.sort_by(&{-&1.tokens, &1.name})
  end

  @typedoc "One bucket of the spend view. `usd: nil` means unpriced, never $0."
  @type spend_bucket :: Spend.bucket()

  @doc """
  Dollars by composition bucket — an explicitly-approximate diagnostic that
  never sums into a bill (the ADR-0009 posture for per-mechanism views).

  Money comes from each request's own recorded `cost_line_items` (the
  actual-side price provenance), turned into two per-request rates:

  * **Input components** price at the blended *fresh* rate — the
    non-cache-read input tiers' dollars over those tiers' tokens. Attributed
    tokens are a span's new content, billed at exactly those tiers; the
    cache reads they exclude are replay, and the waste report prices replay
    by allocating cache reads first — complementary by construction, not
    double-counted.
  * **Output components** price at the output tier's own rate, which is not
    blended at all.

  A request without line items — everything settled before price provenance
  was recorded, and every leg with no tariff at all, an on-premises engine's
  among them — contributes its tokens to `unpriced_tokens` and never a dollar.
  The test is the line items, not the row's `unpriced` flag: since
  ADR-0115 an interrupted stream is unpriced as a *request* while its prompt
  components are recorded, and those tokens were charged for at exactly these
  rates. `total_usd` is `nil` when nothing in scope was priceable.
  """
  @spec spend(scope()) :: Spend.summary()
  def spend(opts \\ []) do
    rows = spend_rows(opts)
    rates = rates(rows |> Enum.map(& &1.request_id) |> Enum.uniq())

    Spend.summarize(rows, rates, @buckets)
  end

  # Marks this view's reads so `SpendLiveTest`'s fold-not-query guard can
  # recognize its one sanctioned ledger read (see that page's moduledoc).
  @spend_telemetry [telemetry_options: [composition_spend: true]]

  defp rates([]), do: %{}

  defp rates(request_ids) do
    Repo.all(
      from(r in "gateway_requests",
        where: type(r.id, Ecto.UUID) in ^request_ids,
        select: {type(r.id, Ecto.UUID), r.cost_line_items}
      ),
      @spend_telemetry
    )
    |> Map.new(fn {id, items} -> {id, line_rates(items)} end)
  end

  @doc """
  The two per-token rates `spend/1` prices attributions at, from one
  request's line items (`cost_line_items`' shape: string keys, `usd` a
  decimal string): `input` is the blended fresh rate over the non-cache-read
  input tiers, `output` the output tier's rate. Either is nil when the items
  do not price it.
  """
  @spec line_rates(items :: [map()] | nil) :: %{
          input: Decimal.t() | nil,
          output: Decimal.t() | nil
        }
  def line_rates(items), do: %{input: fresh_rate(items), output: output_rate(items)}

  # $-per-token over the non-cache-read input tiers — what a span's new
  # content was actually billed at.
  defp fresh_rate(items) when is_list(items) do
    {usd, tokens} =
      items
      |> Enum.filter(&(&1["usage_type"] in @fresh_tiers and is_binary(&1["usd"])))
      |> Enum.reduce({Decimal.new(0), 0}, fn item, {usd, tokens} ->
        {Decimal.add(usd, Decimal.new(item["usd"])), tokens + (item["tokens"] || 0)}
      end)

    if tokens > 0, do: Decimal.div(usd, tokens)
  end

  defp fresh_rate(_no_items), do: nil

  defp output_rate(items) when is_list(items) do
    case Enum.find(items, &(&1["usage_type"] == "output")) do
      %{"usd" => usd, "tokens" => tokens}
      when is_binary(usd) and is_integer(tokens) and tokens > 0 ->
        Decimal.div(Decimal.new(usd), tokens)

      _no_output_item ->
        nil
    end
  end

  defp output_rate(_no_items), do: nil

  # Grouped one level finer than `rows/1` — per request and direction — so
  # each part can meet its own request's rate. Zero-token rows carry no money
  # and are skipped.
  defp spend_rows(opts) do
    Repo.all(
      spend_rows_query(opts),
      @spend_telemetry
    )
  end

  defp spend_rows_query(opts) do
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
      left_join: tc in subquery(result_names_query()),
      on: tc.result_block_hash == a.block_hash,
      where: is_nil(a.superseded_by) and a.tokens > 0,
      where: ^scope_filter(opts),
      group_by: [
        type(a.gateway_request_id, Ecto.UUID),
        a.direction,
        fragment(
          @bucket_case,
          r.request_class,
          c.section,
          c.block_type,
          c.block_type,
          c.block_type,
          c.section,
          c.role,
          c.role,
          c.block_type
        ),
        fragment("coalesce(?, ?)", c.tool_name, tc.tool_name)
      ],
      select: %{
        request_id: type(a.gateway_request_id, Ecto.UUID),
        direction: a.direction,
        bucket:
          fragment(
            @bucket_case,
            r.request_class,
            c.section,
            c.block_type,
            c.block_type,
            c.block_type,
            c.section,
            c.role,
            c.role,
            c.block_type
          ),
        child: fragment("coalesce(?, ?)", c.tool_name, tc.tool_name),
        tokens: type(coalesce(sum(a.tokens), 0), :integer)
      }
    )
    |> filter_spec(opts[:filter])
  end

  @doc """
  The ADR-0026 result-naming join, as a composable subquery: one row per
  result block hash, carrying the tool name of the call that produced it. A
  result block's hash embeds its call's `tool_use_id`, so one hash names one
  call — `distinct` only collapses the same call absorbed under several
  agents' rows, which agree on the name by construction. Public because the
  insight read side (`Ixway.Observe.Extract.Insights.tool_activity_split/2`)
  must count exactly the rows this module's tool breakdown counts, and that
  conservation is only checkable while the naming rule has one definition.
  """
  @spec result_names_query() :: Ecto.Query.t()
  def result_names_query do
    from t in ToolCall,
      where: not is_nil(t.result_block_hash),
      distinct: t.result_block_hash,
      select: %{result_block_hash: t.result_block_hash, tool_name: t.tool_name}
  end

  # One dynamic per scope key, folded with AND — an absent key compiles to
  # the same unfiltered query the whole-window path always ran.
  defp scope_filter(opts) do
    [
      opts[:from] && dynamic([_a, r], r.requested_at >= ^opts[:from]),
      opts[:to] && dynamic([_a, r], r.requested_at < ^opts[:to]),
      opts[:session_id] &&
        dynamic([_a, r], type(r.derived_session_id, Ecto.UUID) == ^opts[:session_id]),
      opts[:request_ids] &&
        dynamic([a], type(a.gateway_request_id, Ecto.UUID) in ^opts[:request_ids]),
      opts[:model] && dynamic([_a, r], r.resolved_model == ^opts[:model]),
      opts[:backend_id] && dynamic([_a, r], r.backend_id == ^opts[:backend_id])
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce(true, fn clause, acc -> dynamic(^acc and ^clause) end)
  end

  # The page's filter, over the named bindings every query above declares.
  defp filter_spec(query, nil), do: query

  defp filter_spec(query, %Filter{} = filter),
    do: Filter.Ecto.apply(query, filter, Bindings.get(:composition))

  defp pad(index), do: index |> Integer.to_string() |> String.pad_leading(4, "0")
end
