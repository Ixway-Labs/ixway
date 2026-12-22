defmodule Ixway.Query.Presenter do
  @moduledoc """
  An executor run to a `%Result{}` a page or an API can show (ADR-0068, query presentation).

  Rows arrive as maps keyed by result column name with Postgres' types —
  `Decimal` for numeric sums, floats for percentiles, `NaiveDateTime` for
  a `date_trunc` bucket — and leave as JSON-friendly scalars: integers
  where the unit is tokens or a count, floats for ratios and latencies,
  strings for money (a `Decimal` printed exactly, never a float), ISO-8601
  UTC for time. Prose cells are truncated to `@prose_chars`; the full text
  is not in the result at all, which is the point.

  The requested `shape` is validated against the columns and falls back to
  `table` with a note: `stat` wants no group keys and 1–4 measures;
  `timeseries` wants a `time` key, at most one other key and 1–2 measures;
  `bar` wants one non-time key and one measure; `pie` wants one key and
  an *additive* first measure (`count` or `sum` — a percentile pie is
  meaningless and refused); `histogram` wants what the planner bucketed —
  one column-backed measure, no keys — and is a table otherwise. A
  timeseries carries `series` — one per value of the other key, the top
  five by total and an `other` — so a chart never draws more than six
  lines. The planner's `unpriced_<measure>` count (a column with
  `coverage`) is not a measure the reader asked to chart: it is left out
  of those counts and out of every series, and rides along in the table.

  Drill: every grouped row knows its keys. `drill/2` projects them onto an
  `Ixway.Query.Filter` merged with the spec's own `where` and `time_range`,
  the shape `IxwayWeb.Drill.to/2` takes; `nil` when a key cannot be a filter
  (a time bucket alone, a field the dashboards do not bind) or when the
  entity has no dashboard.

  ## The floor (ADR-0066)

  Given a `gate:` (`Ixway.Org.Gate`) and `units:` (`Ixway.Query.Roster`),
  a result whose grain is a person or a unit is gated here, through
  `Ixway.Org.Gate.apply/2` — the same function the Workforce page calls, so
  the two surfaces cannot disagree on what a floor means. Person rows are
  suppressed when persons are not allowed; a unit row whose direct member
  count is under the floor is folded into its nearest ancestor's row when
  that ancestor is in the result and every measure is additive (`count`,
  `sum`), and withheld otherwise. Either way the note states the count — a
  suppression is never silent — and the money is never dropped where a
  parent can carry it.
  """

  alias Ixway.Org.Gate
  alias Ixway.Query.{Filter, Model, Roster, Spec}
  alias Ixway.Query.Planner.Plan

  @prose_chars 160

  defmodule Result do
    @moduledoc "One query's answer. See `Ixway.Query.Presenter`."

    @type series :: %{key: String.t() | nil, points: [{String.t(), number() | nil}]}

    @type t :: %__MODULE__{
            result_id: String.t(),
            entity: atom(),
            spec: Spec.t(),
            columns: [Plan.column()],
            rows: [map()],
            shape: Spec.shape(),
            series: [series()],
            truncated: boolean(),
            more: boolean(),
            elapsed_ms: non_neg_integer(),
            row_count: non_neg_integer(),
            notes: [String.t()],
            time_bounds: {DateTime.t() | nil, DateTime.t() | nil} | nil
          }

    @enforce_keys [
      :result_id,
      :entity,
      :spec,
      :columns,
      :rows,
      :shape,
      :truncated,
      :elapsed_ms,
      :row_count
    ]
    defstruct [
      :result_id,
      :entity,
      :spec,
      :columns,
      :rows,
      :shape,
      :truncated,
      :elapsed_ms,
      :row_count,
      more: false,
      series: [],
      notes: [],
      time_bounds: nil
    ]
  end

  @max_series 5
  # Where a grouped row of each entity drills: the entity's own index page.
  # A key the page cannot read renders there as an ignored chip (ADR-0064).
  @dashboards %{requests: :requests, sessions: :sessions, turns: :turns, outputs: :outputs}

  @doc """
  The result for a run. `gate:` and `units:` apply the floor; without
  them the permissive default gate folds nothing. `prose_chars:` is the
  length a prose cell is cut to (default #{@prose_chars}); a fixed-spec
  caller such as Ask's `get_session` passes `:infinity` to read a
  narrative whole.
  """
  @spec present(
          run :: Ixway.Query.Executor.run(),
          opts :: [gate: Gate.t(), units: Roster.t(), prose_chars: pos_integer() | :infinity]
        ) :: Result.t()
  def present(%{plan: %Plan{} = plan, rows: rows} = run, opts \\ []) do
    columns = plan.columns
    prose_chars = Keyword.get(opts, :prose_chars, @prose_chars)
    rows = Enum.map(rows, &present_row(&1, columns, prose_chars))
    {rows, depth_notes} = fold_depth(rows, plan, Keyword.get(opts, :units))

    {rows, gate_notes} =
      apply_gate(rows, plan, Keyword.get(opts, :gate), Keyword.get(opts, :units))

    {shape, notes} = resolve_shape(plan.spec.shape, plan)

    %Result{
      result_id: run.result_id,
      entity: plan.spec.from,
      spec: plan.spec,
      columns: columns,
      rows: rows,
      shape: shape,
      series:
        if(shape == :timeseries, do: series(rows, columns, additive_first?(plan)), else: []),
      truncated: run.truncated,
      more: run.more,
      elapsed_ms: run.elapsed_ms,
      row_count: length(rows),
      notes: plan.notes ++ depth_notes ++ gate_notes ++ notes,
      time_bounds: plan.time_bounds
    }
  end

  ## The unit depth

  # `unit_depth: n` folds every unit deeper than n into its ancestor at depth
  # n, after the SQL (the views know a person's leaf unit; the tree is the
  # roster's). It runs before the floor, so the floor counts the units the
  # reader asked to see. Conservation: rows are only ever added together
  # under a new unit id, so every measure column sums to what it did before;
  # the `nil` unit (*Unattributed*) is its own row and is never merged. A
  # unit already at or above the depth, or one the roster does not know,
  # stays as it is. The honesty check admits only count and sum here. A
  # truncated result folds what it has: conservation is of the rows returned.
  defp fold_depth(rows, %Plan{spec: %Spec{unit_depth: nil}}, _units), do: {rows, []}
  defp fold_depth(rows, _plan, units) when units in [nil, %{}], do: {rows, []}

  defp fold_depth(rows, %Plan{columns: columns, spec: %{unit_depth: depth} = plan_spec}, units) do
    case Enum.find(columns, &(&1.kind == :dimension and Roster.leaf_kind(&1.field) == :org_unit)) do
      nil ->
        {rows, []}

      %{name: name} ->
        other_keys = for c <- columns, c.kind in [:dimension, :time], c.name != name, do: c.name
        measures = for c <- columns, c.kind == :measure, do: c

        moved = Enum.map(rows, &Map.update!(&1, name, fn id -> at_depth(id, depth, units) end))

        folded =
          moved
          |> merge_rows(name, other_keys, measures)
          |> resort(plan_spec_orders(columns, plan_spec))

        note = "units folded to depth #{depth}"
        changed? = Enum.map(moved, & &1[name]) != Enum.map(rows, & &1[name])
        {folded, if(changed?, do: [note], else: [])}
    end
  end

  # Folding changes the aggregates the SQL ordered by, so the order is
  # re-applied: the spec's own, else time ascending, else the first
  # aggregate descending (the planner's default). Nulls sort last.
  defp plan_spec_orders(_columns, %Spec{order_by: [_ | _] = orders}), do: orders

  defp plan_spec_orders(columns, %Spec{aggregate: aggregate}) do
    cond do
      Enum.any?(columns, &(&1.kind == :time)) -> [{"time", :asc}]
      aggregate != [] -> [{hd(aggregate).as, :desc}]
      true -> []
    end
  end

  defp resort(rows, orders) do
    Enum.reduce(Enum.reverse(orders), rows, fn {column, dir}, acc ->
      {nils, values} = Enum.split_with(acc, &is_nil(&1[column]))
      sorted = Enum.sort_by(values, &sort_value(&1[column]), dir)
      sorted ++ nils
    end)
  end

  defp sort_value(value) when is_number(value), do: value

  defp sort_value(value) when is_binary(value) do
    case Float.parse(value) do
      {n, ""} -> n
      _other -> value
    end
  end

  defp sort_value(value), do: value

  # Unit depth is the count of path segments: `/eng` is 1, `/eng/platform` 2.
  defp unit_depth_of(%{path: path}), do: path |> String.split("/", trim: true) |> length()

  defp at_depth(nil, _depth, _units), do: nil

  defp at_depth(id, depth, units) do
    case Map.get(units, id) do
      nil ->
        id

      unit ->
        if unit_depth_of(unit) > depth and unit.parent_id,
          do: at_depth(unit.parent_id, depth, units),
          else: id
    end
  end

  # Rows with the same other keys and unit become one, measures added; the
  # first of each keeps its place.
  defp merge_rows(rows, name, other_keys, measures) do
    {order, by_key} =
      Enum.reduce(rows, {[], %{}}, fn row, {order, by_key} ->
        key = {row[name], Enum.map(other_keys, &row[&1])}

        case by_key do
          %{^key => existing} ->
            {order, Map.put(by_key, key, add_measures(existing, row, measures))}

          _ ->
            {[key | order], Map.put(by_key, key, row)}
        end
      end)

    order |> Enum.reverse() |> Enum.map(&Map.fetch!(by_key, &1))
  end

  ## The floor

  defp apply_gate(rows, _plan, nil, _units), do: {rows, []}

  defp apply_gate(rows, %Plan{columns: columns} = plan, %Gate{} = gate, units) do
    keys =
      for c <- columns, c.kind == :dimension, kind = Roster.leaf_kind(c.field), do: {kind, c.name}

    {rows, notes} =
      Enum.reduce(keys, {rows, []}, fn
        {:principal, name}, {rows, notes} ->
          suppress_persons(rows, name, gate, notes)

        {:org_unit, name}, {rows, notes} ->
          fold_units(rows, name, plan, gate, units || %{}, notes)
      end)

    {rows, Enum.reverse(notes)}
  end

  defp suppress_persons(rows, name, gate, notes) do
    {named, unnamed} = Enum.split_with(rows, &(not is_nil(&1[name])))

    people =
      named |> Enum.map(& &1[name]) |> Enum.uniq() |> Enum.map(&%{grain: :principal, id: &1})

    case Gate.apply(gate, people) do
      %{suppressed: nil} -> {rows, notes}
      %{suppressed: suppressed} -> {unnamed, [Gate.suppressed_label(suppressed) | notes]}
    end
  end

  defp fold_units(rows, name, plan, gate, units, notes) do
    ids = rows |> Enum.map(& &1[name]) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    unit_rows =
      for id <- ids, do: %{grain: :unit, id: id, members: get_in(units, [id, :members]) || 0}

    case Gate.apply(gate, unit_rows) do
      %{folded: nil} ->
        {rows, notes}

      %{rows: kept, folded: folded} ->
        kept = MapSet.new(kept, & &1.id)

        {under, over} =
          Enum.split_with(rows, &(not is_nil(&1[name]) and not MapSet.member?(kept, &1[name])))

        {over |> fold_into_parents(under, name, plan, units), [Gate.folded_label(folded) | notes]}
    end
  end

  # A folded row joins its nearest kept ancestor's row — same other keys,
  # the ancestor's id — when that ancestor is in the result and every
  # measure is additive: added to the row when one exists, a new row under
  # the ancestor's id when it does not (eng/haiku, when only platform had
  # haiku). An ancestor absent from the result gets no row: a filter
  # narrowed to a unit under the floor would otherwise read that unit's
  # figure off its parent by subtraction, and the row is withheld instead.
  defp fold_into_parents(rows, [], _name, _plan, _units), do: rows

  defp fold_into_parents(rows, under, name, %Plan{columns: columns, spec: spec}, units) do
    additive? = Enum.all?(spec.aggregate, &(&1.agg in [:count, :sum]))
    present = MapSet.new(rows, & &1[name])
    other_keys = for c <- columns, c.kind in [:dimension, :time], c.name != name, do: c.name
    measures = for c <- columns, c.kind == :measure, do: c

    if additive?,
      do: fold_all(rows, under, name, present, units, other_keys, measures),
      else: rows
  end

  defp fold_all(rows, under, name, present, units, other_keys, measures) do
    Enum.reduce(under, rows, fn row, acc ->
      case ancestor_in(row[name], present, units) do
        nil -> acc
        parent -> fold_row(acc, row, parent, name, other_keys, measures)
      end
    end)
  end

  defp fold_row(acc, row, parent, name, other_keys, measures) do
    same? = fn r -> r[name] == parent and Enum.all?(other_keys, &(r[&1] == row[&1])) end

    case Enum.find_index(acc, same?) do
      nil -> acc ++ [Map.put(row, name, parent)]
      i -> List.update_at(acc, i, &add_measures(&1, row, measures))
    end
  end

  defp ancestor_in(nil, _present, _units), do: nil

  defp ancestor_in(id, present, units) do
    case get_in(units, [id, :parent_id]) do
      nil ->
        nil

      parent ->
        if MapSet.member?(present, parent), do: parent, else: ancestor_in(parent, present, units)
    end
  end

  defp add_measures(target, source, measures) do
    Enum.reduce(measures, target, fn %{name: name, type: type}, acc ->
      Map.put(acc, name, add(acc[name], source[name], type))
    end)
  end

  defp add(nil, b, _type), do: b
  defp add(a, nil, _type), do: a

  defp add(a, b, :decimal),
    do: Decimal.add(Decimal.new(a), Decimal.new(b)) |> Decimal.to_string(:normal)

  defp add(a, b, _type) when is_number(a) and is_number(b), do: a + b
  defp add(a, _b, _type), do: a

  @doc "The wire form of a result, for `POST /api/admin/query`."
  @spec to_map(result :: Result.t()) :: map()
  def to_map(%Result{} = result) do
    %{
      result_id: result.result_id,
      entity: result.entity,
      spec: Spec.to_map(result.spec),
      columns: Enum.map(result.columns, &Map.take(&1, [:name, :kind, :type, :unit, :coverage])),
      rows: result.rows,
      shape: result.shape,
      series:
        Enum.map(result.series, fn s ->
          %{key: s.key, points: Enum.map(s.points, &Tuple.to_list/1)}
        end),
      truncated: result.truncated,
      more: result.more,
      elapsed_ms: result.elapsed_ms,
      row_count: result.row_count,
      notes: result.notes
    }
  end

  @doc """
  The dashboard scope a grouped row drills to — `{view, %Filter{}}` for
  `IxwayWeb.Drill.to/2` — or `nil`.
  """
  @spec drill(result :: Result.t(), row :: map()) :: {atom(), Filter.t()} | nil
  def drill(%Result{spec: %Spec{group_by: []}}, _row), do: nil

  def drill(%Result{entity: entity, spec: spec, columns: columns}, row) do
    keys = Enum.filter(columns, &(&1.kind == :dimension and not is_nil(&1.field)))

    # A joined key (`session.user`) is another entity's field; no
    # dashboard of this entity reads it, so the row stays a row.
    with view when not is_nil(view) <- @dashboards[entity],
         false <- keys == [] or Enum.any?(keys, &Model.join_of(entity, &1.field)) do
      {view, Enum.reduce(keys, spec.filter, &Filter.put(&2, leaf(&1, row)))}
    else
      _no_dashboard_or_no_keys -> nil
    end
  end

  defp leaf(%{name: name, field: field}, row) do
    case row[name] do
      nil -> {field, :exists, false}
      value -> {field, :eq, value}
    end
  end

  ## Rows

  defp present_row(row, columns, prose_chars) do
    Map.new(columns, fn column ->
      {column.name, present_value(row[column.name], column, prose_chars)}
    end)
  end

  defp present_value(value, %{type: :prose}, prose_chars) when is_binary(value),
    do: truncate(value, prose_chars)

  defp present_value(value, column, _prose_chars), do: present_value(value, column)

  defp present_value(nil, _column), do: nil

  defp present_value(%NaiveDateTime{} = t, _c),
    do: t |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_iso8601()

  defp present_value(%DateTime{} = t, _c), do: DateTime.to_iso8601(t)
  defp present_value(%Decimal{} = d, %{type: :decimal}), do: Decimal.to_string(d, :normal)

  defp present_value(%Decimal{} = d, %{type: :integer}),
    do: d |> Decimal.round(0) |> Decimal.to_integer()

  defp present_value(%Decimal{} = d, %{type: :float}), do: Decimal.to_float(d)
  defp present_value(value, %{type: :float}) when is_binary(value), do: number(value)
  defp present_value(value, %{type: :prose}) when is_binary(value), do: value
  defp present_value(value, %{type: :float}) when is_integer(value), do: value * 1.0
  defp present_value(value, %{type: :float}) when is_float(value), do: Float.round(value, 4)
  defp present_value(value, _column), do: value

  defp truncate(text, :infinity), do: text
  defp truncate(text, chars) when byte_size(text) <= chars, do: text
  defp truncate(text, chars), do: String.slice(text, 0, chars) <> "…"

  ## Shape

  defp resolve_shape(:table, _plan), do: {:table, []}
  defp resolve_shape(:histogram, %Plan{histogram: true}), do: {:histogram, []}

  defp resolve_shape(shape, %Plan{columns: columns, grouped: grouped, spec: spec}) do
    time? = Enum.any?(columns, &(&1.kind == :time))
    dims = Enum.count(columns, &(&1.kind == :dimension))
    measures = Enum.count(columns, &(&1.kind == :measure and not Map.has_key?(&1, :coverage)))
    additive? = match?([%{agg: agg} | _] when agg in [:count, :sum], spec.aggregate)

    if shape_fits?(shape, grouped, time?, dims, measures, additive?),
      do: {shape, []},
      else: {:table, ["#{shape} needs #{shape_wants(shape)}; shown as a table"]}
  end

  defp shape_fits?(:stat, grouped, time?, dims, measures, _additive?),
    do: grouped and not time? and dims == 0 and measures in 1..4

  defp shape_fits?(:timeseries, _grouped, time?, dims, measures, _additive?),
    do: time? and dims <= 1 and measures in 1..2

  defp shape_fits?(:bar, _grouped, time?, dims, measures, _additive?),
    do: not time? and dims == 1 and measures == 1

  # The first measure is the slice; any others ride along in the table below.
  defp shape_fits?(:pie, _grouped, time?, dims, measures, additive?),
    do: not time? and dims == 1 and measures >= 1 and additive?

  defp shape_fits?(:histogram, _grouped, _time?, _dims, _measures, _additive?), do: false

  defp shape_wants(:stat), do: "no group keys and one to four measures"
  defp shape_wants(:timeseries), do: "a time key, at most one other key and one or two measures"
  defp shape_wants(:bar), do: "one group key and one measure"
  defp shape_wants(:pie), do: "one group key and an additive first measure (count or sum)"
  defp shape_wants(:histogram), do: "one measure with a column, no group keys"

  ## Series

  defp series(rows, columns, additive?) do
    other = Enum.find(columns, &(&1.kind == :dimension))
    measure = Enum.find(columns, &(&1.kind == :measure))
    series(rows, "time", other && other.name, measure.name, additive?)
  end

  # The first aggregate decides whether the rest of the series may be summed
  # into `other`; a ratio or a percentile is not summed (honesty rule 4).
  defp additive_first?(%Plan{spec: %Spec{aggregate: [%{agg: agg} | _]}}),
    do: agg in [:count, :sum]

  defp additive_first?(_plan), do: true

  @doc """
  Rows as chart series: one per value of the `key` column (or a single
  series under a `nil` key), each a list of `{x, y}` points, ordered by
  total and cut to the top #{@max_series} plus an `other` that sums the
  rest per `x` (unless `additive?` is false, when the rest is dropped: a sum of
  percentiles is no number) — the rule a timeseries result's `series` follows, and the
  one Ask's `render_chart` draws a line with, so a chart never draws more
  than six lines whichever surface asked for it.
  """
  @spec series(
          rows :: [map()],
          x :: String.t(),
          key :: String.t() | nil,
          y :: String.t(),
          additive? :: boolean()
        ) :: [Result.series()]
  def series(rows, x, key, y, additive? \\ true) do
    grouped =
      rows
      |> Enum.group_by(&(key && to_string(&1[key] || "")))
      |> Enum.map(fn {key, rows} ->
        %{
          key: key,
          points: Enum.map(rows, &{&1[x], &1[y]}),
          total: Enum.reduce(rows, 0, &(number(&1[y]) + &2))
        }
      end)
      |> Enum.sort_by(& &1.total, :desc)

    {top, rest} = Enum.split(grouped, @max_series)

    top = Enum.map(top, &Map.delete(&1, :total))

    case rest do
      [] ->
        top

      _rest when not additive? ->
        top

      rest ->
        points =
          rest
          |> Enum.flat_map(& &1.points)
          |> Enum.group_by(&elem(&1, 0), &number(elem(&1, 1)))
          |> Enum.map(fn {time, values} -> {time, Enum.sum(values)} end)
          |> Enum.sort_by(&elem(&1, 0))

        top ++ [%{key: "other", points: points}]
    end
  end

  defp number(nil), do: 0
  defp number(n) when is_number(n), do: n

  defp number(s) when is_binary(s) do
    case Float.parse(s) do
      {f, _} -> f
      :error -> 0
    end
  end
end
