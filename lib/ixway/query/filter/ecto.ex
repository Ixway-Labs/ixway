defmodule Ixway.Query.Filter.Ecto do
  @moduledoc """
  Composes an `Ixway.Query.Filter` onto an Ecto query over named bindings.

  The one place a filter becomes SQL. Every clause is a `dynamic/2` over the
  binding `Ixway.Query.Bindings` names for the field, folded with the tree's
  own `and`/`or`/`not`, and the time range becomes `time >= from and time <
  to` on the dashboard's time column. Nothing user-supplied is ever
  interpolated as a column, operator or fragment: the filter names fields,
  the bindings name columns, and the two are joined here by lookup.

  A plain-column binding compiles through `clause/4`; a computed binding
  calls the function the bindings name; a correlated binding wraps the
  function's subquery in `EXISTS` — or `NOT EXISTS` of its positive form
  for `neq`, `nin` and `exists false` (`Ixway.Query.Bindings` says why).

  Two failure modes, deliberately different in volume. A field the bindings
  do not carry, or a binding the query did not declare, raises — a page
  asked for a dimension its query cannot answer, which is a development
  error to fix before shipping. A URL param the page cannot apply never
  reaches here: `IxwayWeb.Filters.parse/3` parks it in `filter.invalid`.
  """

  import Ecto.Query

  alias Ixway.Query.{Bindings, Filter}

  @doc """
  The query narrowed to the filter. `now` anchors a relative window.
  """
  @spec apply(
          query :: Ecto.Queryable.t(),
          filter :: Filter.t(),
          bindings :: Bindings.t(),
          now :: DateTime.t()
        ) :: Ecto.Query.t()
  def apply(query, %Filter{} = filter, %Bindings{} = bindings, now \\ DateTime.utc_now()) do
    query = Ecto.Queryable.to_query(query)

    query
    |> apply_time(filter, bindings, now)
    |> apply_clauses(filter, bindings)
  end

  @doc """
  The query narrowed to the filter's clauses only, its time range left
  alone — for a reader that has already resolved the range to bounds of its
  own (a statement that names its period) and must not bound twice against
  a second `now`.
  """
  @spec apply_clauses(
          query :: Ecto.Queryable.t(),
          filter :: Filter.t(),
          bindings :: Bindings.t()
        ) :: Ecto.Query.t()
  def apply_clauses(query, %Filter{} = filter, %Bindings{} = bindings) do
    query = Ecto.Queryable.to_query(query)

    filter
    |> Filter.fields()
    |> Enum.each(&check_binding!(query, bindings, &1))

    apply_where(query, filter.where, bindings)
  end

  defp check_binding!(query, bindings, field) do
    case Bindings.column(bindings, field) do
      nil ->
        raise ArgumentError,
              "filter field #{inspect(field)} is not bound by the #{inspect(bindings.name)} " <>
                "dashboard — add it to Ixway.Query.Bindings or drop it from the page's dims"

      binding ->
        named = Bindings.required_binding(binding)

        unless has_named_binding?(query, named) do
          raise ArgumentError,
                "filter field #{inspect(field)} needs the #{inspect(named)} binding, " <>
                  "which this query does not declare (`as: #{inspect(named)}`)"
        end
    end
  end

  defp apply_time(query, filter, bindings, now) do
    {binding, column} = bindings.time

    unless is_nil(filter.time_range) or has_named_binding?(query, binding) do
      raise ArgumentError,
            "the time range needs the #{inspect(binding)} binding, which this query does not declare"
    end

    {from, to} = Filter.time_bounds(filter, now)

    query
    |> then(fn q ->
      if from, do: where(q, [{^binding, r}], field(r, ^column) >= ^from), else: q
    end)
    |> then(fn q -> if to, do: where(q, [{^binding, r}], field(r, ^column) < ^to), else: q end)
  end

  defp apply_where(query, nil, _bindings), do: query
  defp apply_where(query, node, bindings), do: where(query, ^to_dynamic(node, bindings))

  defp to_dynamic({:and, children}, bindings) do
    children
    |> Enum.map(&to_dynamic(&1, bindings))
    |> Enum.reduce(fn clause, acc -> dynamic(^acc and ^clause) end)
  end

  defp to_dynamic({:or, children}, bindings) do
    children
    |> Enum.map(&to_dynamic(&1, bindings))
    |> Enum.reduce(fn clause, acc -> dynamic(^acc or ^clause) end)
  end

  defp to_dynamic({:not, node}, bindings), do: dynamic(not (^to_dynamic(node, bindings)))

  defp to_dynamic(leaf, bindings) do
    case Filter.expand_context_members(leaf) do
      ^leaf -> leaf_dynamic(leaf, bindings)
      tree -> to_dynamic(tree, bindings)
    end
  end

  defp leaf_dynamic({field, op, value}, bindings) do
    case Bindings.column(bindings, field) do
      {binding, column} ->
        clause(op, binding, column, value)

      %{clause: {module, function}, binding: binding} ->
        Kernel.apply(module, function, [binding, field, op, value])

      %{exists: {module, function, args}} ->
        exists_clause(module, function, args, op, value)
    end
  end

  # A negative operator on a correlated field is the absence of its positive
  # form: no row of the entity's satisfies it, rather than some row of the
  # entity's fails it.
  defp exists_clause(module, function, args, op, value) do
    case positive(op, value) do
      {:not, op, value} ->
        dynamic(not exists(subquery(Kernel.apply(module, function, args ++ [op, value]))))

      {op, value} ->
        dynamic(exists(subquery(Kernel.apply(module, function, args ++ [op, value]))))
    end
  end

  defp positive(:neq, value), do: {:not, :eq, value}
  defp positive(:nin, values), do: {:not, :in, values}
  defp positive(:exists, false), do: {:not, :exists, true}
  defp positive(op, value), do: {op, value}

  @doc """
  The dynamic for one operator on one column of one named binding — what a
  plain-column binding compiles to, exposed for the correlated scopes that
  apply the same operator inside their subquery.
  """
  @spec clause(op :: Filter.op(), binding :: atom(), column :: atom(), value :: term()) ::
          Ecto.Query.dynamic_expr()
  def clause(:eq, b, c, v), do: dynamic([{^b, r}], field(r, ^c) == ^v)
  def clause(:neq, b, c, v), do: dynamic([{^b, r}], field(r, ^c) != ^v)
  def clause(:in, b, c, v), do: dynamic([{^b, r}], field(r, ^c) in ^v)
  def clause(:nin, b, c, v), do: dynamic([{^b, r}], field(r, ^c) not in ^v)
  def clause(:gt, b, c, v), do: dynamic([{^b, r}], field(r, ^c) > ^v)
  def clause(:gte, b, c, v), do: dynamic([{^b, r}], field(r, ^c) >= ^v)
  def clause(:lt, b, c, v), do: dynamic([{^b, r}], field(r, ^c) < ^v)
  def clause(:lte, b, c, v), do: dynamic([{^b, r}], field(r, ^c) <= ^v)

  def clause(:between, b, c, {min, max}) do
    [min && clause(:gte, b, c, min), max && clause(:lte, b, c, max)]
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce(fn clause, acc -> dynamic(^acc and ^clause) end)
  end

  def clause(:exists, b, c, true), do: dynamic([{^b, r}], not is_nil(field(r, ^c)))
  def clause(:exists, b, c, false), do: dynamic([{^b, r}], is_nil(field(r, ^c)))

  def clause(:contains, b, c, v),
    do: dynamic([{^b, r}], ilike(field(r, ^c), ^("%" <> escape(v) <> "%")))

  def clause(:starts_with, b, c, v),
    do: dynamic([{^b, r}], ilike(field(r, ^c), ^(escape(v) <> "%")))

  @doc "A text operator's ILIKE pattern: the reader's text is data, so a literal `%` or `_` matches itself."
  @spec pattern(op :: :contains | :starts_with, text :: String.t()) :: String.t()
  def pattern(:contains, text), do: "%" <> escape(text) <> "%"
  def pattern(:starts_with, text), do: escape(text) <> "%"

  defp escape(text), do: String.replace(text, ~r/[\\%_]/, "\\\\\\0")
end
