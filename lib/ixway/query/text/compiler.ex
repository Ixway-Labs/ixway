defmodule Ixway.Query.Text.Compiler do
  @moduledoc "Compiles the parsed text grammar into the query spec while preserving source spans."

  alias Ixway.Query.{Filter, Model, Problem, Spec, Text}
  alias Ixway.Query.Model.Surface

  @doc """
  Gives each problem without a span the span of the part of the text its
  path names — exactly, or through the nearest enclosing path.
  """
  @spec locate(problems :: [Problem.t()], positions :: Text.positions()) :: [Problem.t()]
  def locate(problems, positions) do
    Enum.map(problems, fn
      %Problem{span: nil} = problem -> %{problem | span: find_span(problem.path, positions)}
      problem -> problem
    end)
  end

  defp find_span(path, positions) do
    case Map.fetch(positions, path) do
      {:ok, span} ->
        span

      :error ->
        positions
        |> Enum.filter(fn {key, _span} -> encloses?(key, path) end)
        |> Enum.max_by(fn {key, _span} -> byte_size(key) end, fn -> {nil, nil} end)
        |> elem(1)
    end
  end

  defp encloses?(key, path),
    do: String.starts_with?(path, key <> ".") or String.starts_with?(path, key <> "[")

  ## Compiling to the spec's wire map

  defp compile(query) do
    {entity_name, entity_span} = query.entity
    entity = Enum.find(Model.published(), &(Atom.to_string(&1) == entity_name))
    acc = %{entity: entity, positions: %{"from" => entity_span}, problems: [], suppress: []}

    {map, acc} =
      {%{"from" => entity_name}, acc}
      |> compile_where(query.where)
      |> compile_range(query.range)
      |> compile_stages(query.stages)

    {map, acc}
  end

  defp node_span({_kind, _children, span}), do: span
  defp node_span({:leaf, _, _, _, _, span}), do: span

  defp compile_where({map, acc}, nil), do: {map, acc}

  defp compile_where({map, acc}, node) do
    {where, acc} = node_map(node, "where", put_position(acc, "where", node_span(node)))
    {Map.put(map, "where", where), acc}
  end

  defp node_map({kind, children, span}, path, acc) when kind in [:and, :or] do
    path = path <> "." <> Atom.to_string(kind)
    acc = put_position(acc, path, span)

    {maps, acc} =
      children
      |> Enum.with_index()
      |> Enum.map_reduce(acc, fn {child, i}, acc -> node_map(child, "#{path}[#{i}]", acc) end)

    {%{Atom.to_string(kind) => maps}, acc}
  end

  defp node_map({:not, child, span}, path, acc) do
    path = path <> ".not"
    {map, acc} = node_map(child, path, put_position(acc, path, span))
    {%{"not" => map}, acc}
  end

  defp node_map({:leaf, name, _field_span, op, value, span}, path, acc) do
    path = path <> "." <> name
    acc = acc |> put_position(path, span) |> check_op(name, op, path, span)
    {%{name => %{Atom.to_string(op) => wire_value(op, value)}}, acc}
  end

  defp wire_value(:between, {low, high}), do: %{"min" => low, "max" => high}
  defp wire_value(_op, value), do: value

  # A field that is unknown, or cannot take the form written, is named here
  # in the text's own terms, and the spec's problem for the same leaf is
  # suppressed. An unknown entity is left to `Spec.parse/1`, which reports
  # it before it reads a single field.
  defp check_op(%{entity: nil} = acc, _name, _op, _path, _span), do: acc

  defp check_op(acc, name, op, path, span) do
    case Model.resolve_field(acc.entity, name) do
      %Model.Field{ops: ops} = field when is_list(ops) ->
        if op in ops,
          do: acc,
          else: refuse_op(acc, field, name, op, path, span)

      nil ->
        refuse(acc, path, unknown_field(acc.entity, name), span)
    end
  end

  # A measure is the likeliest thing to be typed where a field belongs
  # (`ttft_ms > 500`): a condition narrows rows by their fields, and a
  # measure is only ever aggregated.
  defp unknown_field(entity, name) do
    measure = Enum.find(Model.measures(entity), &(Atom.to_string(&1.name) == name))
    suggestion = closest_field(entity, name)

    cond do
      measure ->
        "#{name} is a measure, not a field: aggregate it in | stats, " <>
          "such as #{hd(measure.aggs)}(#{name})"

      suggestion ->
        "#{entity} has no field #{name}; did you mean #{suggestion}?"

      true ->
        "#{entity} has no field #{name}"
    end
  end

  defp closest_field(entity, name) do
    entity
    |> Model.queryable_fields()
    |> Enum.map(&{Atom.to_string(&1.name), String.jaro_distance(Atom.to_string(&1.name), name)})
    |> Enum.filter(fn {_field, score} -> score >= 0.8 end)
    |> Enum.max_by(fn {_field, score} -> score end, fn -> {nil, 0} end)
    |> elem(0)
  end

  defp refuse_op(acc, field, name, op, path, span) do
    accepted =
      field.ops |> Enum.reject(&(&1 in [:neq, :nin])) |> Enum.map_join(", ", &form(name, &1))

    refuse(
      acc,
      path,
      "#{name} (#{field.type}) cannot be matched with #{form(name, op)}; it takes #{accepted}",
      span
    )
  end

  defp form(name, :eq), do: "#{name}:value"
  defp form(name, :neq), do: "not #{name}:value"
  defp form(name, :in), do: "#{name}:(a or b)"
  defp form(name, :nin), do: "not #{name}:(a or b)"
  defp form(name, :gt), do: "#{name} > n"
  defp form(name, :gte), do: "#{name} >= n"
  defp form(name, :lt), do: "#{name} < n"
  defp form(name, :lte), do: "#{name} <= n"
  defp form(name, :between), do: "#{name}:[low TO high]"
  defp form(name, :contains), do: "#{name}:*text*"
  defp form(name, :starts_with), do: "#{name}:text*"
  defp form(name, :exists), do: "#{name}:*"

  defp compile_range({map, acc}, range) when map_size(range) == 0, do: {map, acc}

  defp compile_range({map, acc}, range) do
    {time_range, span} =
      case range do
        %{since: {since, span}} = range -> since_range(since, Map.get(range, :until), span)
        %{until: {until, span}} -> {%{"to" => until}, span}
      end

    {Map.put(map, "time_range", time_range), put_position(acc, "time_range", span)}
  end

  defp since_range(since, until, span) do
    if window?(since) do
      case until do
        nil ->
          {%{"last" => since}, span}

        {_until, until_span} ->
          message = "until: bounds an absolute since:; since:#{since} already ends now"
          throw({:syntax, Problem.new("text", message, until_span)})
      end
    else
      range = %{"from" => since}
      {if(until, do: Map.put(range, "to", elem(until, 0)), else: range), span}
    end
  end

  # A window by any name the spec reads, or something shaped like one
  # (`3d`), so a mistyped window is reported as an unknown window rather
  # than as a time that does not parse.
  defp window?(value) do
    names = Spec.last_presets() ++ Enum.map(Filter.windows(), &Atom.to_string/1)
    value in names or Regex.match?(~r/^\d+[a-z]+$/, value)
  end

  defp compile_stages({map, acc}, stages), do: Enum.reduce(stages, {map, acc}, &compile_stage/2)

  defp compile_stage({:stats, %{aggs: aggs, groups: groups, by: by}, span}, {map, acc}) do
    acc = put_position(acc, "aggregate", span)
    acc = if by, do: put_position(acc, "group_by", by), else: acc

    {aggregate, acc} =
      aggs
      |> Enum.with_index()
      |> Enum.map_reduce(acc, fn {agg, i}, acc -> agg_map(agg, "aggregate[#{i}]", acc) end)

    {group_by, acc} =
      groups
      |> Enum.with_index()
      |> Enum.map_reduce(acc, fn {group, i}, acc ->
        {group_map(group), put_position(acc, "group_by[#{i}]", group.span)}
      end)

    {map |> put_list("aggregate", aggregate) |> put_list("group_by", group_by), acc}
  end

  defp compile_stage({:sort, items, span}, {map, acc}) do
    acc = put_position(acc, "order_by", span)

    {orders, acc} =
      items
      |> Enum.with_index()
      |> Enum.map_reduce(acc, fn {item, i}, acc ->
        {%{item.name => item.dir}, put_position(acc, "order_by[#{i}]", item.span)}
      end)

    {Map.put(map, "order_by", orders), acc}
  end

  defp compile_stage({key, value, span}, {map, acc}) when key in [:limit, :shape, :bins] do
    key = Atom.to_string(key)
    {Map.put(map, key, value), put_position(acc, key, span)}
  end

  defp put_list(map, _key, []), do: map
  defp put_list(map, key, list), do: Map.put(map, key, list)

  defp agg_map(%{name: name, measure: measure, as: alias, span: span}, path, acc) do
    acc = put_position(acc, path, span)

    {value, acc} =
      case {name, measure} do
        {rowwise, m} when rowwise in ["count", "error_rate"] and m in [nil, "*"] ->
          {true, acc}

        {rowwise, _measure} when rowwise in ["count", "error_rate"] ->
          {true, refuse(acc, path, "#{rowwise}() takes no measure; write #{rowwise}()", span)}

        {name, m} when m in [nil, "*"] ->
          if known_aggregation?(name),
            do:
              {nil,
               refuse(acc, path, "#{name}() needs a measure, such as #{name}(cost_usd)", span)},
            else: {true, acc}

        {_name, measure} ->
          {measure, acc}
      end

    map = %{name => value}
    {if(alias, do: Map.put(map, "as", alias), else: map), acc}
  end

  defp known_aggregation?(name),
    do: Enum.any?(Surface.aggregations(), &(Atom.to_string(&1) == name))

  defp group_map(%{time: grain}), do: %{"time" => grain}
  defp group_map(%{field: field}), do: field

  defp refuse(acc, path, message, span),
    do: %{
      acc
      | problems: [Problem.new(path, message, span) | acc.problems],
        suppress: [path | acc.suppress]
    }

  defp put_position(acc, path, span), do: %{acc | positions: Map.put(acc.positions, path, span)}

  ## Validating through the spec

  @doc "Checks a parsed query against the published spec and locates errors in the original text."
  @spec validate(query :: map()) :: {:ok, Spec.t(), Text.positions()} | {:error, [Problem.t()]}
  def validate(query) do
    {map, acc} = compile(query)

    case {Spec.parse(map), Enum.reverse(acc.problems)} do
      {{:ok, spec}, []} ->
        {:ok, spec, acc.positions}

      {{:ok, _spec}, problems} ->
        {:error, Enum.sort_by(problems, &span_start/1)}

      {{:error, spec_problems}, problems} ->
        spec_problems =
          spec_problems
          |> Enum.reject(&(&1.path in acc.suppress))
          |> locate(acc.positions)

        {:error, Enum.sort_by(problems ++ spec_problems, &span_start/1)}
    end
  catch
    {:syntax, %Problem{} = problem} -> {:error, [problem]}
  end

  defp span_start(%Problem{span: {start, _stop}}), do: start
  defp span_start(%Problem{span: nil}), do: 0
end
