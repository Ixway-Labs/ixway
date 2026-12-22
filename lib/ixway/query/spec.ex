defmodule Ixway.Query.Spec do
  @moduledoc """
  The canonical form of a question (ADR-0068): `from / time_range / where /
  group_by / aggregate / order_by / limit / shape`. The wire form for the
  explorer's builder, saved queries, `POST /api/admin/query`, drill links
  and Ask alike. The text grammar (`Ixway.Query.Text`) parses *into* this
  and is written back out of it; it has no other path to execution.

  `parse/1` reads a map — string or atom keys, the shape `to_map/1` writes
  and JSON decodes to — and validates every name against
  `Ixway.Query.Model`: an unknown entity, field, operator, aggregation,
  grain or shape is a `%Problem{path, message}`, never a guess. The grammar
  of the map is the allowlist; nothing in it reaches SQL as a string.

      %{"from" => "requests", "time_range" => %{"last" => "7d"},
        "where" => %{"and" => [%{"key" => %{"eq" => "claude-code"}}]},
        "group_by" => [%{"time" => "day"}, "model"],
        "aggregate" => [%{"sum" => "cost_usd", "as" => "spend"}, %{"count" => true}],
        "order_by" => [%{"time" => "asc"}], "limit" => 100, "shape" => "timeseries"}

  `time_range` and `where` are exactly `Ixway.Query.Filter`'s (ADR-0064):
  the filter is the `where` subtree plus the range, kept as one `%Filter{}`
  here. `last` is sugar over the filter's presets — `1h`, `24h`/`1d`, `7d`,
  `30d`, `90d` — because that is how a reader and a model both spell a
  rolling window, and it falls through to any window `Filter` knows by name,
  so the calendar windows (`today`, `yesterday`, `this_week`, `last_week`,
  `this_month`, `last_month` — ADR-0080) are spelled either way. Any other
  duration is an absolute `from`/`to`.

  `365d` is deliberately absent: it named `:year`, and the planner caps every
  window at `query.max_window_days` (90), so publishing it taught callers a
  spelling that could only fail. `:year` remains a `Filter` window for the
  dashboards that are not capped.

  An aggregate is `{agg: measure}` with an optional `as`
  (`{"p95": "ttft_ms"}` → column `p95_ttft_ms`); `count` and `error_rate`
  take `true`. `order_by` names result columns: a group key, `time`, or an
  aggregate's `as`; an ungrouped query may order by any field. A
  `histogram` is one aggregate over a column-backed measure, no group
  keys, and `bins` (1–200, default 20): the planner buckets the measure's
  distribution rather than aggregating it.

  `unit_depth` (1–16) goes with `group_by: org_unit`: the presenter folds the
  unit rows into their ancestors at that depth after the SQL (1 is the
  roots), conserving every measure; only `count` and `sum` aggregates survive
  it. The wire form keeps it; the text grammar does not spell it.

  A field of a joined entity is written `join.field` — `session.user` on
  `turns`, `request.model` on `attributions` — in `where` and `group_by`
  alike, through the fixed `:one` joins `Ixway.Query.Model` publishes; a
  one-to-many join is refused with the entity to query instead.
  """

  alias Ixway.Query.{Filter, Model, Problem, Roster}
  alias Ixway.Query.Model.Surface

  @type grain :: :minute | :hour | :day | :week | :month | :auto
  @type group_key :: atom() | {:time, grain()}
  @type aggregate :: %{agg: atom(), measure: atom() | nil, as: String.t()}
  @type order :: {String.t(), :asc | :desc}
  @type shape :: :table | :stat | :timeseries | :bar | :pie | :histogram

  @type t :: %__MODULE__{
          from: Model.entity(),
          filter: Filter.t(),
          group_by: [group_key()],
          aggregate: [aggregate()],
          order_by: [order()],
          limit: pos_integer() | nil,
          shape: shape(),
          bins: pos_integer() | nil,
          time_field: atom() | nil,
          offset: non_neg_integer() | nil,
          unit_depth: pos_integer() | nil
        }

  @enforce_keys [:from, :filter]
  defstruct from: nil,
            filter: nil,
            group_by: [],
            aggregate: [],
            order_by: [],
            limit: nil,
            shape: :table,
            bins: nil,
            time_field: nil,
            offset: nil,
            unit_depth: nil

  @shapes ~w(table stat timeseries bar pie histogram)a
  @keys ~w(from time_range where group_by aggregate order_by limit shape bins time_field offset unit_depth)
  @max_bins 200
  @last %{
    "1h" => :hour,
    "24h" => :day,
    "1d" => :day,
    "7d" => :week,
    "30d" => :month,
    "90d" => :quarter
  }

  @doc "Every shape a spec may ask for."
  @spec shapes() :: [shape()]
  def shapes, do: @shapes

  @doc """
  The `last` spellings `parse/1` accepts: the rolling durations plus every
  calendar window, by name. `describe/0` publishes this, which is how Ask
  learns them.
  """
  @spec last_presets() :: [String.t()]
  def last_presets,
    do: (Map.keys(@last) ++ Enum.map(Filter.calendar_windows(), &Atom.to_string/1)) |> Enum.sort()

  @doc """
  A spec from a map, or every problem found, each with the path of the
  key it concerns.
  """
  @spec parse(map :: term()) :: {:ok, t()} | {:error, [Problem.t()]}
  def parse(%{} = map) do
    with {:ok, entity} <- parse_from(get(map, "from")) do
      filter = parse_filter(map, entity)
      {group_by, group_problems} = parse_group_by(get(map, "group_by"), entity)
      {aggregate, agg_problems} = parse_aggregate(get(map, "aggregate"), entity)

      {order_by, order_problems} =
        parse_order_by(get(map, "order_by"), entity, group_by, aggregate)

      {limit, limit_problems} = parse_limit(get(map, "limit"))
      {shape, shape_problems} = parse_shape(get(map, "shape"))
      {bins, bins_problems} = parse_bins(get(map, "bins"))
      {time_field, time_problems} = parse_time_field(get(map, "time_field"), entity)
      {offset, offset_problems} = parse_offset(get(map, "offset"))
      {unit_depth, depth_problems} = parse_unit_depth(get(map, "unit_depth"), entity, group_by)

      problems =
        unknown_keys(map) ++
          Enum.map(filter.invalid, &filter_problem/1) ++
          group_problems ++
          agg_problems ++
          order_problems ++
          limit_problems ++
          shape_problems ++
          bins_problems ++ time_problems ++ offset_problems ++ depth_problems

      case problems do
        [] ->
          {:ok,
           %__MODULE__{
             from: entity,
             filter: %{filter | invalid: []},
             group_by: group_by,
             aggregate: aggregate,
             order_by: order_by,
             limit: limit,
             shape: shape,
             bins: bins,
             time_field: time_field,
             offset: offset,
             unit_depth: unit_depth
           }}

        problems ->
          {:error, problems}
      end
    end
  end

  def parse(_other), do: {:error, [Problem.new("", "a query is a map")]}

  @doc "The wire form of a spec — what `parse/1` reads back."
  @spec to_map(spec :: t()) :: map()
  def to_map(%__MODULE__{} = spec) do
    filter_map = Filter.to_map(spec.filter)

    %{
      "from" => Atom.to_string(spec.from),
      "group_by" =>
        Enum.map(spec.group_by, fn
          {:time, grain} -> %{"time" => Atom.to_string(grain)}
          field -> Atom.to_string(field)
        end),
      "aggregate" =>
        Enum.map(spec.aggregate, fn %{agg: agg, measure: measure, as: as} ->
          value = if measure in [nil, :error_rate], do: true, else: Atom.to_string(measure)
          %{Atom.to_string(agg) => value, "as" => as}
        end),
      "order_by" => Enum.map(spec.order_by, fn {name, dir} -> %{name => Atom.to_string(dir)} end),
      "shape" => Atom.to_string(spec.shape)
    }
    |> put_present("time_range", filter_map["time_range"])
    |> put_present("where", filter_map["where"])
    |> put_present("limit", spec.limit)
    |> put_present("bins", spec.bins)
    |> put_present("offset", spec.offset)
    |> put_present("unit_depth", spec.unit_depth)
    |> put_present("time_field", spec.time_field && Atom.to_string(spec.time_field))
  end

  @doc "The result column an aggregate produces."
  @spec default_alias(agg :: atom(), measure :: atom() | nil) :: String.t()
  def default_alias(:count, nil), do: "count"
  def default_alias(:error_rate, _measure), do: "error_rate"
  def default_alias(agg, measure), do: "#{agg}_#{measure}"

  # How deep the org tree a `group_by org_unit` is folded to: 1 is the roots.
  # The fold itself is the presenter's, after the SQL (ADR-0065: a unit's
  # people resolve at read time, so the database only knows leaf units).
  @max_unit_depth 16
  defp parse_unit_depth(nil, _entity, _group_by), do: {nil, []}

  defp parse_unit_depth(raw, entity, group_by) do
    depth = cast_depth(raw)

    cond do
      not (is_integer(depth) and depth in 1..@max_unit_depth) ->
        {nil, [Problem.new("unit_depth", "an integer from 1 to #{@max_unit_depth}")]}

      not unit_key?(entity, group_by) ->
        {nil, [Problem.new("unit_depth", "needs group_by org_unit on an entity that has one")]}

      true ->
        {depth, []}
    end
  end

  defp cast_depth(n) when is_integer(n), do: n

  defp cast_depth(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} -> n
      _other -> nil
    end
  end

  defp cast_depth(_other), do: nil

  defp unit_key?(entity, group_by) do
    not is_nil(Model.field(entity, :org_unit)) and
      Enum.any?(group_by, &(is_atom(&1) and Roster.leaf_kind(&1) == :org_unit))
  end

  defp parse_offset(nil), do: {nil, []}
  defp parse_offset(value) when is_integer(value) and value in 0..10_000, do: {value, []}
  defp parse_offset(_), do: {nil, [Problem.new("offset", "an integer from 0 to 10000")]}

  defp parse_time_field(nil, _entity), do: {nil, []}

  defp parse_time_field(raw, entity) when is_binary(raw) or is_atom(raw) do
    view = Model.view(entity)

    allowed =
      Enum.filter(
        Model.fields(entity),
        &(&1.type == :timestamp and Map.has_key?(view.columns, &1.name))
      )

    case Enum.find(allowed, &(Atom.to_string(&1.name) == to_string(raw))) do
      nil ->
        {nil, [Problem.new("time_field", "must name a published timestamp field on #{entity}")]}

      field ->
        {field.name, []}
    end
  end

  defp parse_time_field(_raw, _entity),
    do: {nil, [Problem.new("time_field", "must name a published timestamp field")]}

  ## from

  defp unknown_keys(map) do
    map
    |> Map.keys()
    |> Enum.reject(&(to_string(&1) in @keys))
    |> Enum.map(
      &Problem.new(to_string(&1), "unknown key; a query has " <> Enum.join(@keys, ", "))
    )
  end

  defp parse_from(nil),
    do: {:error, [Problem.new("from", "an entity is required: " <> entity_names())]}

  defp parse_from(raw) do
    case find_atom(Model.published(), raw) do
      nil ->
        {:error,
         [Problem.new("from", "unknown entity #{inspect(raw)}; one of " <> entity_names())]}

      entity ->
        {:ok, entity}
    end
  end

  defp entity_names, do: Enum.map_join(Model.published(), ", ", &Atom.to_string/1)

  ## time_range + where → Filter

  defp parse_filter(map, entity) do
    range =
      case get(map, "time_range") do
        %{} = range ->
          case get(range, "last") do
            nil -> range
            last -> %{"window" => Map.get(@last, to_string(last), to_string(last))}
          end

        other ->
          other
      end

    Filter.parse(%{"time_range" => range, "where" => get(map, "where")}, entity: entity)
  end

  defp filter_problem(%{param: "time_range.window", raw: raw, reason: :unknown_window}) do
    Problem.new(
      "time_range",
      "unknown window #{inspect(raw)}; use last: #{Enum.join(last_presets(), "/")} or from/to"
    )
  end

  defp filter_problem(%{param: param, reason: reason, raw: raw}),
    do: Problem.new(param, "#{reason_text(reason)} (#{inspect(raw)})")

  defp reason_text(:unknown_dimension), do: "unknown field"
  defp reason_text(:unknown_op), do: "operator not accepted by this field"
  defp reason_text(:invalid_value), do: "value does not cast for this field"
  defp reason_text(:not_a_map), do: "not a map"
  defp reason_text(other), do: other |> Atom.to_string() |> String.replace("_", " ")

  ## group_by

  defp parse_group_by(nil, _entity), do: {[], []}

  defp parse_group_by(list, entity) when is_list(list) do
    {keys, problems} =
      list
      |> Enum.with_index()
      |> Enum.reduce({[], []}, fn {item, i}, {keys, problems} ->
        case parse_group_key(item, entity, "group_by[#{i}]") do
          {:ok, key} -> {[key | keys], problems}
          {:error, problem} -> {keys, [problem | problems]}
        end
      end)

    keys = Enum.reverse(keys)

    dupes =
      if length(Enum.uniq(keys)) == length(keys),
        do: [],
        else: [Problem.new("group_by", "a key may appear once")]

    {keys, Enum.reverse(problems, dupes)}
  end

  defp parse_group_by(_other, _entity),
    do: {[], [Problem.new("group_by", "a list of fields or {time: grain}")]}

  defp parse_group_key(%{} = map, _entity, path) when map_size(map) == 1 do
    case get(map, "time") do
      nil ->
        {:error, Problem.new(path, "a group key is a field name or {time: grain}")}

      raw ->
        case find_atom(Surface.grains(), raw) do
          nil ->
            {:error,
             Problem.new(
               path,
               "unknown grain #{inspect(raw)}; one of " <> names(Surface.grains())
             )}

          grain ->
            {:ok, {:time, grain}}
        end
    end
  end

  defp parse_group_key(raw, entity, path) when is_binary(raw) or is_atom(raw) do
    case queryable_field(entity, raw) do
      {:ok, %{type: :prose} = field} ->
        {:error,
         Problem.new(
           path,
           "#{field.name} is prose and cannot be a group key; filter it with contains"
         )}

      {:ok, field} ->
        {:ok, field.name}

      :unknown ->
        {:error, Problem.new(path, "unknown field #{inspect(raw)} on #{entity}")}

      :not_on_surface ->
        {:error, Problem.new(path, "#{raw} is not available to queries on #{entity}")}

      {:many, to} ->
        {:error,
         Problem.new(
           path,
           "#{raw} crosses a one-to-many join; query #{to} and filter it by #{entity} instead"
         )}
    end
  end

  defp parse_group_key(_other, _entity, path),
    do: {:error, Problem.new(path, "a group key is a field name or {time: grain}")}

  ## aggregate

  defp parse_aggregate(nil, _entity), do: {[], []}

  defp parse_aggregate(list, entity) when is_list(list) do
    {aggs, problems} =
      list
      |> Enum.with_index()
      |> Enum.reduce({[], []}, fn {item, i}, {aggs, problems} ->
        case parse_one_aggregate(item, entity, "aggregate[#{i}]") do
          {:ok, agg} -> {[agg | aggs], problems}
          {:error, problem} -> {aggs, [problem | problems]}
        end
      end)

    aggs = Enum.reverse(aggs)
    aliases = Enum.map(aggs, & &1.as)

    dupes =
      if length(Enum.uniq(aliases)) == length(aliases),
        do: [],
        else: [Problem.new("aggregate", "each aggregate needs a distinct `as`")]

    {aggs, Enum.reverse(problems, dupes)}
  end

  defp parse_aggregate(_other, _entity),
    do: {[], [Problem.new("aggregate", "a list of {agg: measure}")]}

  defp parse_one_aggregate(%{} = map, entity, path) do
    {as, rest} = pop(map, "as")

    with {:ok, {agg, raw_measure}} <- one_agg(rest, path),
         {:ok, measure} <- cast_measure(agg, raw_measure, entity, path),
         {:ok, as} <- cast_alias(as, agg, measure, path) do
      {:ok, %{agg: agg, measure: measure, as: as}}
    end
  end

  defp parse_one_aggregate(_other, _entity, path),
    do: {:error, Problem.new(path, "an aggregate is {agg: measure}")}

  defp one_agg(map, path) do
    case Map.to_list(map) do
      [{raw_agg, raw_measure}] ->
        case find_atom(Surface.aggregations(), raw_agg) do
          nil ->
            {:error,
             Problem.new(
               path,
               "unknown aggregation #{inspect(raw_agg)}; one of " <> names(Surface.aggregations())
             )}

          agg ->
            {:ok, {agg, raw_measure}}
        end

      _other ->
        {:error, Problem.new(path, "exactly one aggregation per entry, plus an optional `as`")}
    end
  end

  defp cast_measure(:count, true, _entity, _path), do: {:ok, nil}

  defp cast_measure(:count, _raw, _entity, path),
    do: {:error, Problem.new(path, "count takes true")}

  defp cast_measure(:error_rate, true, entity, path) do
    case Model.measure(entity, :error_rate) do
      nil -> {:error, Problem.new(path, "#{entity} has no error_rate")}
      _measure -> {:ok, :error_rate}
    end
  end

  defp cast_measure(:error_rate, _raw, _entity, path),
    do: {:error, Problem.new(path, "error_rate takes true")}

  defp cast_measure(agg, raw, entity, path) when is_binary(raw) or is_atom(raw) do
    measures = Model.measures(entity)

    case find_atom(Enum.map(measures, & &1.name), raw) do
      nil ->
        {:error,
         Problem.new(
           path,
           "unknown measure #{inspect(raw)} on #{entity}; one of " <>
             names(Enum.map(measures, & &1.name))
         )}

      name ->
        measure = Enum.find(measures, &(&1.name == name))

        if agg in measure.aggs,
          do: {:ok, name},
          else:
            {:error,
             Problem.new(path, "#{name} accepts " <> names(measure.aggs) <> ", not #{agg}")}
    end
  end

  defp cast_measure(_agg, _raw, _entity, path),
    do: {:error, Problem.new(path, "an aggregation names one measure")}

  defp cast_alias(nil, agg, measure, _path), do: {:ok, default_alias(agg, measure)}

  defp cast_alias(as, _agg, _measure, path) when is_binary(as) do
    if Regex.match?(~r/^[a-z][a-z0-9_]{0,63}$/, as),
      do: {:ok, as},
      else:
        {:error,
         Problem.new(path <> ".as", "an alias is lowercase letters, digits and underscores")}
  end

  defp cast_alias(_as, _agg, _measure, path),
    do: {:error, Problem.new(path <> ".as", "an alias is a string")}

  ## order_by

  defp parse_order_by(nil, _entity, _group_by, _aggregate), do: {[], []}

  defp parse_order_by(list, entity, group_by, aggregate) when is_list(list) do
    allowed = orderable(entity, group_by, aggregate)

    {orders, problems} =
      list
      |> Enum.with_index()
      |> Enum.reduce({[], []}, fn {item, i}, {orders, problems} ->
        case parse_order(item, allowed, "order_by[#{i}]") do
          {:ok, order} -> {[order | orders], problems}
          {:error, problem} -> {orders, [problem | problems]}
        end
      end)

    {Enum.reverse(orders), Enum.reverse(problems)}
  end

  defp parse_order_by(_other, _entity, _group_by, _aggregate),
    do: {[], [Problem.new("order_by", "a list of {column: asc | desc}")]}

  defp parse_order(%{} = map, allowed, path) when map_size(map) == 1 do
    [{raw_name, raw_dir}] = Map.to_list(map)
    name = to_string(raw_name)

    cond do
      name not in allowed ->
        {:error,
         Problem.new(path, "#{name} is not a result column; one of " <> Enum.join(allowed, ", "))}

      to_string(raw_dir) not in ["asc", "desc"] ->
        {:error, Problem.new(path, "direction is asc or desc")}

      true ->
        {:ok, {name, if(to_string(raw_dir) == "asc", do: :asc, else: :desc)}}
    end
  end

  defp parse_order(_other, _allowed, path),
    do: {:error, Problem.new(path, "an order is {column: asc | desc}")}

  # What a query can be ordered by: its result columns. Grouped, that is
  # the group keys and aggregates; ungrouped, any of the entity's own
  # queryable fields (a joined field is not a column of an ungrouped row).
  defp orderable(entity, [], []) do
    view = Model.view(entity)

    entity
    |> Model.fields()
    |> Enum.filter(&Map.has_key?(view.columns, &1.name))
    |> Enum.map(&Atom.to_string(&1.name))
  end

  defp orderable(_entity, group_by, aggregate) do
    Enum.map(group_by, fn
      {:time, _grain} -> "time"
      field -> Atom.to_string(field)
    end) ++ Enum.map(aggregate, & &1.as)
  end

  ## limit, shape

  defp parse_limit(nil), do: {nil, []}
  defp parse_limit(n) when is_integer(n) and n > 0, do: {n, []}

  defp parse_limit(raw) when is_binary(raw) do
    case Integer.parse(raw) do
      {n, ""} when n > 0 -> {n, []}
      _other -> {nil, [Problem.new("limit", "a positive integer")]}
    end
  end

  defp parse_limit(_other), do: {nil, [Problem.new("limit", "a positive integer")]}

  # `bins` is read only by the `histogram` shape: how many equal-width
  # buckets the planner cuts the measure's range into (default 20).
  defp parse_bins(nil), do: {nil, []}
  defp parse_bins(n) when is_integer(n) and n > 0 and n <= @max_bins, do: {n, []}

  defp parse_bins(raw) when is_binary(raw) do
    case Integer.parse(raw) do
      {n, ""} when n > 0 and n <= @max_bins -> {n, []}
      _other -> {nil, [Problem.new("bins", "an integer from 1 to #{@max_bins}")]}
    end
  end

  defp parse_bins(_other), do: {nil, [Problem.new("bins", "an integer from 1 to #{@max_bins}")]}

  defp parse_shape(nil), do: {:table, []}

  defp parse_shape(raw) do
    case find_atom(@shapes, raw) do
      nil ->
        {:table,
         [Problem.new("shape", "unknown shape #{inspect(raw)}; one of " <> names(@shapes))]}

      shape ->
        {shape, []}
    end
  end

  ## helpers

  # The entity's own field with a view column, or a `join.field` through a
  # traversable join; an own field the view has no column for is
  # `:not_on_surface`, and a field of a `:many` join says why it cannot be
  # written.
  defp queryable_field(entity, raw) do
    name = to_string(raw)

    case Model.resolve_field(entity, name) do
      %{type: _} = field ->
        if Map.has_key?(Model.view(entity).columns, field.name) or
             Model.join_of(entity, field.name),
           do: {:ok, field},
           else: :not_on_surface

      nil ->
        many_join(entity, String.split(name, ".", parts: 2))
    end
  end

  defp many_join(entity, [join, _field]) do
    case Enum.find(Model.joins(entity), &(Atom.to_string(&1.name) == join)) do
      %{cardinality: :many, to: to} -> {:many, to}
      _other -> :unknown
    end
  end

  defp many_join(_entity, _own), do: :unknown

  # Names arrive as strings; the allowlist is the only source of atoms.
  defp find_atom(allowed, raw) when is_atom(raw) and not is_nil(raw),
    do: find_atom(allowed, Atom.to_string(raw))

  defp find_atom(allowed, raw) when is_binary(raw),
    do: Enum.find(allowed, &(Atom.to_string(&1) == raw))

  defp find_atom(_allowed, _raw), do: nil

  defp names(atoms), do: Enum.map_join(atoms, ", ", &Atom.to_string/1)

  defp get(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, String.to_existing_atom(key))
    end
  rescue
    ArgumentError -> nil
  end

  defp pop(map, key) do
    value = get(map, key)
    {value, map |> Map.delete(key) |> Map.delete(String.to_existing_atom(key))}
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
