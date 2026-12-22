defmodule Ixway.Query.Viz do
  @moduledoc """
  Which chart answers a spec (docs/design-system.md#information-density-and-chart-choice, rule R2),
  decided from the spec's shape, group keys and measures alone, never from a
  result. The question picks the chart:

  | The spec | `:auto` picks |
  |---|---|
  | a time key, nothing else, any measure | `:line` |
  | a time key and one other key, additive measures | `:stacked` |
  | a time key and one other key, a non-additive measure | `:line` (series are never summed) |
  | one non-time key, `shape: pie`, additive first measure | `:donut` |
  | one non-time key, any other shape | `:bar` |
  | no key, two or more keys, or a plain table | `:table` |

  A stacked or donut chart is a sum, so it is never chosen for a non-additive
  measure and an explicit request for one is refused with a `Problem`, as is
  a `:line` with no time key or a `:bar` with no key to bar by. A request
  for `:table` is always honoured: the table is the one form that adds
  nothing.
  """

  alias Ixway.Query.{Honesty, Problem, Spec}

  @vizzes ~w(auto line stacked bar donut table)a

  @type viz :: :line | :stacked | :bar | :donut | :table

  @doc "Every visualization a widget may ask for."
  @spec vizzes() :: [atom()]
  def vizzes, do: @vizzes

  @doc """
  The chart for a spec and a requested visualization (`:auto` or one of
  `vizzes/0`, as an atom or string).
  """
  @spec choose(spec :: Spec.t(), requested :: atom() | String.t()) ::
          {:ok, viz()} | {:error, Problem.t()}
  def choose(%Spec{} = spec, requested) do
    case cast(requested) do
      nil -> {:error, Problem.new("viz", "one of " <> Enum.join(@vizzes, ", "))}
      :auto -> {:ok, auto(spec)}
      :table -> {:ok, :table}
      viz -> check(spec, viz)
    end
  end

  defp cast(requested) when requested in @vizzes, do: requested

  defp cast(requested) when is_binary(requested),
    do: Enum.find(@vizzes, &(Atom.to_string(&1) == requested))

  defp cast(_other), do: nil

  defp auto(%Spec{} = spec) do
    case keys(spec) do
      {true, 0} -> :line
      {true, 1} -> if additive?(spec), do: :stacked, else: :line
      {false, 1} -> if spec.shape == :pie and additive?(spec), do: :donut, else: :bar
      _other -> :table
    end
  end

  defp check(spec, viz) do
    case {viz, keys(spec)} do
      {:line, {true, dims}} when dims <= 1 ->
        {:ok, :line}

      {:line, _} ->
        refuse("line needs a time key and at most one other key")

      {:bar, {false, 1}} ->
        {:ok, :bar}

      {:bar, _} ->
        refuse("bar needs exactly one non-time key")

      {:stacked, {true, 1}} ->
        additive_or_refuse(spec, :stacked)

      {:donut, {false, 1}} ->
        additive_or_refuse(spec, :donut)

      {:stacked, _} ->
        refuse("stacked needs a time key and one other key")

      {:donut, _} ->
        refuse("donut needs exactly one non-time key")
    end
  end

  defp additive_or_refuse(spec, viz) do
    if additive?(spec),
      do: {:ok, viz},
      else:
        refuse(
          "#{viz} sums its parts, and #{non_additive_names(spec)} is not additive; use line, bar or table"
        )
  end

  defp refuse(message), do: {:error, Problem.new("viz", message)}

  # {has a time key, number of other keys}
  defp keys(%Spec{group_by: keys}) do
    {time, other} = Enum.split_with(keys, &match?({:time, _}, &1))
    {time != [], length(other)}
  end

  defp facts(%Spec{aggregate: aggregate, from: entity}),
    do: aggregate |> Enum.with_index() |> Enum.map(&Honesty.fact(entity, &1))

  defp additive?(spec) do
    facts = facts(spec)
    facts != [] and Enum.all?(facts, & &1.summable?)
  end

  defp non_additive_names(spec),
    do: spec |> facts() |> Enum.reject(& &1.summable?) |> Enum.map_join(", ", & &1.as)
end
