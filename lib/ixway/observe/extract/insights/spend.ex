defmodule Ixway.Observe.Extract.Insights.Spend do
  @moduledoc "Places requests against turns, purposes, session archetypes and work products."

  import Ecto.Query

  alias Ixway.Observe.RequestRecord

  alias Ixway.Observe.Extract.{
    Eligibility,
    LabeledSession,
    LabeledTurn,
    SessionInsight,
    TurnInsight,
    WorkProduct
  }

  alias Ixway.Repo

  alias Ixway.Observe.Extract.Insights.Turns

  # -- the org rollup --------------------------------------------------------

  # Three ways a request fails to name a purpose, and they are not the same
  # fact. `overhead` is by design — an excluded-class request (harness
  # utility, compaction, the labeler's own traffic) is never labelable and
  # its spend is real but is not work anyone asked for. `unplaced` is the
  # coverage gap: conversational traffic that carried no turn boundary, so
  # nothing places it. Collapsing them into one "unattributed" bar buries a
  # 58% figure whose halves an operator would act on differently.
  @overhead "overhead"
  @unplaced "unplaced"

  @typedoc """
  One purpose's share of the plane's spend. `unpriced` counts requests whose
  model had no price — never folded into `cost_usd` as zero. Cost is nil
  when no contributing request is priced; mixed buckets retain the known
  subtotal beside their unpriced request count.
  """
  @type purpose_spend :: %{
          activity: String.t(),
          domain: String.t() | nil,
          cost_usd: Decimal.t() | nil,
          requests: non_neg_integer(),
          unpriced: non_neg_integer(),
          tokens: non_neg_integer()
        }

  @doc """
  What the money went to, by the *purpose* of the work rather than by turn.

  Each request is attributed to the turn it was serving — the highest-`seq`
  boundary message it carried, the one rule `by_request/2` already uses — and
  that turn's labeled activity is the purpose. Group by `:activity` (the
  default) or `:activity_domain` for the finer cut.

  **The split conserves.** Every request lands in exactly one bucket, and a
  request whose boundary carries no label, or which carried no boundary at
  all, lands in an explicit residual bucket rather than being dropped.
  Σ buckets == the plane's total spend, and that is a test, not a
  hope — the same discipline `tool_activity_split/2` holds.

  `unattributed` is large on a real plane and that is honest: a request that
  replayed a reconstructed thread never carried a boundary, so nothing places
  it. It is the coverage meter for this page, not an error.

  Deterministic — no labeler runs to render this. It reads the labels the
  turn tier already wrote.

  `opts[:filter]` is a `%Ixway.Query.Filter{}` — the Workforce page's
  window, person and unit (`Ixway.Org.activity/2`) — applied to the request
  rows before they are placed, so a scope's buckets still partition that
  scope's spend; its time range replaces `:since`.
  """
  @spec purpose_spend(opts :: keyword()) :: [purpose_spend()]
  def purpose_spend(opts \\ []) do
    group = Keyword.get(opts, :group, :activity)

    requests = request_costs(opts)

    requests
    |> Enum.group_by(purpose_placer(opts))
    |> Enum.map(fn {{activity, domain}, rows} ->
      %{
        activity: activity,
        domain: if(group == :activity, do: nil, else: domain),
        cost_usd: rows |> Enum.map(& &1.cost_usd) |> Enum.reduce(nil, &Turns.add_cost/2),
        requests: length(rows),
        unpriced: Enum.count(rows, & &1.unpriced),
        tokens: rows |> Enum.map(& &1.tokens) |> Enum.sum()
      }
    end)
    |> merge_by_group(group)
    # Descending by spend. `Enum.sort_by/2` on a `Decimal` falls back to
    # Erlang term order, which compares the struct's `coef` before its `exp`
    # — it sorts, it just does not sort by value ($5.43 landed above $1.66).
    # Same trap as `DateTime` in `session_path/1`; both need an explicit
    # comparator.
    |> Enum.sort_by(& &1, &purpose_desc/2)
  end

  @doc """
  `purpose_spend/1`'s placement rule as a function: given a request map with
  `:id` and `:request_class`, the `{activity, domain}` bucket it lands in,
  residuals included. Takes the same options, so a reader that keeps its own
  request rows (the Workforce spend map) places them exactly as the activity
  panel beside it does.
  """
  @spec purpose_placer(opts :: keyword()) ::
          (%{id: Ecto.UUID.t(), request_class: String.t() | nil} ->
             {String.t(), String.t() | nil})
  def purpose_placer(opts \\ []) do
    serving = serving_turns(opts)
    purposes = purposes_by_turn()
    ephemeral = ephemeral_purposes(opts)
    excluded = MapSet.new(Eligibility.excluded_classes())

    &bucket(&1, serving, purposes, ephemeral, excluded)
  end

  @doc "SQL grouping expression for the same request-purpose placement as `purpose_placer/1`."
  @spec purpose_expression(opts :: keyword()) :: Ecto.Query.dynamic_expr()
  def purpose_expression(opts \\ []) do
    ephemeral =
      opts
      |> ephemeral_purposes()
      |> Enum.group_by(fn {_id, {activity, _domain}} -> activity end, &elem(&1, 0))
      |> Enum.reduce(dynamic(^@unplaced), fn {activity, ids}, fallback ->
        dynamic(
          [request: r],
          fragment(
            "CASE WHEN ? = ANY(?) THEN ? ELSE ? END",
            type(r.id, Ecto.UUID),
            type(^ids, {:array, Ecto.UUID}),
            ^activity,
            ^fallback
          )
        )
      end)

    excluded = Eligibility.excluded_classes()

    dynamic(
      [request: r],
      fragment(
        "CASE WHEN ? = ANY(?) THEN ? WHEN ? IS NOT NULL THEN COALESCE((SELECT ti.activity FROM labeled_turns lt JOIN turn_insights ti ON ti.id = lt.turn_insight_id WHERE lt.turn_id = ?), ?) ELSE ? END",
        r.request_class,
        ^excluded,
        ^@overhead,
        r.serving_turn_id,
        r.serving_turn_id,
        ^@unplaced,
        ^ephemeral
      )
    )
  end

  # A request names a purpose only through the turn it served. Everything
  # else is named for *why* it could not, never dropped.
  #
  # The stored answer wins where there is one: it *measured* which boundary
  # the request carried, while the ephemeral map infers it from the sequence
  # (`Turns.ephemeral_runs/1` documents exactly where that inference is wrong). A
  # request with neither is unplaced, as before.
  defp bucket(request, serving, purposes, ephemeral, excluded) do
    cond do
      MapSet.member?(excluded, request.request_class) ->
        {@overhead, nil}

      turn = Map.get(serving, request.id) ->
        Map.get(purposes, turn, {@unplaced, nil})

      purpose = Map.get(ephemeral, request.id) ->
        purpose

      true ->
        {@unplaced, nil}
    end
  end

  # Request → the purpose of the turn it was serving, for a deployment that
  # stored no turns. Empty unless the ephemeral tier has written anchors.
  defp ephemeral_purposes(opts) do
    opts
    |> Turns.ephemeral_runs()
    |> Enum.flat_map(&Turns.serving_runs/1)
    |> Enum.flat_map(fn {run, label} ->
      for row <- run.rows, do: {row.request_id, {label.activity, label.domain}}
    end)
    |> Map.new()
  end

  defp purpose_desc(a, b) do
    case cost_compare(a.cost_usd, b.cost_usd) do
      :gt -> true
      :lt -> false
      :eq -> {a.activity, a.domain || ""} <= {b.activity, b.domain || ""}
    end
  end

  # Grouping by activity alone means several {activity, domain} buckets fold
  # together — done after the fact so both cuts read the same rows.
  defp merge_by_group(rows, :activity_domain), do: rows

  defp merge_by_group(rows, :activity) do
    rows
    |> Enum.group_by(& &1.activity)
    |> Enum.map(fn {activity, group} ->
      %{
        activity: activity,
        domain: nil,
        cost_usd: group |> Enum.map(& &1.cost_usd) |> Enum.reduce(nil, &Turns.add_cost/2),
        requests: group |> Enum.map(& &1.requests) |> Enum.sum(),
        unpriced: group |> Enum.map(& &1.unpriced) |> Enum.sum(),
        tokens: group |> Enum.map(& &1.tokens) |> Enum.sum()
      }
    end)
  end

  defp request_costs(opts) do
    Repo.all(
      from(r in RequestRecord,
        as: :request,
        select: %{
          id: type(r.id, Ecto.UUID),
          request_class: r.request_class,
          cost_usd: r.cost_usd,
          unpriced: r.unpriced,
          tokens:
            coalesce(r.total_input_tokens, 0) +
              coalesce(fragment("(? ->> 'output_tokens')::bigint", r.usage), 0)
        }
      )
      |> Turns.scope(opts),
      Turns.purpose_telemetry()
    )
  end

  # Request → the turn it served, plane-wide. Same rule as `by_request/2`:
  # the turn its thread's last boundary opened, recorded at accretion
  # (`serving_turn_id`, ADR-0144).
  defp serving_turns(opts) do
    Repo.all(
      from(r in RequestRecord,
        as: :request,
        where: not is_nil(r.serving_turn_id),
        select: {type(r.id, Ecto.UUID), type(r.serving_turn_id, Ecto.UUID)}
      )
      |> Turns.scope(opts),
      Turns.purpose_telemetry()
    )
    |> Map.new()
  end

  defp purposes_by_turn do
    Repo.all(
      from lt in LabeledTurn,
        join: ti in TurnInsight,
        on: ti.id == lt.turn_insight_id,
        select: {type(lt.turn_id, Ecto.UUID), ti.activity, ti.domain}
    )
    |> Map.new(fn {turn_id, activity, domain} -> {turn_id, {activity, domain}} end)
  end

  @unsummarized "unsummarized"

  @typedoc """
  One session archetype's slice of the plane: how many sessions took that
  shape, what they cost, and what they produced. `outcomes` is a count per
  outcome — never a rate (ADR-0034).
  """
  @type archetype_slice :: %{
          archetype: String.t(),
          requests: non_neg_integer(),
          priced_requests: non_neg_integer(),
          unpriced: non_neg_integer(),
          sessions: non_neg_integer(),
          cost_usd: Decimal.t() | nil,
          median_turns: non_neg_integer(),
          hard_products: non_neg_integer(),
          outcomes: %{String.t() => non_neg_integer()}
        }

  @doc """
  Sessions compared to sessions, by the shape their work took.

  This is the panel that makes the org page more than a turn rollup:
  `build_out` at N sessions and $X with 8 detector-proven products each,
  beside `research_dig` at $Y with 0.2 each, is a sentence no count of turns
  can form.

  **It conserves**, like `purpose_spend/1` and unlike `product_kind_spend/1`:
  every conversational session is in exactly one row, and a settled session
  with no summary lands in the explicit `"#{@unsummarized}"` row rather than
  shrinking the denominator. A page that quietly dropped those would report
  an archetype mix over whichever half happened to be labeled.

  `outcomes` is deliberately a map of counts. There is no success rate here
  and there must never be one: a single figure would launder unsummarized
  sessions, sessions with no products, and an LLM judgment into one number
  carrying an authority none of its inputs have.
  """
  @spec archetype_spend(opts :: keyword()) :: [archetype_slice()]
  def archetype_spend(opts \\ []) do
    costs = session_costs(opts)

    # Only the sessions the scope holds: a label outlives the window and
    # the filter, and a summarized session from outside either would
    # otherwise land here at $0 — a row a person page must not carry.
    labeled = Enum.filter(labeled_session_rows(), &Map.has_key?(costs, &1.session_id))
    labeled_ids = MapSet.new(labeled, & &1.session_id)

    unsummarized =
      costs
      |> Map.keys()
      |> Enum.reject(&MapSet.member?(labeled_ids, &1))
      |> Enum.map(&%{session_id: &1, archetype: @unsummarized, outcome: nil, turns: 0, hard: 0})

    (labeled ++ unsummarized)
    |> Enum.group_by(& &1.archetype)
    |> Enum.map(fn {archetype, rows} -> archetype_slice(archetype, rows, costs) end)
    |> Enum.sort_by(& &1, &archetype_desc/2)
  end

  defp archetype_slice(archetype, rows, costs) do
    turns = rows |> Enum.map(& &1.turns) |> Enum.sort()
    billed = Enum.map(rows, &Map.fetch!(costs, &1.session_id))

    Map.merge(pricing_totals(billed), %{
      archetype: archetype,
      sessions: length(rows),
      cost_usd: billed |> Enum.map(& &1.cost) |> Enum.reduce(nil, &Turns.add_cost/2),
      median_turns: Enum.at(turns, div(length(turns), 2)) || 0,
      hard_products: rows |> Enum.map(& &1.hard) |> Enum.sum(),
      outcomes: rows |> Enum.map(& &1.outcome) |> Enum.reject(&is_nil/1) |> Enum.frequencies()
    })
  end

  defp archetype_desc(a, b) do
    case cost_compare(a.cost_usd, b.cost_usd) do
      :gt -> true
      :lt -> false
      :eq -> a.archetype <= b.archetype
    end
  end

  defp labeled_session_rows do
    Repo.all(
      from ls in LabeledSession,
        join: si in SessionInsight,
        on: si.id == ls.session_insight_id,
        select: %{
          session_id: type(ls.session_id, Ecto.UUID),
          archetype: si.archetype,
          outcome: si.outcome,
          turns: si.turns_total,
          hard: si.hard_products
        }
    )
  end

  # Conversational sessions and what they cost. Class-scoped, so the labeler's
  # own sessions — 3,354 of 3,798 rows on an early deployment — are not archetypes.
  defp session_costs(opts) do
    Repo.all(
      from(r in RequestRecord,
        as: :request,
        where: not is_nil(r.derived_session_id),
        where: r.request_class not in ^Eligibility.excluded_classes(),
        group_by: r.derived_session_id,
        select:
          {type(r.derived_session_id, Ecto.UUID),
           %{
             cost: sum(r.cost_usd),
             requests: count(r.id),
             priced_requests: count(r.cost_usd),
             unpriced: filter(count(r.id), r.unpriced)
           }}
      )
      |> Turns.scope(opts),
      Turns.purpose_telemetry()
    )
    |> Map.new()
  end

  @doc "The literal row a settled-but-unsummarized session lands in."
  @spec unsummarized_label() :: String.t()
  def unsummarized_label, do: @unsummarized

  @typedoc "What the turns that produced one kind of work product were billed."
  @type product_kind_spend :: %{
          kind: String.t(),
          requests: non_neg_integer(),
          priced_requests: non_neg_integer(),
          unpriced: non_neg_integer(),
          products: non_neg_integer(),
          turns: non_neg_integer(),
          cost_usd: Decimal.t() | nil,
          tokens: non_neg_integer()
        }

  @doc """
  Spend beside what it produced, by work-product kind.

  For each kind, the billed cost of the requests that served the turns which
  produced one. **This does not conserve, and must not be presented as if it
  did**: a turn that produced a commit *and* a test run counts in both rows,
  because "what did our commits cost" and "what did our test runs cost" are
  both fair questions and neither is answered by halving the turn's cost.
  `distinct_cost_usd` beside it is the un-double-counted figure. Nullable costs
  and request-level pricing coverage preserve unknown cost, measured zero, and
  a mixed scope's known subtotal without treating unpriced requests as free.

  Unlike `purpose_spend/1`, which is a partition, this is a set of
  overlapping slices, and the page says so in those words.
  """
  @spec product_kind_spend(opts :: keyword()) ::
          %{
            kinds: [product_kind_spend()],
            distinct_cost_usd: Decimal.t() | nil,
            distinct_requests: non_neg_integer(),
            distinct_priced_requests: non_neg_integer(),
            distinct_unpriced: non_neg_integer()
          }
  def product_kind_spend(opts \\ []) do
    turn_kinds =
      Repo.all(
        from wp in WorkProduct,
          where: not is_nil(wp.turn_id),
          select: {type(wp.turn_id, Ecto.UUID), wp.kind}
      )

    costs = turn_costs(opts)
    turn_kinds = Enum.filter(turn_kinds, fn {turn_id, _kind} -> Map.has_key?(costs, turn_id) end)

    kinds =
      turn_kinds
      |> Enum.group_by(fn {_turn_id, kind} -> kind end, fn {turn_id, _kind} -> turn_id end)
      |> Enum.map(fn {kind, turn_ids} ->
        distinct = Enum.uniq(turn_ids)
        billed = Enum.map(distinct, &Map.fetch!(costs, &1))

        Map.merge(pricing_totals(billed), %{
          kind: kind,
          products: length(turn_ids),
          turns: length(distinct),
          cost_usd: billed |> Enum.map(& &1.cost) |> Enum.reduce(nil, &Turns.add_cost/2),
          tokens: billed |> Enum.map(& &1.tokens) |> Enum.sum()
        })
      end)
      |> Enum.sort_by(& &1, &kind_desc/2)

    distinct_billed =
      turn_kinds |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.map(&Map.fetch!(costs, &1))

    coverage = pricing_totals(distinct_billed)

    %{
      kinds: kinds,
      distinct_cost_usd:
        distinct_billed |> Enum.map(& &1.cost) |> Enum.reduce(nil, &Turns.add_cost/2),
      distinct_requests: coverage.requests,
      distinct_priced_requests: coverage.priced_requests,
      distinct_unpriced: coverage.unpriced
    }
  end

  defp kind_desc(a, b) do
    case cost_compare(a.cost_usd, b.cost_usd) do
      :gt -> true
      :lt -> false
      :eq -> a.kind <= b.kind
    end
  end

  @doc "Groups serving-request costs and pricing coverage by turn."
  # Turn -> what the requests serving it were billed. Same rule as everywhere:
  # the request's highest-`seq` boundary names the turn it served. Public
  # for `Ixway.Org.products/2`, which prices a scope's producing turns.
  @spec turn_costs(opts :: keyword()) :: %{
          Ecto.UUID.t() => %{
            cost: Decimal.t() | nil,
            tokens: non_neg_integer(),
            requests: non_neg_integer(),
            priced_requests: non_neg_integer(),
            unpriced: non_neg_integer()
          }
        }
  def turn_costs(opts \\ []) do
    Repo.all(
      from(r in RequestRecord,
        as: :request,
        where: not is_nil(r.serving_turn_id),
        select: %{
          turn_id: type(r.serving_turn_id, Ecto.UUID),
          cost: r.cost_usd,
          unpriced: r.unpriced,
          tokens:
            coalesce(r.total_input_tokens, 0) +
              coalesce(fragment("(? ->> 'output_tokens')::bigint", r.usage), 0)
        }
      )
      |> Turns.scope(opts),
      Turns.purpose_telemetry()
    )
    |> Enum.group_by(& &1.turn_id)
    |> Map.new(fn {turn_id, rows} ->
      {turn_id,
       %{
         cost: rows |> Enum.map(& &1.cost) |> Enum.reduce(nil, &Turns.add_cost/2),
         requests: length(rows),
         priced_requests: Enum.count(rows, &(not is_nil(&1.cost))),
         unpriced: Enum.count(rows, & &1.unpriced),
         tokens: rows |> Enum.map(& &1.tokens) |> Enum.sum()
       }}
    end)
  end

  @typedoc """
  The turn one request was serving, and the work products recorded against
  it. `tier` says which rule placed the request — `:stored`, a boundary the
  request measurably carried, or `:ephemeral`, ADR-0074's run inference —
  and `turn` is the boundary message's id or, under the ephemeral tier, the
  turn insight's (an ephemeral turn *is* its label). `labeled` is false only
  for a stored turn no label anchors yet, whose empty `products` is therefore
  not evidence that nothing was produced.
  """
  @type served_products :: %{
          tier: :stored | :ephemeral,
          turn: Ecto.UUID.t(),
          labeled: boolean(),
          products: [%{kind: String.t(), source: String.t()}]
        }

  @doc """
  The turn each of `request_ids` was serving, with that turn's work
  products — every source, for the caller to judge; the routing evaluator
  keeps only the detector-backed ones (ADR-0139).

  Placement is the one rule `purpose_spend/1` uses. The stored answer — the
  highest-`seq` boundary the request carried — wins, because it *measured*
  the turn; the ephemeral inference speaks only for a request the stored path
  could not place, and segments each such request's whole session, since a
  run is served by what its *successor* closed. A request neither places is
  absent, never guessed.

  Stored products join by `work_products.turn_id` — the turn the detector saw
  them in — not by the label: a memo-hit turn byte-identical to one already
  labeled shares its label (ADR-0033) but did not produce a second commit.
  Ephemeral products join by `turn_insight_id`, because under that tier the
  label is the only turn there is.
  """
  @spec served_products(request_ids :: [Ecto.UUID.t()]) :: %{
          Ecto.UUID.t() => served_products()
        }
  def served_products([]), do: %{}

  def served_products(request_ids) do
    stored = stored_serving(request_ids)
    ephemeral = request_ids |> Enum.reject(&Map.has_key?(stored, &1)) |> ephemeral_serving()

    stored_turns = stored |> Map.values() |> Enum.uniq()
    labeled = labeled_turns(stored_turns)
    by_turn = products_by(:turn_id, stored_turns)
    by_insight = products_by(:turn_insight_id, ephemeral |> Map.values() |> Enum.uniq())

    Map.merge(
      Map.new(stored, fn {request_id, turn} ->
        {request_id,
         %{
           tier: :stored,
           turn: turn,
           labeled: MapSet.member?(labeled, turn),
           products: Map.get(by_turn, turn, [])
         }}
      end),
      Map.new(ephemeral, fn {request_id, insight} ->
        {request_id,
         %{
           tier: :ephemeral,
           turn: insight,
           labeled: true,
           products: Map.get(by_insight, insight, [])
         }}
      end)
    )
  end

  # `serving_turns/1`'s rule over a given set of requests rather than a window.
  defp stored_serving(request_ids) do
    Repo.all(
      from r in RequestRecord,
        where: r.id in type(^request_ids, {:array, Ecto.UUID}),
        where: not is_nil(r.serving_turn_id),
        select: {type(r.id, Ecto.UUID), type(r.serving_turn_id, Ecto.UUID)}
    )
    |> Map.new()
  end

  # Request → the insight of the turn its run was serving. The runs are cut
  # over each session whole, never over `request_ids` alone: a run's label is
  # its successor's, and the successor is usually a request nobody asked about.
  defp ephemeral_serving([]), do: %{}

  defp ephemeral_serving(request_ids) do
    sessions =
      Repo.all(
        from r in RequestRecord,
          where: r.id in type(^request_ids, {:array, Ecto.UUID}),
          where: not is_nil(r.derived_session_id),
          distinct: true,
          select: type(r.derived_session_id, Ecto.UUID)
      )

    wanted = MapSet.new(request_ids)

    [session_ids: sessions]
    |> Turns.ephemeral_runs()
    |> Enum.flat_map(&Turns.serving_runs/1)
    |> Enum.flat_map(fn {run, label} ->
      for row <- run.rows,
          MapSet.member?(wanted, row.request_id),
          do: {row.request_id, label.insight_id}
    end)
    |> Map.new()
  end

  defp labeled_turns([]), do: MapSet.new()

  defp labeled_turns(turns) do
    Repo.all(
      from lt in LabeledTurn,
        where: lt.turn_id in type(^turns, {:array, Ecto.UUID}),
        distinct: true,
        select: type(lt.turn_id, Ecto.UUID)
    )
    |> MapSet.new()
  end

  defp products_by(_key, []), do: %{}

  defp products_by(key, ids) do
    Repo.all(
      from wp in WorkProduct,
        where: field(wp, ^key) in type(^ids, {:array, Ecto.UUID}),
        order_by: [asc: wp.kind, asc: wp.id],
        select: {type(field(wp, ^key), Ecto.UUID), %{kind: wp.kind, source: wp.source}}
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc """
  The two literals non-purpose spend lands in. `overhead` is excluded-class
  traffic — expected, not a gap. `unplaced` is conversational traffic that
  carried no turn boundary, which *is* the coverage gap.
  """
  @spec residual_labels() :: %{overhead: String.t(), unplaced: String.t()}
  def residual_labels, do: %{overhead: @overhead, unplaced: @unplaced}

  # Absence is not zero: a turn none of whose requests were priced keeps nil.
  defp pricing_totals(rows) do
    %{
      requests: Enum.sum_by(rows, & &1.requests),
      priced_requests: Enum.sum_by(rows, & &1.priced_requests),
      unpriced: Enum.sum_by(rows, & &1.unpriced)
    }
  end

  defp cost_compare(nil, nil), do: :eq
  defp cost_compare(nil, _priced), do: :lt
  defp cost_compare(_priced, nil), do: :gt
  defp cost_compare(left, right), do: Decimal.compare(left, right)
end
