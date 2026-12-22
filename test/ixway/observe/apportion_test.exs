defmodule Ixway.Observe.ApportionTest do
  @moduledoc """
  The sum-to-truth invariant, tested as a property rather than by example.

  Everything the attribution layer claims rests on one guarantee: the parts sum
  exactly to the whole. Component counts are estimates and the design accepts
  that — what it does not accept is estimates that disagree with the bill in
  aggregate. So the error is confined to intra-span splits: the flame graph can
  be wrong about which of two blocks cost more, and can never be wrong about
  what the request cost.

  Example-based tests would miss the cases that actually break this — a budget
  smaller than the component count, every weight zero, weights that floor to a
  large collective remainder. Those are generated here.
  """

  use ExUnit.Case, async: true

  alias Ixway.Observe.Apportion

  # Deterministic generation: a seeded LCG rather than a property library, so a
  # failure is reproducible from the printed seed without a new dependency.
  defp generated(count) do
    Enum.map_reduce(1..count, 12_345, fn _index, seed ->
      seed = rem(seed * 1_103_515_245 + 12_345, 2_147_483_648)
      budget = rem(seed, 200_000)
      weight_count = 1 + rem(div(seed, 7), 40)

      weights =
        Enum.map(1..weight_count, fn index ->
          rem(seed * index + index * 31, 5_000)
        end)

      {{budget, weights}, seed}
    end)
    |> elem(0)
  end

  describe "the sum invariant" do
    test "holds over generated budgets and weights" do
      for {budget, weights} <- generated(400) do
        parts = Apportion.split(budget, weights)

        assert Enum.sum(parts) == budget,
               "budget #{budget} over #{length(weights)} weights summed to #{Enum.sum(parts)}"

        assert length(parts) == length(weights)
        assert Enum.all?(parts, &(&1 >= 0))
      end
    end

    test "holds when every weight is zero" do
      # A span of empty blocks still cost real tokens. Dropping them would
      # break the invariant; giving them all to the first component would
      # invent a ranking the data does not support.
      parts = Apportion.split(1000, [0, 0, 0])

      assert Enum.sum(parts) == 1000
      assert parts == [334, 333, 333]
    end

    test "holds when the budget is smaller than the component count" do
      # Most components get nothing, and which ones is decided by weight
      # rather than by iteration order.
      parts = Apportion.split(2, [1, 50, 1, 100])

      assert Enum.sum(parts) == 2
      assert Enum.at(parts, 3) == 1
      assert Enum.at(parts, 1) == 1
    end

    test "holds for a budget of one" do
      parts = Apportion.split(1, [10, 10, 10])
      assert Enum.sum(parts) == 1
    end
  end

  describe "proportionality" do
    test "a larger weight never receives less than a smaller one" do
      parts = Apportion.split(1000, [1, 10, 100, 1000])
      assert parts == Enum.sort(parts)
    end

    test "a single component takes everything" do
      assert Apportion.split(777, [42]) == [777]
      assert Apportion.split(777, [0]) == [777]
    end

    test "fractional ties resolve in input order with unsorted and negative weights" do
      assert Apportion.split(2, [1, 3, -1, 3, 3, 1]) == [0, 1, 0, 1, 0, 0]
      assert Apportion.split(8, [3, 0, 1]) == [6, 0, 2]
    end

    test "equal weights split as evenly as integers allow" do
      parts = Apportion.split(10, [5, 5, 5])
      assert Enum.sum(parts) == 10
      assert Enum.max(parts) - Enum.min(parts) <= 1
    end
  end

  describe "determinism" do
    test "the same input always produces the same output" do
      # Ties are broken by position rather than by map ordering, so the result
      # is a pure function of the input. Without this, re-deriving a request
      # would silently move tokens between blocks.
      weights = [3, 3, 3, 3, 3, 3, 3]

      first = Apportion.split(11, weights)
      assert Enum.all?(1..20, fn _attempt -> Apportion.split(11, weights) == first end)
    end

    test "ties go to the earlier position" do
      # 10 over four equal weights: two components get the spare tokens, and
      # it is the first two.
      assert Apportion.split(10, [1, 1, 1, 1]) == [3, 3, 2, 2]
    end
  end

  describe "degenerate input" do
    @tag :regression
    test "a positive budget across no components is refused, not silently lost" do
      # This used to return [] and was asserted as correct "degenerate input"
      # handling. It is the module's own sum-to-truth invariant violated — 100
      # tokens in, 0 out — and two callers were relying on it, dropping real
      # billed tokens on every request that hit their empty-list path.
      assert_raise ArgumentError, ~r/without losing it/, fn ->
        Apportion.split(100, [])
      end
    end

    test "a zero budget across no components is fine" do
      # Nothing to place and nowhere to place it. Only the lossy case is loud.
      assert Apportion.split(0, []) == []
    end

    test "a zero or negative budget yields zeros" do
      assert Apportion.split(0, [1, 2]) == [0, 0]
      assert Apportion.split(-5, [1, 2]) == [0, 0]
    end

    test "negative weights are floored to zero rather than inverting a share" do
      parts = Apportion.split(100, [-10, 10])

      assert Enum.sum(parts) == 100
      assert Enum.all?(parts, &(&1 >= 0))
    end
  end
end
