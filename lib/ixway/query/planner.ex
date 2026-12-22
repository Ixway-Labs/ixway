defmodule Ixway.Query.Planner do
  @moduledoc """
  A `%Spec{}` and a `%Scope{}` to an `Ecto.Query` over one `ixq_*` view
  (ADR-0068).

  The compiler of the query surface, and the only place a spec becomes SQL.
  Every field resolves through `Ixway.Query.Model` to a view column; the
  `where` is `Ixway.Query.Filter.Ecto.apply/4` over a bindings map built
  from the view, so the dashboards and the explorer share one filter
  compiler; every aggregation is a fragment this module owns with the column
  bound as a parameter. No user string reaches a fragment template — the
  spec is atoms and typed values by the time it arrives, and the property
  test in `Ixway.Query.PlannerPropertyTest` holds the SQL to that.

  ## What the planner adds that the spec did not say

  - **The scope's predicate, first and unconditionally.** A scope with a
    project list becomes `project_id in ^projects` on every entity that
    carries one; the universal scope passes through the same function. A
    result row without this clause cannot exist.
  - **A time bound on ledger-grain entities.** `requests` and `sessions`
    default to the last week when the spec says nothing and refuse `all`;
    every entity's window is capped at `query.max_window_days`.
  - **The spend partition.** `spend` rollups are a complete partition per
    dimension, so summing across partitions counts spend four times. The
    planner pins `dimension` from the fields the spec uses (`key` or
    `project` → key, `user`, `model`, `backend`), refuses two, and
    defaults to `model`.
  - **The unpriced count beside summed money.** SQL's `sum` skips a null,
    and a null `cost_usd` is an unpriced request, so `sum cost_usd` alone is
    a total quietly smaller than the spend it names — the silent-zero failure in
    aggregate. Any aggregate of a measure that declares how its unpriced
    rows are counted (`Ixway.Query.Model.Surface.Measure`'s `unpriced`:
    `cost_usd`, `saving_usd` and `baseline_cost_usd` on `requests`,
    `request_cost_usd` on `turns`, `cost_usd` on `spend`) gets one more
    column, `unpriced_<measure>`: the rows in the group that aggregate
    left out. It is additive — appended after the spec's own columns, so
    their names, order and default ordering are untouched — and the
    presenter does not count it toward a chart shape. A spec that already
    names a column `unpriced_<measure>` keeps its own.
  - **Caps.** `limit` is `min(spec.limit, query.row_cap)`, default 1,000,
    fetched plus one so the executor can say `truncated` rather than guess
    — `capped` records whether that limit is a cap (no limit asked, or one
    over the cap) or the reader's own, which the executor reports as
    `more`, not `truncated`;
    an `auto` grain picks the coarsest of minute/hour/day/week/month that
    yields ≤ 200 buckets, and any grain over 10,000 buckets is refused
    before execution.
  - **Content policy.** With `query.prose_visible` off, prose-typed fields
    (`Disclosure.prose_typed?/1`, the ones `Query.describe/1` hides) are neither
    selected, grouped, filtered nor ordered by, and the spec is told so.
  - **The individual-level gate (ADR-0066).** Given a `gate:` — an
    `Ixway.Org.Gate` — a spec that names `principal` (as a group key, a
    filter, a joined field, or the `principals` entity) is a problem with a
    path when the level is off; under a floor above one a `principal`
    filter and the `principals` lookup are problems too (a person row by
    another route), while `group_by principal` plans and the presenter
    suppresses its rows with a count. With the level off an ungrouped row
    carries no `principal` column; with narratives off a spec that names a
    person selects no prose, and a note says so. The org-unit floor is the
    presenter's, because it needs member counts the planner does not read.
  - **Joins.** A dotted field (`session.user` on `turns`) adds one
    `LEFT JOIN` to the target view, named by the join, on the two columns
    the model's `via` names — and, under a project-scoped caller, the
    scope predicate on the joined side too. Only `:one` joins are written;
    the spec parser refuses the others.
  """

  import Ecto.Query

  alias Ecto.Adapters.SQL
  alias Ixway.Org.Gate
  alias Ixway.Query.{Bindings, Disclosure, Filter, Honesty, Model, Problem, Roster, Scope, Spec}
  alias Ixway.Query.Model.Surface
  alias Ixway.QueryRepo

  defmodule Plan do
    @moduledoc "A planned query: the Ecto query and what its columns mean. See `Ixway.Query.Planner`."

    @typedoc """
    One result column. `coverage` is present only on the planner's own
    `unpriced_<measure>` count and names the aggregate column it sits beside.
    """
    @type column :: %{
            required(:name) => String.t(),
            required(:kind) => :dimension | :time | :measure,
            required(:type) => atom(),
            required(:unit) => atom() | nil,
            required(:field) => atom() | nil,
            optional(:coverage) => String.t()
          }

    @type t :: %__MODULE__{
            spec: Spec.t(),
            scope: Scope.t(),
            query: Ecto.Query.t(),
            view: String.t(),
            columns: [column()],
            limit: pos_integer(),
            capped: boolean(),
            grouped: boolean(),
            time_bounds: {DateTime.t() | nil, DateTime.t() | nil},
            grain: atom() | nil,
            histogram: boolean(),
            notes: [String.t()]
          }

    @enforce_keys [:spec, :scope, :query, :view, :columns, :limit, :grouped, :time_bounds]
    defstruct [
      :spec,
      :scope,
      :query,
      :view,
      :columns,
      :limit,
      :grouped,
      :time_bounds,
      capped: true,
      grain: nil,
      histogram: false,
      notes: []
    ]
  end

  # The typed schema over each view; a runtime reference, so a schema
  # change never recompiles the planner.
  @schemas %{
    requests: Ixway.Query.View.Requests,
    sessions: Ixway.Query.View.Sessions,
    spend: Ixway.Query.View.Spend,
    keys: Ixway.Query.View.Keys,
    projects: Ixway.Query.View.Projects,
    turns: Ixway.Query.View.Turns,
    agents: Ixway.Query.View.Agents,
    tool_calls: Ixway.Query.View.ToolCalls,
    attributions: Ixway.Query.View.Attributions,
    work_products: Ixway.Query.View.WorkProducts,
    outputs: Ixway.Query.View.Outputs,
    principals: Ixway.Query.View.Principals,
    org_units: Ixway.Query.View.OrgUnits,
    runs: Ixway.Query.View.Runs,
    spans: Ixway.Query.View.Spans,
    outcomes: Ixway.Query.View.Outcomes,
    artifacts: Ixway.Query.View.Artifacts,
    feedback: Ixway.Query.View.Feedback,
    prices: Ixway.Query.View.Prices
  }

  @default_limit 1_000
  @default_bins 20
  @auto_target_buckets 200
  @max_buckets 10_000
  @grain_seconds %{minute: 60, hour: 3_600, day: 86_400, week: 604_800, month: 2_592_000}
  @spend_partition %{key: "key", project: "key", user: "user", model: "model", backend: "backend"}

  @type opt ::
          {:now, DateTime.t()}
          | {:max_window_days, pos_integer()}
          | {:rollup_max_window_days, pos_integer()}
          | {:row_cap, pos_integer()}
          | {:prose_visible, boolean()}
          | {:gate, Gate.t()}

  defp check_time_field(%Spec{time_field: nil}), do: :ok

  defp check_time_field(%Spec{from: entity, time_field: name}) do
    case Model.field(entity, name) do
      %{type: :timestamp} ->
        if Map.has_key?(Model.view(entity).columns, name),
          do: :ok,
          else: {:error, [Problem.new("time_field", "not a published timestamp")]}

      _ ->
        {:error, [Problem.new("time_field", "not a published timestamp")]}
    end
  end

  @doc """
  The plan for a spec under a scope, or the problems that stop it.

  Options carry the settings so the planner stays pure: `now` (anchors a
  relative window), `max_window_days`, `row_cap`, `prose_visible`, and
  `gate` (the individual-level gate; the permissive default when absent).
  """
  @spec plan(spec :: Spec.t(), scope :: Scope.t(), opts :: [opt()]) ::
          {:ok, Plan.t()} | {:error, [Problem.t()]}
  def plan(%Spec{} = spec, %Scope{} = scope, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    view = Model.view(spec.from)

    view =
      if spec.time_field, do: %{view | time: Map.get(view.columns, spec.time_field)}, else: view

    gate = Keyword.get(opts, :gate, %Gate{})
    names_person? = names_person?(spec)

    with :ok <- check_time_field(spec),
         :ok <- Honesty.check(spec),
         :ok <- Disclosure.check(spec, scope),
         :ok <- check_fields(spec, view),
         :ok <- check_prose(spec, Keyword.get(opts, :prose_visible, true)),
         :ok <- check_gate(spec, gate, names_person?),
         {:ok, filter, notes} <-
           time_range(spec, view, now, window_cap(spec, opts)),
         {:ok, filter} <- spend_partition(spec, filter),
         :ok <- check_spend_scope(spec, filter, scope),
         {:ok, grain} <- resolve_grain(spec, filter, view, now) do
      bounds = Filter.time_bounds(filter, now)
      limit = min(spec.limit || @default_limit, Keyword.get(opts, :row_cap, 10_000))
      grouped = grouped?(spec)
      policy = disclosure_policy(scope, gate, names_person?, opts)
      {columns, selects} = select_columns(spec, view, grain, policy)
      notes = plan_notes(notes, policy, grouped)
      joins = joins_used(spec, filter)
      histogram? = histogram?(spec)

      base =
        from(r in Map.fetch!(@schemas, spec.from), as: :row)
        |> scope_predicate(scope, view)
        |> owner_predicate(scope, view)
        |> traverse(joins, view, scope)
        |> Filter.Ecto.apply(filter, bindings(view, joins), now)

      {columns, query} =
        if histogram?,
          do: histogram(base, spec, limit),
          else: {columns, compile(base, spec, view, grain, columns, selects, limit)}

      query = if spec.offset, do: offset(query, ^spec.offset), else: query

      {:ok,
       %Plan{
         spec: %{spec | filter: filter},
         scope: scope,
         query: query,
         view: view.name,
         columns: columns,
         limit: limit,
         capped: capped?(spec, limit),
         grouped: grouped,
         time_bounds: bounds,
         grain: grain,
         histogram: histogram?,
         notes: notes
       }}
    end
  end

  defp grouped?(spec), do: spec.group_by != [] or spec.aggregate != []
  defp capped?(spec, limit), do: is_nil(spec.limit) or spec.limit > limit

  defp disclosure_policy(scope, gate, names_person?, opts) do
    prose_visible = Keyword.get(opts, :prose_visible, true) and scope.content
    withheld? = prose_visible and names_person? and not gate.narratives

    %{
      prose: prose_visible and not withheld?,
      principal: gate.individual_level and scope.people,
      withheld: withheld?
    }
  end

  defp plan_notes(notes, policy, grouped),
    do: withheld_note(notes, policy.withheld and not grouped)

  ## Histogram — the measure's distribution, not its aggregate.

  # A histogram is one aggregate over a column-backed measure and no group
  # key; anything else keeps the ordinary plan and the presenter says why
  # it is shown as a table.
  defp histogram?(%Spec{shape: :histogram, group_by: [], aggregate: [%{measure: m}]} = spec)
       when not is_nil(m) do
    match?(%{column: c} when not is_nil(c), Model.measure(spec.from, m))
  end

  defp histogram?(_spec), do: false

  # `width_bucket` over the measure's own min and max, cut into `bins`
  # equal widths; the top value lands in the last bin rather than a bin
  # past it, and a range of one value is widened by one so the function
  # has a range at all. Nulls are not a value and are left out.
  defp histogram(base, %Spec{aggregate: [%{measure: measure}]} = spec, limit) do
    %{column: column, unit: unit} = Model.measure(spec.from, measure)
    bins = spec.bins || @default_bins

    values =
      base
      |> where([row: r], not is_nil(field(r, ^column)))
      |> select([row: r], %{v: field(r, ^column)})

    bounds =
      from(b in subquery(values),
        select: %{
          lo: fragment("min(?)::float8", b.v),
          hi:
            fragment(
              "CASE WHEN max(?) = min(?) THEN max(?) + 1 ELSE max(?) END::float8",
              b.v,
              b.v,
              b.v,
              b.v
            )
        }
      )

    # The bucket is computed once, in a subquery, so the outer GROUP BY is
    # over plain columns: a bound parameter inside a grouped expression is
    # numbered differently in SELECT and GROUP BY and Postgres would not
    # recognise them as the same expression.
    buckets =
      from(v in subquery(values),
        cross_join: b in subquery(bounds),
        select: %{
          bin:
            fragment("LEAST(width_bucket(?::float8, ?, ?, ?), ?)", v.v, b.lo, b.hi, ^bins, ^bins),
          lo: b.lo,
          hi: b.hi
        }
      )

    query =
      from(x in subquery(buckets),
        group_by: [x.bin, x.lo, x.hi],
        order_by: [asc_nulls_last: x.bin],
        select: %{
          "bin" => x.bin,
          "from" => fragment("? + (? - ?) * (? - 1) / ?", x.lo, x.hi, x.lo, x.bin, ^bins),
          "to" => fragment("? + (? - ?) * ? / ?", x.lo, x.hi, x.lo, x.bin, ^bins),
          "count" => count()
        },
        limit: ^(limit + 1)
      )

    columns = [
      %{name: "bin", kind: :dimension, type: :integer, unit: nil, field: nil},
      %{name: "from", kind: :dimension, type: :float, unit: unit, field: nil},
      %{name: "to", kind: :dimension, type: :float, unit: unit, field: nil},
      %{name: "count", kind: :measure, type: :integer, unit: :count, field: nil}
    ]

    {columns, query}
  end

  defp compile(base, spec, view, grain, columns, selects, limit) do
    base
    |> group(spec, view, grain)
    |> select(^selects)
    |> order(spec, view, columns, selects)
    |> limit(^(limit + 1))
  end

  defp withheld_note(notes, true),
    do: notes ++ ["prose withheld beside a named person: " <> Gate.prose_withheld_reason()]

  defp withheld_note(notes, false), do: notes

  @doc "The SQL and parameters a plan runs, for the property test and the explorer's SQL view."
  @spec to_sql(plan :: Plan.t()) :: {String.t(), [term()]}
  def to_sql(%Plan{query: query}), do: SQL.to_sql(:all, QueryRepo, query)

  ## Scope — first, always.

  defp scope_predicate(query, %Scope{projects: :all}, _view), do: query

  defp scope_predicate(query, %Scope{projects: projects}, %{project_column: column})
       when is_list(projects) and not is_nil(column),
       do: where(query, [row: r], field(r, ^column) in ^projects)

  # An entity with no project column under a project-scoped caller: a
  # project list cannot admit an organization-wide row, so only the caller's
  # role can (`Scope`'s `org_entities`: the price table to whoever opens
  # Settings › Model Pricing). Anyone else reads nothing.
  defp scope_predicate(query, %Scope{projects: projects} = scope, %{entity: entity})
       when is_list(projects) do
    if entity in scope.org_entities, do: query, else: where(query, false)
  end

  defp owner_predicate(query, %Scope{self_owner: nil}, _view), do: query

  defp owner_predicate(query, %Scope{self_owner: owner, aggregate_projects: projects}, %{
         entity: :requests
       }) do
    where(
      query,
      [row: r],
      r.project_id in ^projects or
        fragment(
          "EXISTS (SELECT 1 FROM gateway_requests ar JOIN virtual_keys ak ON ak.id = ar.virtual_key_id WHERE ar.id = ? AND ak.owner_user_id = ?::uuid AND ak.custody_kind = 'personal')",
          r.id,
          type(^owner, :binary_id)
        )
    )
  end

  defp owner_predicate(query, %Scope{self_owner: owner, aggregate_projects: projects}, %{
         entity: :keys
       }) do
    where(
      query,
      [row: r],
      r.project_id in ^projects or
        fragment(
          "EXISTS (SELECT 1 FROM virtual_keys ak WHERE ak.id = ? AND ak.owner_user_id = ?::uuid AND ak.custody_kind = 'personal')",
          r.id,
          type(^owner, :binary_id)
        )
    )
  end

  # Derived trees and rollups have no verified immutable personal occurrence
  # boundary. They never become self-readable through asserted attribution.
  defp owner_predicate(query, %Scope{aggregate_projects: projects}, %{project_column: column})
       when not is_nil(column), do: where(query, [row: r], field(r, ^column) in ^projects)

  defp owner_predicate(query, %Scope{}, _view), do: where(query, false)

  ## Fields the surface has no column for

  # `Ixway.Query.Filter.parse/2` accepts every model field, including the
  # ones only the dashboards can bind (a session's per-request `model`,
  # spend's `principal`); `Filter.Ecto.apply/4` would raise on one.
  defp check_fields(%Spec{from: entity, filter: filter}, view) do
    queryable = entity |> Model.queryable_fields() |> MapSet.new(& &1.name)

    case Enum.reject(Filter.fields(filter), &MapSet.member?(queryable, &1)) do
      [] ->
        :ok

      fields ->
        {:error,
         [
           Problem.new(
             "where",
             "not available to queries on #{view.entity}: " <> Enum.join(fields, ", ")
           )
         ]}
    end
  end

  ## The individual-level gate

  # Whether the spec names a person: `principal` as a group key or a
  # filter, its joined form, or the roster entity itself.
  defp names_person?(%Spec{from: :principals}), do: true

  defp names_person?(%Spec{} = spec),
    do: Enum.any?(Roster.org_fields(spec), &match?({:principal, _field}, &1))

  defp check_gate(_spec, _gate, false), do: :ok

  defp check_gate(%Spec{} = spec, %Gate{} = gate, true) do
    case Gate.person_refusal(gate) do
      nil ->
        :ok

      :individual_level_off ->
        {:error,
         [Problem.new(person_path(spec), "principal is refused: individual level is off")]}

      {:floor, floor} ->
        # A group key's rows are suppressed by the presenter, with a count;
        # a filter or the roster is a person row by another route.
        if spec.from == :principals or names_person_in_filter?(spec),
          do:
            {:error,
             [
               Problem.new(
                 person_path(spec),
                 "principal is withheld under the floor of #{floor} (insights.min_group_size)"
               )
             ]},
          else: :ok
    end
  end

  defp names_person_in_filter?(%Spec{filter: filter}),
    do: filter |> Filter.fields() |> Roster.names?(:principal)

  defp person_path(%Spec{from: :principals}), do: "from"

  defp person_path(%Spec{} = spec) do
    if names_person_in_filter?(spec), do: "where", else: "group_by"
  end

  ## Prose policy

  defp check_prose(_spec, true), do: :ok

  # The setting hides prose-typed fields and nothing else (the same predicate
  # `Query.describe/1` applies, `Disclosure.prose_typed?/1`), over every place a
  # spec reads a field: filter, group key and a raw-row order. A grouped read of
  # a prose field would otherwise return its distinct values as group keys.
  defp check_prose(%Spec{from: entity} = spec, false) do
    hidden =
      spec
      |> Disclosure.fields()
      |> Enum.uniq()
      |> Enum.filter(&hidden_content?(entity, &1))

    case hidden do
      [] ->
        :ok

      fields ->
        path =
          if Enum.any?(Filter.fields(spec.filter), &(&1 in hidden)), do: "where", else: "group_by"

        {:error,
         [Problem.new(path, "prose fields are hidden by policy: " <> Enum.join(fields, ", "))]}
    end
  end

  defp hidden_content?(entity, name), do: Disclosure.prose_typed?(Model.field(entity, name))

  ## Time

  # The window cap. Raw-row entities scan the ledger, so `query.max_window_days`
  # (90) bounds them. A spec every measure of which is read from a rollup
  # (`spend_rollups`: hour-grain rows) costs the same at 400 days as at 90, so
  # it may span a year and a quarter: enough for a year-over-year read.
  # Raising the operator's own setting above 400 raises both.
  # The cap a spec met is named in the problem.
  @rollup_max_window_days 400
  defp window_cap(%Spec{from: entity}, opts) do
    raw = Keyword.get(opts, :max_window_days, 90)

    if Surface.rollup_served?(entity),
      do: max(raw, Keyword.get(opts, :rollup_max_window_days, @rollup_max_window_days)),
      else: raw
  end

  @doc "The window cap for rollup-served entities, in days, for `describe/0`."
  @spec rollup_max_window_days() :: pos_integer()
  def rollup_max_window_days, do: @rollup_max_window_days

  defp time_range(%Spec{filter: filter, from: entity}, view, now, max_days) do
    {filter, notes} = default_range(filter, view)

    case check_bounds(Filter.time_bounds(filter, now), view, now, max_days) do
      :ok -> {:ok, filter, notes}
      {:error, message} -> {:error, [Problem.new("time_range", cap_hint(message, entity))]}
    end
  end

  defp cap_hint(message, entity) do
    if entity != :spend and message =~ "wider than",
      do:
        message <>
          " (#{@rollup_max_window_days} days is allowed only for spend, which is read from rollups)",
      else: message
  end

  defp default_range(%Filter{time_range: nil} = filter, %{ledger_grain: true}) do
    {%{filter | time_range: %{window: :week, from: nil, to: nil}},
     ["no time range given; defaulted to the last week"]}
  end

  defp default_range(filter, _view), do: {filter, []}

  defp check_bounds({nil, _to}, %{ledger_grain: true} = view, _now, _max),
    do: {:error, "#{view.entity} needs a bounded time range; all is not one"}

  defp check_bounds({nil, _to}, _view, _now, _max), do: :ok

  defp check_bounds({from, to}, _view, now, max_days) do
    cond do
      DateTime.diff(to || now, from, :day) > max_days ->
        {:error,
         "this window is wider than the #{max_days}-day maximum a query may cover; " <>
           "choose #{max_days} days or less, or run consecutive ranges and add them up"}

      not is_nil(to) and DateTime.compare(from, to) != :lt ->
        {:error, "from must be before to"}

      true ->
        :ok
    end
  end

  ## Spend partition

  defp spend_partition(%Spec{from: :spend} = spec, filter) do
    if :dimension in Filter.fields(filter) do
      {:ok, filter}
    else
      used = for f <- group_fields(spec) ++ Filter.fields(filter), p = @spend_partition[f], do: p

      case Enum.uniq(used) do
        [] ->
          {:ok, Filter.put(filter, {:dimension, :eq, "model"})}

        [one] ->
          {:ok, Filter.put(filter, {:dimension, :eq, one})}

        many ->
          {:error,
           [
             Problem.new(
               "group_by",
               "spend is partitioned by one dimension; this query names " <>
                 Enum.join(many, " and ")
             )
           ]}
      end
    end
  end

  defp spend_partition(_spec, filter), do: {:ok, filter}

  # Model/user/backend rollups combine projects and have no occurrence proof.
  # Returning an empty project-filtered population would falsely describe
  # unavailable historical data as no spend. Request-grain queries remain
  # available for every supported grouping inside their retained time window.
  defp check_spend_scope(%Spec{from: :spend}, filter, %Scope{projects: projects})
       when is_list(projects) do
    if key_partition?(filter.where),
      do: :ok,
      else:
        {:error,
         [
           Problem.new(
             "from",
             "Project-scoped spend rollups require the key partition. " <>
               "Use requests for spend by model, backend or person; historical combined rollups cannot prove project ownership."
           )
         ]}
  end

  defp check_spend_scope(_spec, _filter, _scope), do: :ok

  defp key_partition?({:dimension, :eq, "key"}), do: true
  defp key_partition?({:dimension, :in, ["key"]}), do: true
  defp key_partition?({:and, nodes}), do: Enum.any?(nodes, &key_partition?/1)
  defp key_partition?({:or, nodes}), do: nodes != [] and Enum.all?(nodes, &key_partition?/1)
  defp key_partition?(_node), do: false

  defp group_fields(%Spec{group_by: keys}), do: for(f when is_atom(f) <- keys, do: f)

  ## Grain

  defp resolve_grain(%Spec{group_by: keys}, filter, view, now) do
    case Enum.find(keys, &match?({:time, _}, &1)) do
      nil ->
        {:ok, nil}

      {:time, grain} ->
        span = span_seconds(filter, view, now)
        grain = if grain == :auto, do: auto_grain(span), else: grain

        if span && div(span, @grain_seconds[grain]) > @max_buckets,
          do:
            {:error,
             [
               Problem.new(
                 "group_by",
                 "#{grain} buckets over this window exceed #{@max_buckets}; use a coarser grain"
               )
             ]},
          else: {:ok, grain}
    end
  end

  defp span_seconds(filter, _view, now) do
    case Filter.time_bounds(filter, now) do
      {nil, _to} -> nil
      {from, to} -> DateTime.diff(to || now, from, :second)
    end
  end

  defp auto_grain(nil), do: :day

  defp auto_grain(span) do
    Enum.find([:minute, :hour, :day, :week], :month, fn grain ->
      div(span, @grain_seconds[grain]) <= @auto_target_buckets
    end)
  end

  ## Joins — one LEFT JOIN per traversable join a dotted field names.

  defp joins_used(%Spec{from: entity} = spec, filter) do
    (group_fields(spec) ++ Filter.fields(filter))
    |> Enum.map(&Model.join_of(entity, &1))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq_by(& &1.name)
  end

  defp traverse(query, joins, view, scope) do
    Enum.reduce(joins, query, fn join, q ->
      target = Model.view(join.to)
      {from_field, to_field} = join.via
      from_column = Map.fetch!(view.columns, from_field)
      to_column = Map.fetch!(target.columns, to_field)
      name = join.name

      on =
        dynamic(
          [{:row, r}, {^name, j}],
          field(r, ^from_column) == field(j, ^to_column)
        )

      on =
        case {scope, target.project_column} do
          {%Scope{projects: projects}, column} when is_list(projects) and not is_nil(column) ->
            dynamic([{^name, j}], ^on and field(j, ^column) in ^projects)

          _universal_or_unscoped ->
            on
        end

      join(q, :left, [row: _r], j in ^Map.fetch!(@schemas, join.to), as: ^name, on: ^on)
    end)
  end

  ## Bindings — the view as a dashboard, for the shared filter compiler.

  # The dotted binding names are the model's join names and columns —
  # the same finite set `Ixway.Query.Model.queryable_fields/1` builds.
  # sobelow_skip ["DOS.BinToAtom"]
  defp bindings(view, joins) do
    own = Map.new(view.columns, fn {field, column} -> {field, {:row, column}} end)

    joined =
      for join <- joins,
          {field, column} <- Model.view(join.to).columns,
          into: %{},
          do: {:"#{join.name}.#{field}", {join.name, column}}

    %Bindings{
      name: view.entity,
      entity: view.entity,
      time: {:row, view.time},
      fields: Map.merge(own, joined)
    }
  end

  # Where a field's column lives: the root view, or a joined one.
  defp binding_of(entity, view, name) do
    case Model.join_of(entity, name) do
      nil ->
        {:row, Map.fetch!(view.columns, name)}

      join ->
        [_join, field] = name |> Atom.to_string() |> String.split(".", parts: 2)
        {join.name, Map.fetch!(Model.view(join.to).columns, String.to_existing_atom(field))}
    end
  end

  ## Select and group

  defp select_columns(%Spec{group_by: [], aggregate: []} = spec, view, _grain, policy) do
    fields =
      spec.from
      |> Model.fields()
      |> Enum.filter(&Map.has_key?(view.columns, &1.name))
      |> Enum.reject(
        &((Disclosure.content_field?(&1) and not policy.prose) or
            (&1.name == :principal and not policy.principal))
      )

    # A measure that is also a field (a session's `request_count`) is one
    # column, not two: a repeated name collides in every consumer keyed by it.
    field_names = MapSet.new(fields, & &1.name)

    measures =
      spec.from
      |> Model.measures()
      |> Enum.reject(
        &((is_nil(&1.column) and is_nil(&1.expr)) or &1.name in field_names or &1.derived)
      )

    columns =
      Enum.map(
        fields,
        &%{
          name: Atom.to_string(&1.name),
          kind: :dimension,
          type: &1.type,
          unit: nil,
          field: &1.name
        }
      ) ++
        Enum.map(
          measures,
          &%{
            name: Atom.to_string(&1.name),
            kind: :measure,
            type: measure_type(&1),
            unit: &1.unit,
            field: nil
          }
        )

    selects =
      Map.new(fields, fn f -> {Atom.to_string(f.name), column_dynamic(view.columns[f.name])} end)
      |> Map.merge(Map.new(measures, fn m -> {Atom.to_string(m.name), value_dynamic(m)} end))

    {columns, selects}
  end

  defp select_columns(%Spec{} = spec, view, grain, _policy) do
    keys =
      Enum.map(spec.group_by, fn
        {:time, _} ->
          {%{name: "time", kind: :time, type: :timestamp, unit: nil, field: nil},
           time_dynamic(view.time, grain)}

        name ->
          field = Model.field(spec.from, name)
          {binding, column} = binding_of(spec.from, view, name)

          {%{
             name: Atom.to_string(name),
             kind: :dimension,
             type: field.type,
             unit: nil,
             field: name
           }, column_dynamic(binding, column)}
      end)

    aggs =
      Enum.map(spec.aggregate, fn %{agg: agg, measure: measure, as: as} ->
        m = measure && Model.measure(spec.from, measure)

        {%{name: as, kind: :measure, type: agg_type(agg, m), unit: agg_unit(agg, m), field: nil},
         agg_dynamic(agg, m)}
      end)

    all = keys ++ aggs ++ unpriced_columns(spec, aggs)
    {Enum.map(all, &elem(&1, 0)), Map.new(all, fn {c, d} -> {c.name, d} end)}
  end

  # One count per distinct measure that declares its unpriced rows, in the
  # order the spec first aggregates it; `coverage` names the column it
  # sits beside, which is how the presenter leaves it out of a chart.
  defp unpriced_columns(%Spec{from: entity, aggregate: aggregate}, aggs) do
    taken = MapSet.new(aggs, fn {column, _dynamic} -> column.name end)

    aggregate
    |> Enum.map(fn %{measure: measure, as: as} ->
      {measure && Model.measure(entity, measure), as}
    end)
    |> Enum.filter(fn {m, _as} -> match?(%{unpriced: how} when not is_nil(how), m) end)
    |> Enum.uniq_by(fn {m, _as} -> m.name end)
    |> Enum.map(fn {m, as} ->
      {%{
         name: "unpriced_#{m.name}",
         kind: :measure,
         type: :integer,
         unit: :count,
         field: nil,
         coverage: as
       }, unpriced_dynamic(m)}
    end)
    |> Enum.reject(fn {column, _dynamic} -> MapSet.member?(taken, column.name) end)
  end

  defp unpriced_dynamic(%{unpriced: :null, column: c}),
    do: dynamic([row: r], fragment("count(*) FILTER (WHERE ? IS NULL)", field(r, ^c)))

  defp unpriced_dynamic(%{unpriced: {:sum, c}}),
    do: dynamic([row: r], fragment("coalesce(sum(?), 0)::bigint", field(r, ^c)))

  defp group(query, %Spec{group_by: []}, _view, _grain), do: query

  defp group(query, %Spec{from: entity, group_by: keys}, view, grain) do
    dynamics =
      Enum.map(keys, fn
        {:time, _} ->
          time_dynamic(view.time, grain)

        name ->
          {binding, column} = binding_of(entity, view, name)
          column_dynamic(binding, column)
      end)

    group_by(query, ^dynamics)
  end

  defp column_dynamic(column), do: column_dynamic(:row, column)
  defp column_dynamic(binding, column), do: dynamic([{^binding, r}], field(r, ^column))

  # A measure's per-row value: its column, or the exact arithmetic over
  # columns its `expr` declares (`Ixway.Query.Model.Surface.Measure`). A
  # missing base stays NULL — `GREATEST` alone would turn it into 0.
  defp value_dynamic(%{column: c}) when not is_nil(c), do: column_dynamic(c)

  defp value_dynamic(%{expr: {:remainder, base, [a, b]}}),
    do:
      dynamic(
        [row: r],
        fragment(
          "CASE WHEN ? IS NULL THEN NULL ELSE GREATEST(? - COALESCE(?, 0) - COALESCE(?, 0), 0) END",
          field(r, ^base),
          field(r, ^base),
          field(r, ^a),
          field(r, ^b)
        )
      )

  # One clause per grain rather than a bound parameter: Postgres cannot
  # tell `date_trunc($1, t)` in SELECT from `date_trunc($3, t)` in GROUP BY,
  # and the grain is a closed keyword the spec parser allowlisted, never a
  # user string.
  defp time_dynamic(column, :minute),
    do: dynamic([row: r], fragment("date_trunc('minute', ?)", field(r, ^column)))

  defp time_dynamic(column, :hour),
    do: dynamic([row: r], fragment("date_trunc('hour', ?)", field(r, ^column)))

  defp time_dynamic(column, :day),
    do: dynamic([row: r], fragment("date_trunc('day', ?)", field(r, ^column)))

  defp time_dynamic(column, :week),
    do: dynamic([row: r], fragment("date_trunc('week', ?)", field(r, ^column)))

  defp time_dynamic(column, :month),
    do: dynamic([row: r], fragment("date_trunc('month', ?)", field(r, ^column)))

  # Every aggregation is a template this module owns; the only things bound
  # into one are a column atom the model chose and a fraction it declared.
  defp agg_dynamic(:count, nil), do: dynamic([row: r], count())
  defp agg_dynamic(:sum, m), do: dynamic([row: r], sum(^value_dynamic(m)))
  defp agg_dynamic(:avg, m), do: dynamic([row: r], avg(^value_dynamic(m)))
  defp agg_dynamic(:min, m), do: dynamic([row: r], min(^value_dynamic(m)))
  defp agg_dynamic(:max, m), do: dynamic([row: r], max(^value_dynamic(m)))

  defp agg_dynamic(percentile, m) when percentile in [:p50, :p95, :p99] do
    fraction = Surface.percentile(percentile)

    dynamic(
      [row: r],
      fragment(
        "percentile_cont(?::float8) WITHIN GROUP (ORDER BY ?)",
        ^fraction,
        ^value_dynamic(m)
      )
    )
  end

  defp agg_dynamic(:error_rate, %{derived: {:mean_of_boolean, c}}),
    do:
      dynamic([row: r], fragment("avg(CASE WHEN ? THEN 1.0 ELSE 0.0 END)::float8", field(r, ^c)))

  defp agg_dynamic(:error_rate, %{derived: {:ratio, num, den}}),
    do:
      dynamic(
        [row: r],
        fragment("sum(?)::float8 / NULLIF(sum(?), 0)", field(r, ^num), field(r, ^den))
      )

  defp agg_type(:count, _m), do: :integer
  defp agg_type(agg, _m) when agg in [:avg, :p50, :p95, :p99, :error_rate], do: :float
  defp agg_type(_agg, m), do: measure_type(m)

  defp agg_unit(:count, _m), do: :count
  defp agg_unit(_agg, m), do: m.unit

  defp measure_type(%{unit: unit}) when unit in [:usd], do: :decimal
  defp measure_type(%{unit: unit}) when unit in [:ms, :minutes, :ratio], do: :float
  defp measure_type(_m), do: :integer

  ## Order

  # Nulls sort last in either direction. Postgres puts NULL first under
  # DESC, which ranked every unpriced model above every priced one on
  # `sum(cost_usd) desc`; a null aggregate is an
  # absence, and an absence never outranks a value.
  defp order(query, %Spec{order_by: []} = spec, view, columns, selects) do
    default =
      cond do
        Enum.any?(columns, &(&1.kind == :time)) -> [asc_nulls_last: selects["time"]]
        spec.aggregate != [] -> [desc_nulls_last: selects[hd(spec.aggregate).as]]
        spec.group_by == [] and not is_nil(view.time) -> [desc: column_dynamic(view.time)]
        true -> []
      end

    order_by(query, ^default)
  end

  defp order(query, %Spec{order_by: orders}, _view, _columns, selects) do
    order_by(query, ^Enum.map(orders, fn {name, dir} -> {nulls_last(dir), selects[name]} end))
  end

  defp nulls_last(:asc), do: :asc_nulls_last
  defp nulls_last(:desc), do: :desc_nulls_last
end
