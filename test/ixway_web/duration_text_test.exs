defmodule IxwayWeb.DurationTextTest do
  use ExUnit.Case, async: true

  alias IxwayWeb.DurationText

  doctest IxwayWeb.DurationText

  describe "format/1 — the one rule, at every boundary" do
    test "nil is the unknown marker, never a zero" do
      assert DurationText.format(nil) == "—"
    end

    test "under one second reads in whole milliseconds" do
      assert DurationText.format(0) == "0ms"
      assert DurationText.format(1) == "1ms"
      assert DurationText.format(999) == "999ms"
      assert DurationText.format(412.4) == "412ms"
    end

    test "a positive sub-millisecond value does not read as zero" do
      assert DurationText.format(0.2) == "200µs"
      assert DurationText.format(0.5) == "500µs"
      assert DurationText.format(0.0002) == "<1µs"
    end

    test "one second up to a minute reads in seconds to one decimal" do
      assert DurationText.format(1_000) == "1.0s"
      assert DurationText.format(1_500) == "1.5s"
      assert DurationText.format(59_900) == "59.9s"
    end

    test "one minute up to an hour reads as minutes and padded seconds" do
      assert DurationText.format(60_000) == "1m 00s"
      assert DurationText.format(90_000) == "1m 30s"
      assert DurationText.format(65_000) == "1m 05s"
      assert DurationText.format(3_599_000) == "59m 59s"
    end

    test "an hour and over reads as hours and padded minutes" do
      assert DurationText.format(3_600_000) == "1h 00m"
      assert DurationText.format(3_661_000) == "1h 01m"
      assert DurationText.format(90_000_000) == "25h 00m"
    end

    test "the unit is chosen after rounding, so no reading outgrows its unit" do
      assert DurationText.format(999.7) == "1.0s"
      assert DurationText.format(59_960) == "1m 00s"
      assert DurationText.format(3_599_600) == "1h 00m"
    end

    test "a negative delta keeps the rule behind a minus sign" do
      assert DurationText.format(-12) == "−12ms"
      assert DurationText.format(-90_000) == "−1m 30s"
    end
  end

  describe "from_us/1" do
    test "reads microseconds by the millisecond rule" do
      assert DurationText.from_us(nil) == "—"
      # Below a millisecond a trace span keeps its microseconds, so short
      # spans stay distinguishable from each other.
      assert DurationText.from_us(400) == "400µs"
      assert DurationText.from_us(0) == "0µs"
      assert DurationText.from_us(999.4) == "999µs"
      assert DurationText.from_us(999.6) == "1ms"
      assert DurationText.from_us(12_300) == "12ms"
      assert DurationText.from_us(1_234_000) == "1.2s"
      assert DurationText.from_us(90_000_000) == "1m 30s"
    end
  end

  describe "tick/1" do
    test "the axis origin reads 0s; every other tick follows format/1" do
      assert DurationText.tick(0) == "0s"
      assert DurationText.tick(500) == "500ms"
      assert DurationText.tick(1_000) == "1.0s"
      assert DurationText.tick(120_000) == "2m 00s"
    end
  end

  describe "tick/2" do
    test "past the hour, ticks under a minute apart carry their seconds" do
      assert DurationText.tick(3_624_000, 3_000) == "1h 00m 24s"
      assert DurationText.tick(7_265_000, 30_000) == "2h 01m 05s"
    end

    test "every other tick reads exactly as tick/1" do
      assert DurationText.tick(0, 3_000) == "0s"
      assert DurationText.tick(1_500, 100) == "1.5s"
      assert DurationText.tick(90_000, 3_000) == "1m 30s"
      assert DurationText.tick(3_624_000, 60_000) == "1h 00m"
      assert DurationText.tick(3_624_000, 1_200_000) == "1h 00m"
    end
  end
end
