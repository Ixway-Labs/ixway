defmodule Ixway.Pricing.TierRatesTest do
  use ExUnit.Case, async: true

  alias Ixway.Pricing.TierRates
  alias Ixway.Pricing.TierRates.Tier

  @moduletag obligation: "pricing.tiers"

  defp line(usage_type, tokens, usd, extra \\ %{}) do
    Map.merge(%{"usage_type" => usage_type, "tokens" => tokens, "usd" => usd}, extra)
  end

  describe "build/1" do
    @tag scenario: "absent"
    test "no lines means no known rates" do
      assert TierRates.build(nil) == %{}
      assert TierRates.build([]) == %{}
    end

    @tag scenario: "decimal"
    test "unit is usd over tokens, as Decimal" do
      tiers =
        TierRates.build([line("input", 1_000, "0.003"), line("cache_write_1h", 500, "0.003")])

      assert %Tier{tokens: 1_000, unit: unit} = tiers["input"]
      assert Decimal.equal?(unit, Decimal.new("0.000003"))
      assert Decimal.equal?(tiers["cache_write_1h"].usd, Decimal.new("0.003"))
      assert Decimal.equal?(tiers["cache_write_1h"].unit, Decimal.new("0.000006"))
    end

    @tag scenario: "tariff"
    test "a recorded tariff wins over usd / tokens" do
      tiers = TierRates.build([line("output", 10, "0.0002", %{"usd_per_million" => "25.00"})])
      assert Decimal.equal?(tiers["output"].unit, Decimal.new("0.000025"))
    end

    @tag scenario: "weighted"
    test "repeated marginal bands and sampling iterations use the weighted rate of all lines" do
      lines = [
        line("input", 200_000, "0.4", %{"usd_per_million" => "2", "iteration_index" => 0}),
        line("input", 1, "0.000004", %{"usd_per_million" => "4", "iteration_index" => 0}),
        line("input", 100_000, "0.2", %{"usd_per_million" => "2", "iteration_index" => 1})
      ]

      for order <- [lines, Enum.reverse(lines)] do
        assert %Tier{tokens: 300_001, usd: usd, unit: unit} = TierRates.build(order)["input"]
        assert Decimal.equal?(usd, "0.600004")
        assert Decimal.equal?(unit, Decimal.div(usd, 300_001))
      end

      assert %Tier{tokens: 300_002, usd: nil, unit: nil} =
               TierRates.build([line("input", 1, nil) | lines])["input"]
    end

    @tag scenario: "unpriced"
    test "a tier with tokens but no price stays unpriced, never zero" do
      tiers = TierRates.build([line("cache_read", 5_000, nil)])
      assert %Tier{tokens: 5_000, usd: nil, unit: nil} = tiers["cache_read"]
    end

    @tag scenario: "compaction"
    test "compaction charges stay outside visible-message estimates and ambiguous cache coverage abstains" do
      lines = [
        line("input", 100, "0.001", %{"iteration_type" => "message"}),
        line("cache_read", 50, "0.0001", %{"iteration_type" => "message"}),
        line("output", 3, "0.03", %{"iteration_type" => "message"}),
        line("cache_read", 700, "0.01", %{"iteration_type" => "compaction"}),
        line("output", 70, "0.02", %{"iteration_type" => "compaction"})
      ]

      message = TierRates.build(lines, %{"cache_read_tokens" => 50})
      assert message["cache_read"].tokens == 50
      assert message["output"].tokens == 3
      assert {:ok, ratio} = TierRates.cache_read_ratio(message)
      assert Decimal.equal?(ratio, "0.2")

      ambiguous = TierRates.build(lines, %{"cache_read_tokens" => 750})
      assert Map.keys(ambiguous) == ["output"]
      assert TierRates.cache_read_ratio(ambiguous) == :unknown
    end

    @tag scenario: "zero"
    test "zero tokens yield no unit" do
      assert %Tier{unit: nil} = TierRates.build([line("input", 0, "0")])["input"]
    end
  end

  describe "cache_read_ratio/1" do
    @tag scenario: "discount"
    test "0.1x read pricing" do
      tiers =
        TierRates.build([line("input", 1_000_000, "3.00"), line("cache_read", 1_000_000, "0.30")])

      assert {:ok, ratio} = TierRates.cache_read_ratio(tiers)
      assert Decimal.equal?(ratio, Decimal.new("0.1"))
    end

    @tag scenario: "volume"
    test "0.05x read pricing, whatever the token counts" do
      tiers =
        TierRates.build([line("input", 1_000, "0.005"), line("cache_read", 1_000, "0.00025")])

      assert {:ok, ratio} = TierRates.cache_read_ratio(tiers)
      assert Decimal.equal?(ratio, Decimal.new("0.05"))
    end

    @tag scenario: "incomplete"
    test "unknown when either meter is absent or unpriced" do
      assert TierRates.cache_read_ratio(%{}) == :unknown
      assert TierRates.cache_read_ratio(TierRates.build([line("input", 10, "1")])) == :unknown

      assert TierRates.cache_read_ratio(
               TierRates.build([line("input", 10, "1"), line("cache_read", 10, nil)])
             ) == :unknown

      assert TierRates.cache_read_ratio(
               TierRates.build([
                 line("input", 10, "1"),
                 line("cache_read", 10, nil, %{"usd_per_million" => "2"})
               ])
             ) == :unknown
    end
  end

  @tag scenario: "partial"
  test "partial pricing and incomplete token counts remain independent in either order" do
    lines = [line("input", 7, "0.02"), line("input", nil, "0.01")]

    for order <- [lines, Enum.reverse(lines)] do
      assert %Tier{tokens: nil, usd: usd, unit: nil} = TierRates.build(order)["input"]
      assert Decimal.equal?(usd, "0.03")
    end

    tiers = TierRates.build([line("input", 4, "0"), line("cache_read", 1, "0.01")])
    assert TierRates.cache_read_ratio(tiers) == :unknown
  end
end
