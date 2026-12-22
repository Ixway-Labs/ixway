defmodule IxwayWeb.MetricTest do
  use ExUnit.Case, async: true
  alias IxwayWeb.Metric

  test "compact counts retain their exact source and carry across unit boundaries" do
    for {value, text, exact} <- [
          {0, "0", "0"},
          {999, "999", "999"},
          {1_000, "1k", "1,000"},
          {2_560_001, "2.56M", "2,560,001"},
          {999_999, "1M", "999,999"},
          {-12_345, "-12.35k", "-12,345"},
          {1_000_000_000, "1B", "1,000,000,000"}
        ] do
      assert Metric.display(value, :count) == %{text: text, exact: exact}
    end
  end

  test "money uses decimal rounding without changing source precision or inventing zero" do
    assert Metric.display(Decimal.new("12.34567"), :money) == %{
             text: "$12.35",
             exact: "$12.34567"
           }

    assert Metric.display(Decimal.new("1.230"), :money) == %{text: "$1.23", exact: "$1.230"}
    assert Metric.display(Decimal.new("12345.678"), :money).text == "$12,345.68"
    assert Metric.display(nil, :money).text == "—"
  end

  # The tile used to round upward ("~$0.01") while the table beneath it
  # printed the bound: one amount, two readings.
  @tag :regression
  test "a headline reads a sub-cent amount exactly as the table beneath it does" do
    for amount <- ["0.004", "-0.004", "12.341", "0", "1214.8778", "-1214.8778"] do
      decimal = Decimal.new(amount)
      assert Metric.display(decimal, :money).text == Metric.money(decimal)
      assert Metric.display(decimal, :unit_money).text == Metric.money(decimal, unit: true)
    end

    assert Metric.display(Decimal.new("0.004"), :money) == %{text: "<$0.01", exact: "$0.004"}
    assert Metric.display(Decimal.new("-0.004"), :money) == %{text: "−<$0.01", exact: "−$0.004"}
    assert Metric.display(Decimal.new("12.341"), :money).text == "$12.34"
    assert Metric.display(nil, :unit_money).text == "—"
  end

  describe "usd/1 (legacy, no dollar sign)" do
    test "keeps its contract for callers that prepend their own $" do
      assert Metric.usd(Decimal.new("0")) == "0.00"
      assert Metric.usd(Decimal.new("-0.004")) == "-<0.01"
      assert Metric.usd(Decimal.new("0.004")) == "<0.01"
      assert Metric.usd(Decimal.new("-1234.567")) == "-1,234.57"
      assert Metric.usd("not a number") == "not a number"
    end
  end

  describe "money/2" do
    test "paid money reads to the cent with its dollar sign and grouped dollars" do
      assert Metric.money(Decimal.new("1234567.891")) == "$1,234,567.89"
      assert Metric.money(Decimal.new("999.99")) == "$999.99"
      assert Metric.money(Decimal.new("1000")) == "$1,000.00"
      assert Metric.money(Decimal.new("0.005")) == "$0.01"
      assert Metric.money(Decimal.new("1.5E+1")) == "$15.00"
    end

    # "$-12.30" put the sign inside the amount with an ASCII hyphen; the rule
    # is a true minus before the dollar sign.
    @tag :regression
    test "a negative amount takes a true minus before the dollar sign" do
      assert Metric.money(Decimal.new("-12.3")) == "−$12.30"
      assert Metric.money(Decimal.new("-1234567.891")) == "−$1,234,567.89"
      assert Metric.money(-12.3) == "−$12.30"
      refute Metric.money(Decimal.new("-12.3")) =~ "-"
    end

    # "$<0.01" put the bound inside the amount; it is "<$0.01".
    @tag :regression
    test "a real amount that rounds to zero is the bound outside the dollar sign" do
      assert Metric.money(Decimal.new("0.004999")) == "<$0.01"
      assert Metric.money(Decimal.new("0.000001")) == "<$0.01"
      assert Metric.money(Decimal.new("-0.004")) == "−<$0.01"

      for amount <- ["0.004", "-0.004", "0.00004"], unit <- [false, true] do
        refute Metric.money(Decimal.new(amount), unit: unit) =~ "$<"
      end
    end

    test "only a measured zero is zero; nothing priced is an em dash" do
      assert Metric.money(Decimal.new("0")) == "$0.00"
      assert Metric.money(Decimal.new("-0.000")) == "$0.00"
      assert Metric.money(0) == "$0.00"
      assert Metric.money(0.0) == "$0.00"
      assert Metric.money(nil) == "—"
      assert Metric.money(nil, unit: true) == "—"
    end

    test "integers, floats and numeric strings read as the same amount; other text is left alone" do
      assert Metric.money(3) == "$3.00"
      assert Metric.money(2383.808) == "$2,383.81"
      assert Metric.money("2383.8080") == "$2,383.81"
      assert Metric.money("-0.001") == "−<$0.01"
      assert Metric.money("see contract") == "see contract"
    end

    test "unit money reads to four decimals with its own bound" do
      assert Metric.money(Decimal.new("0.047412"), unit: true) == "$0.0474"
      assert Metric.money(Decimal.new("0.00005"), unit: true) == "$0.0001"
      assert Metric.money(Decimal.new("0.000049"), unit: true) == "<$0.0001"
      assert Metric.money(Decimal.new("-0.000049"), unit: true) == "−<$0.0001"
      assert Metric.money(Decimal.new("-0.0474"), unit: true) == "−$0.0474"
      assert Metric.money(Decimal.new("1234.5"), unit: true) == "$1,234.5000"
      assert Metric.money(0, unit: true) == "$0.0000"
      assert Metric.money("0.0474", unit: true) == "$0.0474"
      assert Metric.money(0.0474, unit: true) == "$0.0474"
      assert Metric.money(Decimal.new("0.047412"), unit: false) == "$0.05"
    end
  end

  describe "signed_money/2" do
    test "a delta carries its direction; zero has none" do
      assert Metric.signed_money(Decimal.new("1.2")) == "+$1.20"
      assert Metric.signed_money(Decimal.new("-1.2")) == "−$1.20"
      assert Metric.signed_money(Decimal.new("-1234.5")) == "−$1,234.50"
      assert Metric.signed_money(Decimal.new("0.001")) == "+<$0.01"
      assert Metric.signed_money(Decimal.new("-0.001")) == "−<$0.01"
      assert Metric.signed_money(Decimal.new("0")) == "$0.00"
      assert Metric.signed_money(nil) == "—"
    end

    test "accepts the same inputs and unit precision as money/2" do
      assert Metric.signed_money(2) == "+$2.00"
      assert Metric.signed_money(-0.5) == "−$0.50"
      assert Metric.signed_money("0.0474", unit: true) == "+$0.0474"
      assert Metric.signed_money(0, unit: true) == "$0.0000"
      assert Metric.signed_money("n/a") == "n/a"
    end
  end

  describe "delimit/1" do
    test "groups integers, whole floats and Decimals alike" do
      assert Metric.delimit(0) == "0"
      assert Metric.delimit(999) == "999"
      assert Metric.delimit(1_000) == "1,000"
      assert Metric.delimit(1_234_567) == "1,234,567"
      assert Metric.delimit(1_234_567.0) == "1,234,567"
      assert Metric.delimit(Decimal.new("1234567")) == "1,234,567"
      assert Metric.delimit(Decimal.new("1.234567E+6")) == "1,234,567"
      assert Metric.delimit(-1_234_567) == "-1,234,567"
      assert Metric.delimit(Decimal.new("-1234")) == "-1,234"
    end

    test "a fractional count rounds to the nearest whole number" do
      assert Metric.delimit(1234.5) == "1,235"
      assert Metric.delimit(1234.4) == "1,234"
      assert Metric.delimit(Decimal.new("1234.5")) == "1,235"
      assert Metric.delimit(Decimal.new("-1234.5")) == "-1,235"
      assert Metric.delimit(Decimal.new("-0.4")) == "0"
    end

    test "nil is an em dash and text is left alone" do
      assert Metric.delimit(nil) == "—"
      assert Metric.delimit("12345") == "12345"
    end
  end

  describe "throughput/1,2" do
    test "one decimal with its unit" do
      assert Metric.throughput(12.34) == "12.3 tok/s"
      assert Metric.throughput(12.35) == "12.4 tok/s"
      assert Metric.throughput(12) == "12.0 tok/s"
      assert Metric.throughput(Decimal.new("1234.56")) == "1,234.6 tok/s"
      assert Metric.throughput("48.25") == "48.3 tok/s"
    end

    test "a measured zero is zero, a tiny rate is a bound, absence is an em dash" do
      assert Metric.throughput(0) == "0.0 tok/s"
      assert Metric.throughput(0.04) == "<0.1 tok/s"
      assert Metric.throughput(nil) == "—"
      assert Metric.throughput("unmeasured") == "unmeasured"
    end

    test "tokens over milliseconds, with no rate for a missing or empty duration" do
      assert Metric.throughput(1_234, 2_000) == "617.0 tok/s"
      assert Metric.throughput(Decimal.new("41"), Decimal.new("3333")) == "12.3 tok/s"
      assert Metric.throughput(0, 1_000) == "0.0 tok/s"
      assert Metric.throughput(100, 0) == "—"
      assert Metric.throughput(100, -5) == "—"
      assert Metric.throughput(100, nil) == "—"
      assert Metric.throughput(nil, 1_000) == "—"
      assert Metric.throughput("x", 1_000) == "—"
    end
  end

  describe "bytes/1" do
    test "whole bytes, then one decimal in the largest unit under 1024" do
      assert Metric.bytes(0) == "0 B"
      assert Metric.bytes(512) == "512 B"
      assert Metric.bytes(1_023) == "1,023 B"
      assert Metric.bytes(1_024) == "1.0 KiB"
      assert Metric.bytes(1_234) == "1.2 KiB"
      assert Metric.bytes(3_565_158) == "3.4 MiB"
      assert Metric.bytes(2 * 1024 ** 3) == "2.0 GiB"
      assert Metric.bytes(1024 ** 4) == "1.0 TiB"
      assert Metric.bytes(2048 * 1024 ** 4) == "2,048.0 TiB"
    end

    test "the unit is chosen after rounding" do
      assert Metric.bytes(1_048_570) == "1.0 MiB"
      assert Metric.bytes(1_023.6) == "1.0 KiB"
    end

    test "Decimal, float and string inputs; negatives and absence" do
      assert Metric.bytes(Decimal.new("2048")) == "2.0 KiB"
      assert Metric.bytes(511.6) == "512 B"
      assert Metric.bytes("1536") == "1.5 KiB"
      assert Metric.bytes(-2_048) == "−2.0 KiB"
      assert Metric.bytes(nil) == "—"
      assert Metric.bytes("unknown") == "unknown"
    end
  end

  doctest IxwayWeb.Metric

  describe "rate/2" do
    # Rounding a unit price to cents printed a $0.075 rate as "$0.08" and a
    # $0.004 rate as "$0.00": prices nobody charges.
    @tag :regression
    test "a per-million price keeps every digit below a cent" do
      assert Metric.rate(Decimal.new("0.075")) == "$0.075 / 1M"
      assert Metric.rate(Decimal.new("0.004")) == "$0.004 / 1M"
      assert Metric.rate(Decimal.new("0.0375")) == "$0.0375 / 1M"
      assert Metric.rate(Decimal.new("1.255")) == "$1.255 / 1M"
    end

    test "whole dollars and dimes keep two decimals; trailing zeros beyond them go" do
      assert Metric.rate(Decimal.new("3")) == "$3.00 / 1M"
      assert Metric.rate(Decimal.new("15.000000")) == "$15.00 / 1M"
      assert Metric.rate(Decimal.new("0.5")) == "$0.50 / 1M"
      assert Metric.rate(Decimal.new("0.07500")) == "$0.075 / 1M"
      assert Metric.rate(Decimal.new("0")) == "$0.00 / 1M"
      assert Metric.rate(Decimal.new("1.5E+1")) == "$15.00 / 1M"
      assert Metric.rate(Decimal.new("1250")) == "$1,250.00 / 1M"
    end

    test "integers, floats and numeric strings read as the same price" do
      assert Metric.rate(3) == "$3.00 / 1M"
      assert Metric.rate(0.075) == "$0.075 / 1M"
      assert Metric.rate(15.0) == "$15.00 / 1M"
      assert Metric.rate("0.075") == "$0.075 / 1M"
      assert Metric.rate("3.000000") == "$3.00 / 1M"
    end

    test "no rate is an em dash, never a free price; text that is not a number is left alone" do
      assert Metric.rate(nil) == "—"
      assert Metric.rate(nil, unit: false) == "—"
      assert Metric.rate("see contract") == "see contract"
    end

    test "unit: false drops only the unit, for a column whose header states it" do
      assert Metric.rate(Decimal.new("0.075"), unit: false) == "$0.075"
      assert Metric.rate(2.0, unit: false) == "$2.00"
    end
  end
end
