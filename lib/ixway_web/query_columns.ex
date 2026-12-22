defmodule IxwayWeb.QueryColumns do
  @moduledoc """
  A query result's columns as a reader sees them, for every place that draws
  one: Data Explorer, a dashboard widget, a pinned query and Ask.

  Each column keeps its schema `name` — the sort field, the row key, the
  export column and the name a typed query uses — and gains:

    * `label`, its reader-facing header from `IxwayWeb.Terms.query_column/2`
      (`"Spend"`, `"TTFT p95"`, `"Model"`);
    * `unit: :unit_usd` for a mean, percentile or extreme of money, which is
      the cost of one request and reads at four decimals; a total stays at
      cents;
    * `axis` for a stored enum dimension, so its values read by their
      `IxwayWeb.Terms` labels.

  Presentation only: nothing here changes what a column holds.
  """

  alias Ixway.Query.Model
  alias IxwayWeb.Terms

  @typedoc "A query result, or a fixture with only its columns."
  @type result :: %{required(:columns) => [map()], optional(atom()) => term()}

  @doc "The result's columns with their labels, unit money and enum axes."
  @spec display(result :: result()) :: [map()]
  def display(%{spec: %{from: _entity} = spec, columns: columns}) do
    per_request = per_request_money(spec, columns)

    Enum.map(columns, fn column ->
      column
      |> Map.put(:label, Terms.query_column(spec, column))
      |> unit_money(per_request)
      |> put_axis(spec)
    end)
  end

  # A result without its question (a hand-built fixture) keeps its names.
  def display(%{columns: columns}),
    do: Enum.map(columns, &Map.put_new(&1, :label, &1.name))

  @doc "The measure columns of `display/1`, in order."
  @spec measures(result :: result()) :: [map()]
  def measures(result), do: result |> display() |> Enum.filter(&(&1.kind == :measure))

  @doc """
  The question in words: the answer's title and its chart's accessible name
  (`IxwayWeb.Terms.query_title/1`).
  """
  @spec title(spec :: map()) :: String.t()
  def title(spec), do: Terms.query_title(spec)

  @doc """
  A dimension value as a chart's part label: an enum value by its `Terms`
  label, a boolean as Yes / No, a missing value as `—`, anything else as
  itself.
  """
  @spec value_label(column :: map() | nil, value :: term()) :: String.t()
  def value_label(_column, nil), do: "—"
  def value_label(%{type: :boolean}, true), do: "Yes"
  def value_label(%{type: :boolean}, false), do: "No"

  def value_label(%{type: :enum} = column, value) when is_binary(value),
    do: Terms.label(Map.get(column, :axis), value)

  def value_label(_column, value), do: to_string(value)

  # The names of the money columns whose aggregate is not a sum.
  defp per_request_money(%{aggregate: aggregate}, columns) do
    for %{agg: agg, as: name} <- aggregate,
        agg != :sum,
        Enum.any?(columns, &(&1.name == name and &1.unit == :usd)),
        into: MapSet.new(),
        do: name
  end

  defp per_request_money(_spec, _columns), do: MapSet.new()

  defp unit_money(column, per_request) do
    if MapSet.member?(per_request, column.name), do: %{column | unit: :unit_usd}, else: column
  end

  defp put_axis(%{kind: :dimension, type: :enum, field: field} = column, %{from: entity})
       when not is_nil(field) do
    case Model.resolve_field(entity, to_string(field)) do
      %Model.Field{} = declared -> Map.put(column, :axis, Terms.axis(declared))
      nil -> column
    end
  end

  defp put_axis(column, _spec), do: column
end
