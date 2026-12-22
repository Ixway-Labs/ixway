defmodule IxwayWeb.Me.SharedTest do
  # Pure display calculations need neither a logged-in session nor four
  # people's traffic. The LiveView tests retain the custody boundaries.
  use ExUnit.Case, async: true

  alias IxwayWeb.Me.Shared

  defp summary(current, previous, unpriced \\ {0, 0}) do
    %{
      current: Map.put(current, :unpriced, elem(unpriced, 0)),
      previous: Map.put(previous, :unpriced, elem(unpriced, 1))
    }
  end

  test "the period delta is the shared one-decimal change against the previous window" do
    s = summary(%{requests: 8}, %{requests: 4})

    assert %{value: "+100.0% vs previous", direction: :up, good: :up} =
             Shared.period_delta(s, :requests, :up)

    s = summary(%{spend: Decimal.new("1")}, %{spend: Decimal.new("3")})

    assert %{value: "−66.7% vs previous", direction: :down, good: :down} =
             Shared.period_delta(s, :spend, :down)
  end

  test "nothing earlier to compare with draws no delta" do
    assert Shared.period_delta(summary(%{requests: 0}, %{requests: 0}), :requests, :up) == nil

    assert %{value: "new vs previous"} =
             Shared.period_delta(summary(%{requests: 5}, %{requests: 0}), :requests, :up)
  end

  test "a money change is withheld unless both windows are wholly priced" do
    cur = %{spend: Decimal.new("2"), saved: Decimal.new("1")}
    prev = %{spend: Decimal.new("1"), saved: Decimal.new("1")}

    assert Shared.period_delta(summary(cur, prev, {1, 0}), :spend, :down) == nil
    assert Shared.period_delta(summary(cur, prev, {0, 2}), :saved, :up) == nil

    assert %{value: "+100.0% vs previous"} =
             Shared.period_delta(summary(cur, prev), :spend, :down)

    # a count is comparable whatever the pricing
    counts = summary(%{requests: 2}, %{requests: 1}, {3, 3})
    assert %{value: "+100.0% vs previous"} = Shared.period_delta(counts, :requests, :up)
  end
end
