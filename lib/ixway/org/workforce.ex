defmodule Ixway.Org.Workforce do
  @moduledoc "Reports workforce spend, activity and adoption using time-aware attribution."

  import Ecto.Query

  alias Ixway.Execution.Project
  alias Ixway.Intel.InferenceDebt

  alias Ixway.Observe.{
    CostParts,
    InputTokens,
    Message,
    Output,
    RequestRecord,
    Sessions,
    Spend,
    Waste
  }

  alias Ixway.Observe.Extract.{Insights, WorkProduct}
  alias Ixway.Org.{Mapping, Principal, PrincipalIdentity, Unit}
  alias Ixway.Query.{Bindings, Filter}
  alias Ixway.Repo

  alias Ixway.Org.Attribution

  @typedoc """
  Summed spend figures with the rollup's nil semantics (nil = nothing
  contributed). `input_tokens` is the providers' raw meter; Input is
  `total_input_tokens`, with `uncached_input_tokens` and
  `cache_write_tokens`, all nil while any contributing hour was folded
  before they were recorded (`Ixway.Observe.InputTokens`).
  """
  @type totals :: %{
          requests: non_neg_integer(),
          unpriced: non_neg_integer(),
          cost_usd: Decimal.t() | nil,
          saving_usd: Decimal.t() | nil,
          input_tokens: Decimal.t() | nil,
          output_tokens: Decimal.t() | nil,
          total_input_tokens: Decimal.t() | nil,
          uncached_input_tokens: Decimal.t() | nil,
          cache_write_tokens: Decimal.t() | nil,
          input_unknown_rows: non_neg_integer()
        }

  @type principal_row :: %{
          principal: Principal.t(),
          unit: Unit.t() | nil,
          identities: [String.t()],
          totals: totals()
        }

  @type unit_node :: %{
          unit: Unit.t(),
          children: [unit_node()],
          principals: [principal_row()],
          totals: totals(),
          active: non_neg_integer()
        }

  @typedoc """
  One level of the tree as `/workforce` renders it: the child units and the
  principals placed directly here, the scope's total, and — at the org
  level only — the unattributed remainder. `units` + `principals` (+
  `unattributed` at the org) sum to `total` at every level.
  """
  @type level :: %{
          scope:
            :org
            | {:unit, Unit.t()}
            | {:principal, Principal.t()}
            | :unattributed
            | {:missing, :unit | :principal, String.t()},
          units: [unit_node()],
          principals: [principal_row()],
          unattributed: %{identities: [String.t()], totals: totals()} | nil,
          total: totals()
        }

  @type spend :: %{
          units: [unit_node()],
          unplaced: %{principals: [principal_row()], totals: totals()},
          unattributed: %{identities: [String.t()], totals: totals()},
          principals: [principal_row()],
          total: totals()
        }

  @empty_totals %{
    requests: 0,
    unpriced: 0,
    saving_rows: 0,
    token_rows: 0,
    cost_usd: nil,
    saving_usd: nil,
    input_tokens: nil,
    output_tokens: nil,
    estimated_rows: 0,
    estimated_cost_usd: Decimal.new(0),
    policy_zero_rows: 0,
    total_input_tokens: nil,
    uncached_input_tokens: nil,
    cache_write_tokens: nil,
    input_unknown_rows: 0
  }

  ## Tree

  @doc "The unit tree with each unit's direct member count as of now."
  @spec tree(project_id :: Ecto.UUID.t()) :: [map()]
  def tree(project_id \\ Project.default_id()) do
    mapping = Attribution.mapping(project_id: project_id)
    now = DateTime.utc_now()

    members =
      mapping.principals
      |> Map.keys()
      |> Enum.map(&Attribution.unit_at(mapping, &1, now))
      |> Enum.reject(&is_nil/1)
      |> Enum.frequencies_by(& &1.id)

    build_tree(mapping.units, fn unit ->
      %{unit: unit, members: Map.get(members, unit.id, 0)}
    end)
  end

  ## Spend

  @doc """
  Spend since `from`, attributed to principals and rolled up the tree.

  Every bucket of the `identity` dimension lands exactly once: under the
  principal it resolves to, in the unit that principal was in at the
  bucket's hour (`unplaced` when none), or under `unattributed`. The sum
  of `units` + `unplaced` + `unattributed` is `total`, which is the
  window's ledger total — the invariant `Ixway.Org.Audit` checks on real
  rows.

  `opts[:mapping]` supplies a preloaded mapping (a page refreshing on a
  throttle loads it once), and `opts[:buckets]` the window's identity
  buckets (`Ixway.Observe.Spend.buckets(:identity, from)`) when a page
  reads several things off one read.

  Given a `%Ixway.Query.Filter{}` instead, the same fold over the filter's
  window, cut to the **level** the filter names (`t:level/0`): the org when
  it names no node, a unit's children and direct members for `org_unit`,
  one person's rows for `principal` (`unattributed` for the remainder).
  The whole window is folded once and the level cut from it, so a unit's
  total is exactly its share of the org's. `opts[:buckets]` supplies the
  window's buckets (`window_buckets/1`) when a page reads several things
  off one fold.
  """
  @spec spend(DateTime.t() | Filter.t(), opts :: [mapping: Mapping.t(), buckets: [map()]]) ::
          spend() | level()
  def spend(from_or_filter, opts \\ [])

  def spend(%DateTime{} = from, opts) do
    mapping = Keyword.get_lazy(opts, :mapping, &Attribution.global_mapping/0)
    buckets = Keyword.get_lazy(opts, :buckets, fn -> Spend.buckets(:identity, from) end)
    fold_buckets(buckets, mapping)
  end

  def spend(%Filter{} = filter, opts) do
    mapping = Keyword.get_lazy(opts, :mapping, &Attribution.global_mapping/0)
    buckets = Keyword.get_lazy(opts, :buckets, fn -> window_buckets(filter) end)

    buckets |> fold_buckets(mapping) |> level(filter, mapping)
  end

  @doc "Reads identity buckets in the filter window, starting at the first request for an open lower bound."
  @spec window_buckets(Filter.t()) :: [map()]
  def window_buckets(%Filter{} = filter) do
    {from, to} = Filter.time_bounds(filter)
    from = from || earliest_request() || DateTime.utc_now()

    Spend.buckets(:identity, from)
    |> Enum.reject(&(to && DateTime.compare(&1.bucket_start, to) != :lt))
  end

  defp earliest_request, do: Repo.one(from r in RequestRecord, select: min(r.requested_at))

  @doc "Which node a filter names: `{:unit, id}`, `{:principal, id}`, `:unattributed` or `:org`."
  @spec scope_of(Filter.t()) :: :org | :unattributed | {:unit | :principal, String.t()}
  def scope_of(%Filter{} = filter) do
    clauses = Filter.clauses(filter)

    cond do
      id = leaf_value(clauses, :principal) ->
        if id == Attribution.unattributed_value(), do: :unattributed, else: {:principal, id}

      id = leaf_value(clauses, :org_unit) ->
        {:unit, id}

      true ->
        :org
    end
  end

  defp leaf_value(clauses, field) do
    Enum.find_value(clauses, fn
      {^field, :eq, value} -> value
      {^field, :in, [value]} -> value
      _other -> nil
    end)
  end

  defp level(spend, filter, mapping) do
    case scope_of(filter) do
      :org ->
        %{
          scope: :org,
          units: spend.units,
          principals: spend.unplaced.principals,
          unattributed: spend.unattributed,
          total: spend.total
        }

      :unattributed ->
        %{
          scope: :unattributed,
          units: [],
          principals: [],
          unattributed: spend.unattributed,
          total: spend.unattributed.totals
        }

      {:unit, id} ->
        case find_node(spend.units, id) do
          nil ->
            missing(:unit, id)

          node ->
            %{
              scope: {:unit, node.unit},
              units: node.children,
              principals: node.principals,
              unattributed: nil,
              total: node.totals
            }
        end

      {:principal, id} ->
        case Map.get(mapping.principals, id) do
          nil ->
            missing(:principal, id)

          principal ->
            rows = Enum.filter(spend.principals, &(&1.principal.id == id))

            %{
              scope: {:principal, principal},
              units: [],
              principals: rows,
              unattributed: nil,
              total: sum_totals(Enum.map(rows, & &1.totals))
            }
        end
    end
  end

  @doc """
  An org-level `spend/2` result cut to a unit-scoped reader's grant
  (ADR-0215): the granted units' nodes only, no unplaced people and no
  unattributed remainder, the total being the granted nodes' own. Any other
  level is returned as it is: the page has already refused a node outside the
  grant.
  """
  @spec restrict_level(level(), unit_ids :: [Ecto.UUID.t()]) :: level()
  def restrict_level(%{scope: :org} = level, unit_ids) do
    granted = MapSet.new(unit_ids)

    nodes =
      level.units
      |> top_granted(granted)
      |> Enum.sort_by(& &1.unit.path)

    %{
      level
      | units: nodes,
        principals: [],
        unattributed: nil,
        total: sum_totals(Enum.map(nodes, & &1.totals))
    }
  end

  def restrict_level(level, _unit_ids), do: level

  # The outermost granted nodes: a granted node is kept whole, its subtree
  # with it; an ungranted one is only searched.
  defp top_granted(nodes, granted) do
    Enum.flat_map(nodes, fn node ->
      if MapSet.member?(granted, node.unit.id),
        do: [node],
        else: top_granted(node.children, granted)
    end)
  end

  defp missing(grain, id),
    do: %{
      scope: {:missing, grain, id},
      units: [],
      principals: [],
      unattributed: nil,
      total: @empty_totals
    }

  defp find_node(nodes, id) do
    Enum.find_value(nodes, fn node ->
      if node.unit.id == id, do: node, else: find_node(node.children, id)
    end)
  end

  @doc """
  Folds identity slices — `Ixway.Observe.Spend.by_dimension(:identity, _)`
  rows or the overview's folded `identities` slices — into `spend/2`'s
  shape without a bucket time; every principal is placed by its unit as of
  `at` (default now).

  This is what the Spend page's "By person" table reads: its slices come
  from the live fold, which carries no bucket, and a table that queried the
  rollup instead would drift from the folded total sitting above it.
  """
  @spec fold_slices(slices :: [map()], Mapping.t(), at :: DateTime.t()) :: spend()
  def fold_slices(slices, %Mapping{} = mapping, %DateTime{} = at \\ DateTime.utc_now()) do
    slices
    |> Enum.map(&Map.put(&1, :bucket_start, at))
    |> fold_buckets(mapping)
  end

  defp fold_buckets(buckets, mapping) do
    {attributed, unattributed} =
      Enum.split_with(buckets, fn bucket ->
        match?({:principal, _id}, Attribution.resolve(bucket.value, mapping))
      end)

    principal_rows =
      attributed
      |> Enum.group_by(fn bucket ->
        {:principal, id} = Attribution.resolve(bucket.value, mapping)
        unit = Attribution.unit_at(mapping, id, bucket.bucket_start)
        {id, unit && unit.id}
      end)
      |> Enum.map(fn {{principal_id, unit_id}, rows} ->
        %{
          principal: Map.fetch!(mapping.principals, principal_id),
          unit: unit_id && Map.fetch!(mapping.units, unit_id),
          identities: rows |> Enum.map(&composite(&1.value)) |> Enum.uniq() |> Enum.sort(),
          totals: sum_rows(rows)
        }
      end)
      |> Enum.sort_by(&sort_key(&1.totals), :desc)

    {placed, unplaced} = Enum.split_with(principal_rows, & &1.unit)
    by_unit = Enum.group_by(placed, & &1.unit.id)

    units =
      build_tree(mapping.units, fn unit ->
        %{unit: unit, principals: Map.get(by_unit, unit.id, [])}
      end)
      |> Enum.map(&total_node/1)

    %{
      units: units,
      unplaced: %{principals: unplaced, totals: sum_totals(Enum.map(unplaced, & &1.totals))},
      unattributed: %{
        identities: unattributed |> Enum.map(&composite(&1.value)) |> Enum.uniq() |> Enum.sort(),
        totals: sum_rows(unattributed)
      },
      principals: principal_rows,
      total: sum_rows(buckets)
    }
  end

  defp total_node(%{principals: principals, children: children} = node) do
    children = Enum.map(children, &total_node/1)

    totals =
      sum_totals(Enum.map(principals, & &1.totals) ++ Enum.map(children, & &1.totals))

    # Distinct across the subtree: a person who moved between two units of
    # it in the window is one active member, not two.
    active_ids =
      principals
      |> Enum.filter(&(&1.totals.requests > 0))
      |> MapSet.new(& &1.principal.id)
      |> then(
        &Enum.reduce(children, &1, fn child, acc -> MapSet.union(acc, child.active_ids) end)
      )

    %{node | children: children}
    |> Map.put(:totals, totals)
    |> Map.put(:active_ids, active_ids)
    |> Map.put(:active, MapSet.size(active_ids))
  end

  # Roots first, children under their parent, siblings by path. A unit whose
  # parent is missing from the mapping (a different project) is a root.
  defp build_tree(units, decorate) do
    by_parent = units |> Map.values() |> Enum.group_by(& &1.parent_id)

    walk = fn walk, parent_id ->
      by_parent
      |> Map.get(parent_id, [])
      |> Enum.sort_by(& &1.path)
      |> Enum.map(fn unit -> unit |> decorate.() |> Map.put(:children, walk.(walk, unit.id)) end)
    end

    roots = walk.(walk, nil)

    orphans =
      by_parent
      |> Map.keys()
      |> Enum.reject(&(is_nil(&1) or Map.has_key?(units, &1)))
      |> Enum.flat_map(&walk.(walk, &1))

    roots ++ orphans
  end

  # Rollup rows (`Spend.buckets/2`) and folded overview slices both carry
  # these fields; the counters carry the nil semantics through the fold.
  defp sum_rows(rows), do: sum_totals(Enum.map(rows, &row_totals/1))

  defp row_totals(row) do
    %{
      requests: int(row.requests),
      unpriced: int(row.unpriced),
      saving_rows: int(Map.get(row, :saving_rows, if(row.saving_usd, do: 1, else: 0))),
      token_rows: int(Map.get(row, :token_rows, if(row.input_tokens, do: 1, else: 0))),
      cost_usd: row.cost_usd,
      saving_usd: row.saving_usd,
      input_tokens: row.input_tokens,
      output_tokens: row.output_tokens
    }
    |> Map.merge(CostParts.sum([row]))
    |> Map.merge(InputTokens.sum([row]))
  end

  defp sum_totals(list) do
    summed =
      Enum.reduce(list, @empty_totals, fn totals, acc ->
        %{
          requests: acc.requests + totals.requests,
          unpriced: acc.unpriced + totals.unpriced,
          saving_rows: acc.saving_rows + totals.saving_rows,
          token_rows: acc.token_rows + totals.token_rows,
          cost_usd: add_decimal(acc.cost_usd, totals.cost_usd),
          saving_usd: add_decimal(acc.saving_usd, totals.saving_usd),
          input_tokens: add_decimal(acc.input_tokens, totals.input_tokens),
          output_tokens: add_decimal(acc.output_tokens, totals.output_tokens)
        }
        |> Map.merge(CostParts.sum([acc, totals]))
        |> Map.merge(InputTokens.sum([acc, totals]))
      end)

    %{
      summed
      | cost_usd: gate(summed.requests - summed.unpriced, summed.cost_usd),
        saving_usd: gate(summed.saving_rows, summed.saving_usd),
        input_tokens: gate(summed.token_rows, summed.input_tokens),
        output_tokens: gate(summed.token_rows, summed.output_tokens)
    }
  end

  defp gate(contributing, _value) when contributing <= 0, do: nil
  defp gate(_contributing, value), do: value

  defp add_decimal(nil, nil), do: nil
  defp add_decimal(nil, value), do: to_decimal(value)
  defp add_decimal(value, nil), do: to_decimal(value)
  defp add_decimal(a, b), do: Decimal.add(to_decimal(a), to_decimal(b))

  defp to_decimal(%Decimal{} = value), do: value
  defp to_decimal(value) when is_integer(value), do: Decimal.new(value)

  defp int(nil), do: 0
  defp int(value) when is_integer(value), do: value
  defp int(%Decimal{} = value), do: Decimal.to_integer(value)

  defp sort_key(totals), do: {cost_sort(totals.cost_usd), totals.requests}
  defp cost_sort(nil), do: -1.0
  defp cost_sort(%Decimal{} = value), do: Decimal.to_float(value)

  defp composite(nil), do: Spend.blank_identity()
  defp composite(value), do: value

  ## Workforce reads — every reader takes the page's filter

  @doc """
  What a scope's spend was *for*: `Ixway.Observe.Extract.Insights.purpose_spend/1`
  with the filter's person, unit and window pushed into its request and
  serving-turn selects. The `overhead` and `unplaced` residual rows stay,
  per scope, so the coverage of every activity figure is visible beside it.
  """
  @spec activity(Filter.t(), opts :: keyword()) :: [Insights.purpose_spend()]
  def activity(%Filter{} = filter, opts \\ []),
    do: Insights.purpose_spend(filter: filter, group: Keyword.get(opts, :group, :activity))

  @doc """
  The priced waste partition for a scope — `Ixway.Observe.Waste.report/1`
  under the same predicate, so the partition identity holds per person and
  per unit exactly as it does for the whole plane.
  """
  @spec waste(Filter.t(), opts :: keyword()) :: Waste.report()
  def waste(%Filter{} = filter, _opts \\ []), do: Waste.report(filter)

  @typedoc "A scope's sessions: the archetype/outcome distribution and the most recent conversations."
  @type sessions :: %{archetypes: [Insights.archetype_slice()], recent: [map()]}

  @doc """
  A scope's sessions compared to each other by the shape their work took
  (`Insights.archetype_spend/1`, conserving — unsummarized sessions are a
  row), with the most recent conversations for the person page
  (`Ixway.Observe.Sessions.overview/1`; `opts[:limit]`, default 25). The
  session `purpose` on a recent row is prose and falls under the gate. Pass
  `recent: false` for aggregate panels that only show counts.
  """
  @spec sessions(
          Filter.t(),
          opts :: [limit: pos_integer(), offset: non_neg_integer(), recent: boolean()]
        ) ::
          sessions()
  def sessions(%Filter{} = filter, opts \\ []) do
    recent =
      if Keyword.get(opts, :recent, true) do
        Sessions.overview(
          filter: filter,
          limit: Keyword.get(opts, :limit, 25),
          offset: Keyword.get(opts, :offset, 0)
        )
      else
        []
      end

    %{archetypes: Insights.archetype_spend(filter: filter), recent: recent}
  end

  @typedoc """
  What came out of a scope: durable outputs by kind (ADR-0067), the
  repositories they landed in, the labeler's work products by kind and
  source, the newest outputs, and the billed cost of the turns that
  produced any of them — two numbers, never a ratio: `turn_cost_usd` over
  `producing_turns`. Producing-request pricing coverage accompanies the known
  subtotal; `turn_cost_usd` is nil when none of those requests was priced.
  """
  @type products :: %{
          outputs: [%{kind: String.t(), count: non_neg_integer()}],
          output_count: non_neg_integer(),
          repositories: [%{repository: String.t(), count: non_neg_integer()}],
          work_products: [%{kind: String.t(), source: String.t(), count: non_neg_integer()}],
          work_product_count: non_neg_integer(),
          recent: [map()],
          producing_turns: non_neg_integer(),
          turn_cost_usd: Decimal.t() | nil,
          producing_requests: non_neg_integer(),
          producing_priced_requests: non_neg_integer(),
          producing_unpriced_requests: non_neg_integer()
        }

  @doc """
  Outputs and work products in a scope, reached through the producing turn's
  first request — the request that served the turn — so a person's products
  are the ones their own turns made, not everything a replayed history
  carried. Pass `recent: false` to omit individual records on an aggregate panel.
  """
  @spec products(
          Filter.t(),
          opts :: [limit: pos_integer(), offset: non_neg_integer(), recent: boolean()]
        ) ::
          products()
  def products(%Filter{} = filter, opts \\ []) do
    bindings = Bindings.get(:insights)

    outputs = output_counts(filter)

    repositories =
      Repo.all(
        from(o in Output,
          join: m in Message,
          on: m.id == o.turn_id,
          join: r in RequestRecord,
          as: :request,
          on: r.id == m.first_request_id,
          where: not is_nil(o.repository),
          group_by: o.repository,
          order_by: [desc: count(o.id, :distinct), asc: o.repository],
          limit: ^Keyword.get(opts, :limit, 10),
          select: %{repository: o.repository, count: count(o.id, :distinct)}
        )
        |> Filter.Ecto.apply(filter, bindings)
      )

    work_products =
      Repo.all(
        from(wp in WorkProduct,
          join: m in Message,
          on: m.id == wp.turn_id,
          join: r in RequestRecord,
          as: :request,
          on: r.id == m.first_request_id,
          group_by: [wp.kind, wp.source],
          order_by: [desc: count(wp.id, :distinct), asc: wp.kind, asc: wp.source],
          select: %{kind: wp.kind, source: wp.source, count: count(wp.id, :distinct)}
        )
        |> Filter.Ecto.apply(filter, bindings)
      )

    producing =
      Repo.all(
        from(m in Message,
          join: r in RequestRecord,
          as: :request,
          on: r.id == m.first_request_id,
          where:
            exists(from o in Output, where: o.turn_id == parent_as(:turn).id, select: 1) or
              exists(from wp in WorkProduct, where: wp.turn_id == parent_as(:turn).id, select: 1),
          select: type(m.id, Ecto.UUID)
        )
        |> from(as: :turn)
        |> Filter.Ecto.apply(filter, bindings)
      )

    costs = Insights.turn_costs(filter: filter)

    billed = producing |> Enum.map(&Map.get(costs, &1)) |> Enum.reject(&is_nil/1)
    turn_cost = Enum.reduce(billed, nil, &add_decimal(&1.cost, &2))

    %{
      outputs: outputs,
      output_count: outputs |> Enum.map(& &1.count) |> Enum.sum(),
      repositories: repositories,
      work_products: work_products,
      work_product_count: work_products |> Enum.map(& &1.count) |> Enum.sum(),
      recent:
        if(Keyword.get(opts, :recent, true), do: recent_outputs(filter, bindings, opts), else: []),
      producing_turns: length(producing),
      turn_cost_usd: turn_cost,
      producing_requests: Enum.sum_by(billed, & &1.requests),
      producing_priced_requests: Enum.sum_by(billed, & &1.priced_requests),
      producing_unpriced_requests: Enum.sum_by(billed, & &1.unpriced)
    }
  end

  defp recent_outputs(filter, bindings, opts) do
    Repo.all(
      from(o in Output,
        join: m in Message,
        on: m.id == o.turn_id,
        join: r in RequestRecord,
        as: :request,
        on: r.id == m.first_request_id,
        order_by: [desc: o.observed_at, desc: o.inserted_at, asc: o.id],
        limit: ^Keyword.get(opts, :limit, 10),
        offset: ^Keyword.get(opts, :offset, 0),
        select: %{
          id: type(o.id, Ecto.UUID),
          kind: o.kind,
          locator_kind: o.locator_kind,
          locator: o.locator,
          repository: o.repository,
          title: o.title,
          confidence: o.confidence,
          session_id: type(o.session_id, Ecto.UUID),
          turn_id: type(o.turn_id, Ecto.UUID),
          observed_at: o.observed_at
        }
      )
      |> Filter.Ecto.apply(filter, bindings)
    )
  end

  defp output_counts(filter) do
    Repo.all(
      from(o in Output,
        join: m in Message,
        on: m.id == o.turn_id,
        join: r in RequestRecord,
        as: :request,
        on: r.id == m.first_request_id,
        group_by: o.kind,
        order_by: [desc: count(o.id, :distinct), asc: o.kind],
        select: %{kind: o.kind, count: count(o.id, :distinct)}
      )
      |> Filter.Ecto.apply(filter, Bindings.get(:insights))
    )
  end

  @typedoc """
  Adoption for a unit scope: how many principals are placed in it (as of
  now), how many were active in the window, and when each active one was
  first seen. `not_onboarded` is the placed principals with no request in
  the window, by name. `roster_complete?` is whether every unit in the scope is
  marked complete — the page states adoption only then, else the active
  count alone.
  """
  @type adoption :: %{
          units: non_neg_integer(),
          members: non_neg_integer(),
          active: non_neg_integer(),
          roster_complete?: boolean(),
          first_seen: [%{principal: Principal.t(), at: DateTime.t()}],
          not_onboarded: [%{principal: Principal.t(), unit: Unit.t()}]
        }

  @doc """
  Active principals against the roster for the org or a unit. `nil` for a
  person scope — one person has no adoption. Reads the same window buckets
  `spend/2` folds (`opts[:buckets]`).
  """
  @spec adoption(Filter.t(), opts :: [mapping: Mapping.t(), buckets: [map()]]) ::
          adoption() | nil
  def adoption(%Filter{} = filter, opts \\ []) do
    mapping = Keyword.get_lazy(opts, :mapping, &Attribution.global_mapping/0)

    case scope_of(filter) do
      {:principal, _id} -> nil
      :unattributed -> nil
      :org -> adoption_for(Map.keys(mapping.units), filter, mapping, opts)
      {:unit, id} -> adoption_for(Attribution.subtree(id, mapping), filter, mapping, opts)
    end
  end

  defp adoption_for(unit_ids, filter, mapping, opts) do
    units = MapSet.new(unit_ids)
    now = DateTime.utc_now()

    placed =
      for {id, principal} <- mapping.principals,
          principal.status == "active",
          unit = Attribution.unit_at(mapping, id, now),
          MapSet.member?(units, unit.id),
          do: {id, %{principal: principal, unit: unit}}

    members = placed |> Enum.map(&elem(&1, 0)) |> MapSet.new()
    buckets = Keyword.get_lazy(opts, :buckets, fn -> window_buckets(filter) end)

    first_seen =
      buckets
      |> Enum.filter(&(int(&1.requests) > 0))
      |> Enum.flat_map(&placed_in(&1, units, mapping))
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.map(fn {id, times} ->
        %{principal: Map.fetch!(mapping.principals, id), at: Enum.min(times, DateTime)}
      end)
      |> Enum.sort_by(& &1.at, DateTime)

    active_ids = MapSet.new(first_seen, & &1.principal.id)

    # Members with no request in the window: the people still to onboard.
    not_onboarded =
      placed
      |> Enum.reject(fn {id, _row} -> MapSet.member?(active_ids, id) end)
      |> Enum.map(&elem(&1, 1))
      |> Enum.sort_by(&{String.downcase(&1.principal.display_name || ""), &1.principal.id})

    %{
      units: MapSet.size(units),
      members: MapSet.size(members),
      active: length(first_seen),
      not_onboarded: not_onboarded,
      roster_complete?:
        MapSet.size(units) > 0 and
          Enum.all?(units, &Map.fetch!(mapping.units, &1).roster_complete),
      first_seen: first_seen
    }
  end

  # `{principal_id, hour}` when the bucket's principal was in one of `units`
  # at that hour; nothing for the unattributed or the unplaced.
  defp placed_in(bucket, units, mapping) do
    with {:principal, id} <- Attribution.resolve(bucket.value, mapping),
         %Unit{id: unit_id} <- Attribution.unit_at(mapping, id, bucket.bucket_start),
         true <- MapSet.member?(units, unit_id) do
      [{id, bucket.bucket_start}]
    else
      _outside -> []
    end
  end

  @doc """
  The denominators for a scope — labels cover N of its M turns, summaries N
  of its M conversations — `Insights.org_coverage/1` under the filter.
  """
  @spec coverage(Filter.t(), opts :: keyword()) :: Insights.org_coverage()
  def coverage(%Filter{} = filter, _opts \\ []), do: Insights.org_coverage(filter: filter)

  ## Debt and opportunity

  @typedoc """
  `Ixway.Intel.InferenceDebt.report/1` cut to a scope: `available?` is
  whether any turn fell in the scope at all — without one there is nothing
  to claim and the page says so rather than showing zero.
  """
  @type debt :: %{
          available?: boolean(),
          from: DateTime.t() | nil,
          to: DateTime.t(),
          turns_examined: non_neg_integer(),
          min_occurrences: pos_integer(),
          recommendations: [map()],
          harness: [map()]
        }

  @doc """
  Recurring-work recommendations whose opening requests fall in the
  filter's scope and window — the report's own `:filter` narrows member
  turns by person, unit, key, model and backend (`Ixway.Query.Bindings`
  `:debt`), so a recurring task is counted for a person only through the
  turns that person's requests opened. Repriced and evidence-gated exactly
  as `/inference-debt` shows it (ADR-0042): withheld downgrades stay
  withheld with their reason, and unpriced spend stays `nil`. `opts` pass
  through to the report (`:min_occurrences`, `:downgrade_rules`).
  """
  @spec debt(Filter.t(), opts :: keyword()) :: debt()
  def debt(%Filter{} = filter, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    {from, to} = Filter.time_bounds(filter, now)

    report =
      InferenceDebt.report(
        Keyword.merge([from: from, to: to || now, filter: filter], Keyword.delete(opts, :now))
      )

    Map.put(report, :available?, report.turns_examined > 0)
  end

  ## Period over period

  @typedoc """
  One figure against the same figure over the previous window of the same
  length: `change` is `(current - previous) / previous`, `nil` when either
  side is unknown or the previous is zero (a rise from nothing is "new",
  not infinity).
  """
  @type delta :: %{
          current: Decimal.t() | non_neg_integer() | nil,
          previous: Decimal.t() | non_neg_integer() | nil,
          change: float() | nil
        }

  @type deltas :: %{
          previous: Filter.t(),
          spend: delta(),
          requests: delta(),
          sessions: delta(),
          outputs: delta(),
          waste: delta(),
          saved: delta(),
          unpriced: delta()
        }

  @doc """
  The filter over the window immediately before its own, of the same
  length: `[from - (to - from), from)`. A relative window (`week`) is
  anchored at `now` the way `Filter.time_bounds/2` anchors it; an unbounded
  window (`all`, or no time range) has no previous, so `nil`.
  """
  @spec previous_window(Filter.t(), now :: DateTime.t()) :: Filter.t() | nil
  def previous_window(%Filter{} = filter, now \\ DateTime.utc_now()) do
    case Filter.time_bounds(filter, now) do
      {nil, _to} ->
        nil

      {from, to} ->
        length = DateTime.diff(to || now, from, :second)

        %{
          filter
          | time_range: %{window: nil, from: DateTime.add(from, -length, :second), to: from}
        }
    end
  end

  @doc """
  The Workforce tiles' deltas: the scope's spend, requests, conversational
  sessions, outputs and priced waste over the previous window, read through the same
  readers the page reads the current window with (`spend/2`, `sessions/2`,
  `products/2`, `waste/2`), against the current figures the caller already
  holds. `nil` when the window has no previous.

  `saved` is the scope's saving against the declared baseline
  (`total.saving_usd`, nil when no request carried one) and `unpriced` its
  count of requests without a price, each against the previous window's.
  A caller that passes neither gets them against `nil` (no change). The
  page compares money only when `unpriced` is zero on both sides, the rule
  `IxwayWeb.Me.Shared.period_delta/3` applies.
  """
  @spec deltas(
          Filter.t(),
          current :: %{
            optional(:saved) => Decimal.t() | nil,
            optional(:unpriced) => non_neg_integer() | nil,
            spend: Decimal.t() | nil,
            requests: non_neg_integer() | nil,
            sessions: non_neg_integer(),
            outputs: non_neg_integer(),
            waste: Decimal.t() | nil
          },
          opts :: [mapping: Mapping.t(), now: DateTime.t()]
        ) :: deltas() | nil
  def deltas(%Filter{} = filter, current, opts \\ []) do
    case previous_window(filter, Keyword.get(opts, :now, DateTime.utc_now())) do
      nil ->
        nil

      previous ->
        mapping = Keyword.get_lazy(opts, :mapping, &Attribution.global_mapping/0)
        level = spend(previous, mapping: mapping)
        sessions = Insights.archetype_spend(filter: previous)

        %{
          previous: previous,
          spend: delta(current.spend, level.total.cost_usd),
          requests: delta(Map.get(current, :requests), level.total.requests),
          sessions: delta(current.sessions, Enum.sum_by(sessions, & &1.sessions)),
          outputs: delta(current.outputs, Enum.sum_by(output_counts(previous), & &1.count)),
          waste: delta(current.waste, waste(previous).total_usd),
          saved: delta(Map.get(current, :saved), level.total.saving_usd),
          unpriced: delta(Map.get(current, :unpriced), level.total.unpriced)
        }
    end
  end

  @doc """
  One figure against its previous-window value: both, and the fractional
  change between them — `nil` when either side is unknown or the previous is
  zero, so a comparison is never made against an invented figure.
  """
  @spec delta(current :: term(), previous :: term()) :: delta()
  def delta(current, previous),
    do: %{current: current, previous: previous, change: change(current, previous)}

  defp change(nil, _previous), do: nil
  defp change(_current, nil), do: nil
  defp change(_current, 0), do: nil

  defp change(current, previous) when is_integer(current) and is_integer(previous),
    do: (current - previous) / previous

  defp change(%Decimal{} = current, %Decimal{} = previous) do
    if Decimal.equal?(previous, 0),
      do: nil,
      else: current |> Decimal.sub(previous) |> Decimal.div(previous) |> Decimal.to_float()
  end

  ## Roster — the admin read

  @doc "Every principal with its current unit and valid identities, for administration."
  @spec roster(project_id :: Ecto.UUID.t()) :: [
          %{principal: Principal.t(), unit: Unit.t() | nil, identities: [PrincipalIdentity.t()]}
        ]
  def roster(project_id \\ Project.default_id()) do
    mapping = Attribution.mapping(project_id: project_id)
    now = DateTime.utc_now()

    identities =
      Repo.all(
        from i in PrincipalIdentity,
          where: is_nil(i.valid_until),
          order_by: [i.kind, i.value]
      )
      |> Enum.group_by(& &1.principal_id)

    mapping.principals
    |> Map.values()
    |> Enum.sort_by(&{&1.status != "active", String.downcase(&1.display_name)})
    |> Enum.map(fn principal ->
      %{
        principal: principal,
        unit: Attribution.unit_at(mapping, principal.id, now),
        identities: Map.get(identities, principal.id, [])
      }
    end)
  end

  @doc """
  Identity composites that resolve to nobody, from a list of identity
  slices — the Spend page's *unclaimed identities*, each split into the
  claims an operator can bind.
  """
  @spec unclaimed(slices :: [map()], Mapping.t()) :: [Attribution.identity()]
  def unclaimed(slices, %Mapping{} = mapping) do
    slices
    |> Enum.map(& &1.value)
    |> Enum.reject(&(is_nil(&1) or &1 == Spend.blank_identity()))
    |> Enum.filter(&(Attribution.resolve(&1, mapping) == :unattributed))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(&Map.put(Attribution.parse_identity(&1), :value, &1))
  end

  @doc """
  Identities the ledger has seen in a window that no principal claims, with
  request count and spend, ordered by spend (unpriced last).

  One row per `(kind, value)`: the asserted user or account uuid that has no
  claim (a shared key's principal does not count as claiming the person using
  it), else an application or key with no principal. A composite carrying both
  an unclaimed asserted user and account is counted once, under the user, so
  rows sum to at most the window total.

  Reads: `spend_rollups` identity buckets since `opts[:from]` (default seven
  days; the `(dimension, bucket_start)` range scan `Spend.buckets/2` already
  serves `/workforce` with) plus one `Org.mapping`; grouping happens in memory
  over distinct identities, which grow with the roster, not traffic. Nothing
  touches the raw ledger.

  Each row also carries `last_seen`, the start of the latest hour it was
  seen in.

  Options: `:from`, `:limit`, `:mapping` (a preloaded `Attribution.mapping/1` or
  `Attribution.global_mapping/0`), `:buckets` (the identity buckets since `:from`, when
  the caller has already read them).
  """
  @spec unclaimed_identities(opts :: keyword()) :: [map()]
  def unclaimed_identities(opts \\ []) do
    from = Keyword.get_lazy(opts, :from, fn -> DateTime.add(DateTime.utc_now(), -7, :day) end)
    mapping = Keyword.get_lazy(opts, :mapping, &Attribution.global_mapping/0)
    buckets = Keyword.get_lazy(opts, :buckets, fn -> Spend.buckets(:identity, from) end)

    rows =
      buckets
      |> Enum.reject(&(is_nil(&1.value) or &1.value == Spend.blank_identity()))
      |> Enum.flat_map(fn bucket ->
        identity = Attribution.parse_identity(bucket.value)

        case Attribution.unclaimed_claim(identity, mapping) do
          nil -> []
          {kind, value} -> [{{kind, value, identity[:project_id]}, bucket}]
        end
      end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.map(fn {{kind, value, project_id}, buckets} ->
        totals = sum_rows(buckets)

        %{
          kind: kind,
          value: value,
          project_id: project_id,
          totals: totals,
          requests: totals.requests,
          cost_usd: totals.cost_usd,
          last_seen: buckets |> Enum.map(& &1.bucket_start) |> Enum.max(DateTime, fn -> nil end)
        }
      end)
      |> Enum.sort_by(&{-cost_sort(&1.cost_usd), -&1.requests, &1.kind, &1.value})

    if opts[:limit], do: Enum.take(rows, opts[:limit]), else: rows
  end
end
