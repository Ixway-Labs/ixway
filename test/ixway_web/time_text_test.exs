defmodule IxwayWeb.TimeTextTest do
  use ExUnit.Case, async: true

  alias IxwayWeb.TimeText
  import Phoenix.HTML, only: [safe_to_string: 1]

  doctest IxwayWeb.TimeText

  @at ~U[2026-09-26 14:03:07Z]

  test "every form that shows a time of day names its zone" do
    for form <- [:second, :minute, :short, :clock, :clock_minute] do
      assert TimeText.format(@at, form) =~ ~r/ UTC$/, "#{form} dropped the zone"
    end
  end

  test "the full forms carry the year; a date is a date" do
    assert TimeText.format(@at, :second) =~ "2026"
    assert TimeText.format(@at, :minute) =~ "2026"
    assert TimeText.format(@at, :date) == "2026-09-26"
    assert TimeText.format(~D[2026-09-26], :date) == "2026-09-26"
  end

  test "an instant in another zone is shown in UTC, so the label is true" do
    plus_two = %DateTime{
      year: 2026,
      month: 9,
      day: 26,
      hour: 16,
      minute: 3,
      second: 7,
      microsecond: {0, 0},
      time_zone: "Etc/GMT-2",
      zone_abbr: "+02",
      utc_offset: 7200,
      std_offset: 0
    }

    assert TimeText.format(plus_two, :clock) == "14:03:07 UTC"
    assert TimeText.format(plus_two, :clock_minute) == "14:03 UTC"
  end

  test "a naive timestamp is read as UTC" do
    assert TimeText.format(~N[2026-09-26 14:03:07], :second) == "2026-09-26 14:03:07 UTC"
  end

  test "nil is the unknown marker in every form" do
    for form <- [:second, :minute, :short, :clock, :clock_minute, :date] do
      assert TimeText.format(nil, form) == "—"
    end
  end

  test "UI instants retain a canonical UTC value and an accurate fallback" do
    html = @at |> TimeText.display(:short) |> safe_to_string()
    assert html =~ ~s(datetime="2026-09-26T14:03:07Z")
    assert html =~ ~s(data-local-time="short")
    assert html =~ ~s(title="2026-09-26 14:03:07 UTC")
    assert html =~ ">Sep 26, 14:03 UTC</time>"

    naive = ~N[2026-09-26 14:03:07] |> TimeText.display() |> safe_to_string()
    assert naive =~ ~s(datetime="2026-09-26T14:03:07Z")
  end

  test "the minute clock truncates the second rather than rounding into the next minute" do
    assert TimeText.format(~U[2026-09-26 14:03:59Z], :clock_minute) == "14:03 UTC"
    assert TimeText.format(~N[2026-09-26 23:59:59], :clock_minute) == "23:59 UTC"

    html = @at |> TimeText.display(:clock_minute) |> safe_to_string()
    assert html =~ ~s(data-local-time="clock_minute")
    assert html =~ ~s(title="2026-09-26 14:03:07 UTC")
    assert html =~ ">14:03 UTC</time>"
  end

  test "a calendar month is a period, read in UTC and never localised" do
    assert TimeText.format(~D[2026-11-01], :month) == "Nov 2026"
    assert TimeText.format(~U[2026-12-31 23:59:59Z], :month) == "Dec 2026"
    assert TimeText.format(~N[2027-01-01 00:00:00], :month) == "Jan 2027"
    assert TimeText.display(~D[2026-11-01], :month) == "Nov 2026"
    assert TimeText.format(nil, :month) == "—"
  end

  test "calendar dates and unknown values are not timezone-converted" do
    assert TimeText.display(~D[2026-09-26], :date) == "2026-09-26"
    assert TimeText.display(@at, :date) == "2026-09-26"
    assert TimeText.display(nil) == "—"
  end

  describe "ago/2" do
    @now ~U[2026-09-26 14:03:07Z]

    defp before(seconds), do: DateTime.add(@now, -seconds, :second)

    test "one coarse unit, changing at each boundary" do
      for {seconds, text} <- [
            {0, "just now"},
            {9, "just now"},
            {10, "10s ago"},
            {42, "42s ago"},
            {59, "59s ago"},
            {60, "1m ago"},
            {90, "1m ago"},
            {5 * 60, "5m ago"},
            {3_599, "59m ago"},
            {3_600, "1h ago"},
            {2 * 3_600 + 1_800, "2h ago"},
            {86_399, "23h ago"},
            {86_400, "1d ago"},
            {3 * 86_400, "3d ago"},
            {30 * 86_400 - 1, "29d ago"}
          ] do
        assert TimeText.ago(before(seconds), @now) == text, "#{seconds}s read wrongly"
      end
    end

    test "past thirty days the date takes over" do
      assert TimeText.ago(before(30 * 86_400), @now) == "2026-08-27"
      assert TimeText.ago(before(400 * 86_400), @now) == "2025-08-22"
    end

    test "an instant after now is not a negative age" do
      assert TimeText.ago(DateTime.add(@now, 30, :second), @now) == "just now"
    end

    test "a naive timestamp is read as UTC, and none is an em dash" do
      assert TimeText.ago(~N[2026-09-26 14:02:07], @now) == "1m ago"
      assert TimeText.ago(nil, @now) == "—"
    end
  end
end
