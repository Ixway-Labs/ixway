defmodule IxwayWeb.PeriodDelta do
  @moduledoc """
  A stat tile's change against the previous window of the same length, as
  `IxwayWeb.DashboardMetrics.stat/1`'s `delta` attr draws it.

  The input is `Ixway.Org.delta/2`'s `%{current, previous, change}`. A change
  that cannot be computed — an unbounded window, a figure unknown on either
  side — draws nothing, so the tile reads as a bare figure rather than as a
  comparison with an invented zero. `good` is the direction that is better
  for the figure: `:down` for spend, `:up` for savings.
  """

  @type delta :: %{value: String.t(), direction: :up | :down, good: :up | :down}

  @doc "Formats the change for a stat tile and omits unavailable comparisons."
  @spec tile(
          delta :: %{current: term(), previous: term(), change: float() | nil} | nil,
          good :: :up | :down
        ) :: delta() | nil
  def tile(%{change: change}, good) when is_float(change) do
    direction = if change >= 0, do: :up, else: :down
    sign = if change >= 0, do: "+", else: "−"

    %{
      value: "#{sign}#{Float.round(abs(change) * 100, 1)}% vs previous",
      direction: direction,
      good: good
    }
  end

  def tile(%{previous: previous, current: current}, good)
      when previous in [nil, 0] and not is_nil(current) do
    if zero?(current), do: nil, else: %{value: "new vs previous", direction: :up, good: good}
  end

  def tile(_delta, _good), do: nil

  defp zero?(%Decimal{} = value), do: Decimal.equal?(value, 0)
  defp zero?(value), do: value == 0
end
