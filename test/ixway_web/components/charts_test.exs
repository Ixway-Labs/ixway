defmodule IxwayWeb.ChartsTest do
  @moduledoc """
  The chart kit's structure (R11, R2): marks, drill anchors, accessible names,
  and absence. Every assertion reads the rendered SVG, never the assigns.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias IxwayWeb.Charts

  defp doc(fun, assigns),
    do:
      assigns
      |> then(fn attrs ->
        attrs =
          if fun in [&Charts.line/1, &Charts.bar/1],
            do: Keyword.put(attrs, :renderer, :native),
            else: attrs

        render_component(fun, attrs)
      end)
      |> LazyHTML.from_fragment()

  defp count(doc, selector), do: doc |> LazyHTML.query(selector) |> Enum.count()

  defp attr_of(doc, selector, name),
    do:
      doc
      |> LazyHTML.query(selector)
      |> Enum.map(&(&1 |> LazyHTML.attribute(name) |> List.first()))

  @buckets ["2026-10-01", "2026-10-02", "2026-10-03"]

  defp stacked_assigns(extra \\ []) do
    Keyword.merge(
      [
        id: "st",
        x: @buckets,
        unit: :count,
        label: "Spend by model",
        series: [
          %{key: "a", points: [{"2026-10-01", 10}, {"2026-10-02", 20}, {"2026-10-03", 30}]},
          %{key: "b", points: [{"2026-10-01", 5}, {"2026-10-02", nil}, {"2026-10-03", 10}]},
          %{key: "written", points: [{"2026-10-01", 5}, {"2026-10-02", 10}, {"2026-10-03", 10}]}
        ],
        muted: "written"
      ],
      extra
    )
  end

  describe "stacked/1" do
    test "bars: one rect per known value, none for nil, heights sum to the bucket total" do
      doc = doc(&Charts.stacked/1, stacked_assigns())

      assert count(doc, "svg[role=group][aria-label='Spend by model']") == 1
      assert count(doc, "rect[data-mark]") == 8

      heights =
        for bucket <- @buckets do
          doc
          |> LazyHTML.query("rect[data-bucket='#{bucket}']")
          |> Enum.map(&(&1 |> LazyHTML.attribute("height") |> hd() |> String.to_float()))
          |> Enum.sum()
        end

      # Totals are 20, 30 and 50 against a rounded 80 ceiling over a 180px plot.
      assert_in_delta Enum.at(heights, 0), 20 / 80 * 180, 0.5
      assert_in_delta Enum.at(heights, 1), 30 / 80 * 180, 0.5
      assert_in_delta Enum.at(heights, 2), 50 / 80 * 180, 0.5
    end

    test "the muted series takes the muted tone and the legend names every series" do
      doc = doc(&Charts.stacked/1, stacked_assigns())

      [style] = attr_of(doc, "rect[data-series=written][data-bucket='2026-10-01']", "style")
      assert style =~ "--base-300"
      refute attr_of(doc, "rect[data-series=a]", "style") |> hd() =~ "--base-300"
      assert count(doc, "figcaption > span") == 3
    end

    test "area mode draws one polygon per series and keeps hit targets for known values" do
      doc = doc(&Charts.stacked/1, stacked_assigns(mode: :area))

      assert count(doc, "polygon[data-area]") == 3
      assert count(doc, "rect[data-mark]") == 8
    end

    test "a nil value reads — nowhere and draws no mark" do
      doc = doc(&Charts.stacked/1, stacked_assigns())
      assert count(doc, "rect[data-series=b][data-bucket='2026-10-02']") == 0
    end

    test "a drillable mark is an anchor around the rect" do
      series = [
        %{key: "a", points: [{"2026-10-01", 10, "/requests?model=a"}, {"2026-10-02", 20}]}
      ]

      doc = doc(&Charts.stacked/1, stacked_assigns(series: series, muted: nil))

      assert attr_of(doc, "a.ix-mark-link", "href") == ["/requests?model=a"]
      assert count(doc, "a.ix-mark-link > rect[data-mark]") == 1
    end

    test "refuses a ratio: it has no total" do
      assert_raise ArgumentError, fn -> doc(&Charts.stacked/1, stacked_assigns(unit: :ratio)) end
    end
  end

  # The y-axis label is right-aligned against the plot and the SVG clips at
  # x = 0. A fixed gutter drew a 1,063,932-token peak as "063,932".
  describe "the y-axis gutter" do
    # 12px JetBrains Mono advances 0.6em, 7.2 units, per character.
    defp ink_starts_inside?(doc, label) do
      [x] =
        doc
        |> LazyHTML.query("svg text[text-anchor=end]")
        |> Enum.filter(&(LazyHTML.text(&1) |> String.trim() == label))
        |> Enum.map(&(&1 |> LazyHTML.attribute("x") |> hd() |> Float.parse() |> elem(0)))

      x - String.length(label) * 7.2 >= 0
    end

    test "a seven-digit stacked peak reads in full, its plot moved over to make room" do
      big = [%{key: "Read", points: [{"2026-10-01", 1_063_932}, {"2026-10-02", 20}]}]
      doc = doc(&Charts.stacked/1, stacked_assigns(series: big, x: Enum.take(@buckets, 2)))

      assert ink_starts_inside?(doc, "2,000,000")
      [x1] = attr_of(doc, "line.ix-gridline:not([data-axis-grid])", "x1")
      assert String.to_integer(x1) > 56
    end

    test "a line chart and a histogram get the same room" do
      line =
        doc(&Charts.line/1,
          id: "l",
          unit: :tokens,
          series: [%{key: "in", points: [{"2026-10-01", 12_345_678}, {"2026-10-02", 5}]}]
        )

      assert ink_starts_inside?(line, "20,000,000")

      histogram =
        doc(&Charts.histogram/1,
          id: "h",
          bins: 2,
          rows: [
            %{"bin" => 1, "from" => 0, "to" => 1, "count" => 2_500_000},
            %{"bin" => 2, "from" => 1, "to" => 2, "count" => 3}
          ],
          unit: :none
        )

      assert ink_starts_inside?(histogram, "2,500,000")
    end

    test "short labels keep the standard gutter" do
      assert Charts.gutter("50") == 56
      assert Charts.gutter("1,063,932") >= 6 + ceil(9 * 7.2)
    end

    test "fractional tick labels can be wider than the maximum" do
      chart =
        doc(&Charts.line/1,
          id: "fractional-spend",
          unit: :usd,
          series: [%{key: "Spend", points: [{"2026-10-01", 0.00009}]}]
        )

      assert ink_starts_inside?(chart, "$0.000025")
    end
  end

  describe "readable time axes" do
    test "hourly ticks crossing midnight retain distinct times" do
      chart =
        doc(&Charts.line/1,
          id: "overnight",
          unit: :count,
          series: [
            %{
              key: "Requests",
              points: [
                {"2026-11-11T20:00:00Z", 1},
                {"2026-11-11T22:00:00Z", 2},
                {"2026-11-12T00:00:00Z", 3},
                {"2026-11-12T02:00:00Z", 4}
              ]
            }
          ]
        )

      labels =
        chart
        |> LazyHTML.query("[data-axis-time]")
        |> Enum.map(&(LazyHTML.text(&1) |> String.trim()))

      assert labels == ["Nov 11 20:00", "Nov 11 22:00", "Nov 12 00:00", "Nov 12 02:00"]
    end

    test "a range crossing years names the year" do
      chart =
        doc(&Charts.line/1,
          id: "years",
          series: [%{key: "Requests", points: [{"2025-12-31", 1}, {"2026-01-01", 2}]}],
          unit: :none
        )

      labels =
        chart
        |> LazyHTML.query("[data-axis-time]")
        |> Enum.map(&(LazyHTML.text(&1) |> String.trim()))

      assert labels == ["Dec 31 2025", "Jan 1 2026"]
    end

    test "money divisions are rounded while marks retain exact amounts" do
      chart =
        doc(
          &Charts.stacked/1,
          stacked_assigns(
            unit: :usd,
            series: [%{key: "Spend", points: [{"2026-10-01", 137.42}]}]
          )
        )

      labels =
        chart
        |> LazyHTML.query("[data-axis-value]")
        |> Enum.map(&(LazyHTML.text(&1) |> String.trim()))

      assert labels == ["$0", "$50", "$100", "$150", "$200"]
      assert count(chart, "[data-axis-grid]") == 4
      assert LazyHTML.text(chart) =~ "$137.42"
      assert LazyHTML.text(chart) =~ "Oct 1"
      refute LazyHTML.text(chart) =~ "2026-10-03 00:00"
    end

    test "sub-cent money divisions remain distinct and readable" do
      chart =
        doc(&Charts.line/1,
          id: "small-spend",
          unit: :usd,
          series: [%{key: "Spend", points: [{"2026-10-01", 0.0035}]}]
        )

      labels =
        chart
        |> LazyHTML.query("[data-axis-value]")
        |> Enum.map(&(LazyHTML.text(&1) |> String.trim()))

      assert labels == ["$0", "$0.001", "$0.002", "$0.003", "$0.004"]
    end

    test "single buckets have one date label and small counts have no duplicate ticks" do
      chart =
        doc(&Charts.line/1,
          id: "single",
          unit: :count,
          series: [%{key: "Outputs", points: [{"2026-10-01", 1}]}]
        )

      assert count(chart, "[data-axis-time]") == 1

      labels =
        chart
        |> LazyHTML.query("[data-axis-value]")
        |> Enum.map(&(LazyHTML.text(&1) |> String.trim()))

      assert labels == ["0", "1"]
    end
  end

  describe "spark/1" do
    test "a polyline per run, a last dot, an aria-label and the last value" do
      doc =
        doc(&Charts.spark/1,
          id: "sp",
          points: [1, 2, nil, 4, 3],
          last: true,
          unit: :count,
          label: "Requests"
        )

      assert count(doc, "svg[role=group][aria-label=Requests]") == 1
      assert count(doc, "polyline[data-mark]") == 2
      assert count(doc, "circle[data-last]") == 1
      assert doc |> LazyHTML.query(".ix-spark-last") |> LazyHTML.text() == "3"
    end

    test "no known value draws no mark and reads —" do
      doc =
        doc(&Charts.spark/1,
          id: "sp",
          points: [nil, nil],
          last: true,
          label: "Requests",
          unit: :none
        )

      assert count(doc, "polyline") == 0
      assert count(doc, "circle") == 0
      assert doc |> LazyHTML.query(".ix-spark-last") |> LazyHTML.text() == "—"
    end

    test "a drill wraps the marks in an anchor" do
      doc =
        doc(&Charts.spark/1,
          id: "sp",
          points: [1, 2],
          drill: "/sessions",
          label: "Requests",
          unit: :none
        )

      assert attr_of(doc, "a.ix-mark-link", "href") == ["/sessions"]
    end
  end

  describe "meter/1" do
    defp meter(assigns), do: doc(&Charts.meter/1, [id: "m"] ++ assigns)
    defp status(assigns), do: assigns |> meter() |> text("[data-status]")
    defp reading(assigns), do: assigns |> meter() |> text("[data-reading]")
    defp text(doc, selector), do: doc |> LazyHTML.query(selector) |> LazyHTML.text() |> squish()
    defp squish(text), do: text |> String.split() |> Enum.join(" ")

    test "reads used of limit and the percent used, to one decimal" do
      assert reading(value: 412, limit: 500, unit: :usd) == "$412.00 of $500.00 · 82.4% used"
      assert status(value: 412, limit: 500, unit: :usd) == "82.4% used"
      assert reading(value: 64, limit: 100, unit: :none) == "64 of 100 · 64.0% used"
    end

    test "each unit reads through the shared formatter" do
      assert reading(value: 1_234_567, limit: 2_000_000, unit: :tokens) ==
               "1,234,567 of 2,000,000 · 61.7% used"

      assert reading(value: 3, limit: 4, unit: :count) == "3 of 4 · 75.0% used"
      assert reading(value: 412, limit: 2000, unit: :ms) == "412ms of 2.0s · 20.6% used"

      assert reading(value: Decimal.new("12.5"), limit: Decimal.new("50"), unit: :usd) ==
               "$12.50 of $50.00 · 25.0% used"
    end

    test "a quota known only as a percent reads the percent used on the same track" do
      percent = meter(value: 82.4, unit: :percent)
      assert text(percent, "[data-reading]") == "82.4% used"
      assert count(percent, ".ix-meter.is-warn") == 1
      assert attr_of(percent, "[role=meter]", "aria-valuemax") == ["100"]
      assert attr_of(percent, "[data-fill]", "style") == ["width: 82.4%"]

      assert reading(value: 0.5, limit: 1, unit: :ratio) == "50.0% used"
      assert reading(value: 0.5, unit: :ratio) == "50.0% used"
      assert reading(value: nil, unit: :percent) == "—"
    end

    test "warns at 80% and reads over at 100%, with no other threshold" do
      assert count(meter(value: 79, limit: 100, unit: :none), ".is-warn, .is-over") == 0
      assert count(meter(value: 60, limit: 100, unit: :none), ".is-warn, .is-over") == 0
      assert count(meter(value: 70, limit: 100, unit: :none), ".is-warn, .is-over") == 0
      assert count(meter(value: 80, limit: 100, unit: :none), ".ix-meter.is-warn") == 1
      assert count(meter(value: 99.9, limit: 100, unit: :none), ".ix-meter.is-warn") == 1
      assert count(meter(value: 100, limit: 100, unit: :none), ".ix-meter.is-over") == 1
    end

    test "over the limit caps the fill and keeps the text true" do
      over = meter(value: 560, limit: 500, unit: :usd, label: "Budget")
      assert text(over, "[data-reading]") == "$560.00 of $500.00 · 112.0% used"
      assert count(over, ".ix-meter.is-over") == 1
      assert count(over, "[role=meter][aria-label*='over limit']") == 1
      assert count(over, ".ix-meter-mark") == 1
      assert attr_of(over, "[data-fill]", "style") == ["width: 100.0%"]
      assert text(over, "[data-label]") == "Budget"
    end

    test "an unknown used value is a dash, never 0, and draws no fill" do
      unknown = meter(value: nil, limit: 500, unit: :usd)
      assert text(unknown, "[data-reading]") == "— of $500.00 · —"
      assert count(unknown, "[data-fill]") == 0
      assert count(unknown, ".is-warn, .is-over") == 0
      assert attr_of(unknown, "[role=meter]", "aria-valuenow") == [nil]
    end

    test "no limit, and a limit of unknown size, invent no fill" do
      none = meter(value: 12, limit: nil, unit: :usd)
      assert text(none, "[data-reading]") == "$12.00 · No limit"
      assert count(none, "[data-fill]") == 0

      unknown = meter(value: 12, limit: :unknown, unit: :usd)
      assert text(unknown, "[data-reading]") == "$12.00 of — · —"
      assert count(unknown, "[data-fill]") == 0
      assert attr_of(unknown, "[role=meter]", "aria-valuemax") == [nil]
    end

    test "a zero limit has no percent and is over once anything is used" do
      used = meter(value: 3, limit: 0, unit: :usd)
      assert text(used, "[data-reading]") == "$3.00 of $0.00 · —"
      assert count(used, ".ix-meter.is-over") == 1

      unused = meter(value: 0, limit: 0, unit: :usd)
      assert text(unused, "[data-reading]") == "$0.00 of $0.00 · —"
      assert count(unused, ".is-warn, .is-over") == 0
    end

    test "a measured zero reads 0, not a dash" do
      assert reading(value: 0, limit: 500, unit: :usd) == "$0.00 of $500.00 · 0.0% used"
    end

    test "a soft limit says so, and a hard one does not" do
      soft = meter(value: 412, limit: 500, unit: :usd, soft: true)
      assert text(soft, "[data-reading]") == "$412.00 of $500.00 · 82.4% used · soft"
      assert count(soft, "[data-soft]") == 1
      assert count(soft, "[role=meter][aria-label*='soft']") == 1

      assert count(meter(value: 412, limit: 500, unit: :usd), "[data-soft]") == 0
      assert count(meter(value: 412, limit: nil, unit: :usd, soft: true), "[data-soft]") == 0
    end

    test "the track is an accessible meter whose name carries the text" do
      doc = meter(value: 412, limit: 500, unit: :usd, label: "Weekly budget")
      assert attr_of(doc, "[role=meter]", "aria-valuemin") == ["0"]
      assert attr_of(doc, "[role=meter]", "aria-valuemax") == ["500"]
      assert attr_of(doc, "[role=meter]", "aria-valuenow") == ["412"]

      assert attr_of(doc, "[role=meter]", "aria-label") == [
               "Weekly budget: $412.00 of $500.00 · 82.4% used · near limit"
             ]
    end

    test "a compact meter is the same meter for a table cell" do
      compact = meter(value: 3, limit: 4, unit: :count, size: :compact)
      assert count(compact, ".ix-meter.is-compact") == 1
      assert text(compact, "[data-reading]") == "3 of 4 · 75.0% used"
      assert count(meter(value: 3, limit: 4, unit: :none), ".is-compact") == 0
    end

    test "a target draws a baseline tick" do
      calm = meter(value: 10, limit: 100, target: 40, unit: :none)
      assert count(calm, ".is-over, .is-warn") == 0
      assert count(calm, "[data-target]") == 1
    end

    test "a share reads as the part of the whole, to one decimal, and never warns" do
      assert reading(value: 3, limit: 4, of: "priced", share: true, unit: :count) ==
               "3 of 4 · 75.0% priced"

      assert status(value: 2, limit: 3, of: "priced", share: true, unit: :none) == "66.7% priced"

      full = meter(value: 4, limit: 4, of: "priced", share: true, unit: :none)
      assert text(full, "[data-status]") == "100.0% priced"
      assert count(full, ".is-over, .is-warn") == 0
      assert status(value: 4, limit: 0, of: "priced", share: true, unit: :none) == "—"
    end
  end

  describe "baseline_waterfall/1" do
    defp waterfall_assigns(extra \\ []) do
      Keyword.merge(
        [
          id: "wf",
          label: "Actual vs counterfactual",
          unit: :count,
          baseline: %{label: "Counterfactual", value: 100},
          steps: [
            %{label: "Cache", value: -30, drill: "/savings#cache"},
            %{label: "Routing", value: -10},
            %{label: "Retries", value: 5},
            %{label: "Unknown", value: nil}
          ],
          result: "Actual"
        ],
        extra
      )
    end

    test "baseline, signed steps and a result; drops and rises are marked, every bar has a value" do
      doc = doc(&Charts.baseline_waterfall/1, waterfall_assigns())

      assert count(doc, "svg[role=group][aria-label='Actual vs counterfactual']") == 1
      assert count(doc, "rect[data-kind=total]") == 2
      assert count(doc, "rect[data-kind=drop]") == 2
      assert count(doc, "rect[data-kind=rise]") == 1

      values = doc |> LazyHTML.query("text[data-value]") |> Enum.map(&LazyHTML.text/1)
      assert values == ["100", "−30", "−10", "+5", "—", "65"]
      assert attr_of(doc, "a.ix-mark-link", "href") == ["/savings#cache"]
    end

    test "a nil step draws no bar" do
      doc = doc(&Charts.baseline_waterfall/1, waterfall_assigns())
      assert count(doc, "rect[data-mark]") == 5
    end
  end

  describe "drill on the existing charts" do
    test "line: a point with a drill is an anchor, a nil point draws nothing" do
      series = [
        %{
          key: "a",
          points: [
            {"2026-10-01T00:00", 1, "/requests?d=1"},
            {"2026-10-02T00:00", nil},
            {"2026-10-03T00:00", 3}
          ]
        }
      ]

      doc = doc(&Charts.line/1, id: "l", series: series, label: "Requests", unit: :none)

      assert attr_of(doc, "a.ix-mark-link", "href") == ["/requests?d=1"]
      assert count(doc, "circle[data-mark]") == 2
      assert count(doc, "polyline") == 2
    end

    test "bar: a row with a drill is an anchor; a nil row has a label and no bar" do
      rows = [%{label: "a", value: 3, drill: "/m/a"}, %{label: "b", value: nil}]
      doc = doc(&Charts.bar/1, id: "b", rows: rows, label: "By model", unit: :none)

      assert attr_of(doc, "a.ix-mark-link", "href") == ["/m/a"]
      assert count(doc, "rect[data-mark]") == 1
      assert doc |> LazyHTML.text() =~ "—"
    end

    test "bar: sorts longest first unless ordered, so a pinned remainder stays last" do
      rows = [%{label: "Ann", value: 3}, %{label: "Ben", value: 2}, %{label: "Other", value: 9}]
      sorted = doc(&Charts.bar/1, id: "s", rows: rows, unit: :none) |> LazyHTML.text()

      ordered =
        doc(&Charts.bar/1, id: "o", rows: rows, ordered: true, unit: :none) |> LazyHTML.text()

      assert :binary.match(sorted, "Other") < :binary.match(sorted, "Ann")
      assert :binary.match(ordered, "Ann") < :binary.match(ordered, "Other")
    end

    test "donut: an explicit top-ten view preserves ten names and the complete remainder" do
      people =
        for n <- 1..10, do: %{label: "Person #{n}", value: n, drill: "/workforce?principal=#{n}"}

      rows = people ++ [%{label: "Other people / unattributed", value: 100}]

      chart =
        doc(&Charts.donut/1, id: "people", rows: rows, max_parts: 11, center: true, unit: :usd)

      assert count(chart, "circle[data-slice]") == 11

      for n <- 1..10 do
        assert count(chart, "circle[data-slice='Person #{n}']") == 1
      end

      assert count(chart, "circle[data-slice='Other people / unattributed']") == 1
      assert chart |> LazyHTML.query("[data-center]") |> LazyHTML.text() =~ "$155"
      default = doc(&Charts.donut/1, id: "default", rows: rows, unit: :none)
      assert count(default, "circle[data-slice]") == 6
    end

    test "donut: a drillable arc is an anchor, the centre carries total and caption" do
      rows = [
        %{label: "a", value: 3, drill: "/m/a"},
        %{label: "b", value: 1},
        %{label: "c", value: nil}
      ]

      doc =
        doc(&Charts.donut/1,
          id: "d",
          rows: rows,
          unit: :count,
          center: true,
          caption: "requests",
          label: "Share"
        )

      assert attr_of(doc, "a.ix-mark-link", "href") == ["/m/a"]
      assert count(doc, "circle[data-slice]") == 2
      assert doc |> LazyHTML.query("[data-center]") |> LazyHTML.text() =~ "4"
      assert doc |> LazyHTML.query(".ix-donut-caption") |> LazyHTML.text() =~ "requests"
    end

    test "donut: unknown money has no total, while known zero and partial costs retain theirs" do
      cases = [
        {[%{label: "unpriced", value: nil}], "—", 0},
        {[%{label: "free", value: Decimal.new(0)}, %{label: "unpriced", value: nil}], "$0.00", 1},
        {[
           %{label: "a", value: Decimal.new("2.50")},
           %{label: "b", value: nil},
           %{label: "c", value: Decimal.new("1.25")}
         ], "$3.75", 2},
        {[], "$0.00", 0}
      ]

      for {rows, center, slices} <- cases do
        chart = doc(&Charts.donut/1, id: "cost", rows: rows, unit: :usd, center: true)

        assert chart |> LazyHTML.query("[data-center]") |> LazyHTML.text() |> String.trim() ==
                 center

        assert count(chart, "circle[data-slice]") == slices
      end
    end

    test "donut: unknown token totals stay absent and partial token totals keep exact hover" do
      unknown =
        doc(&Charts.donut/1,
          id: "tokens",
          rows: [%{label: "a", value: nil}],
          unit: :tokens,
          center: true
        )

      assert unknown |> LazyHTML.query("[data-center]") |> LazyHTML.text() |> String.trim() == "—"
      assert attr_of(unknown, "[data-center]", "aria-label") == ["Not reported"]
      assert count(unknown, "circle[data-slice]") == 0

      partial =
        doc(&Charts.donut/1,
          id: "tokens",
          rows: [
            %{label: "known", value: 9_090_500},
            %{label: "unknown", value: nil}
          ],
          unit: :tokens,
          center: true
        )

      assert partial |> LazyHTML.query("[data-center]") |> LazyHTML.text() |> String.trim() ==
               "9.09M"

      assert attr_of(partial, "[data-center]", "aria-label") == ["9,090,500"]
    end

    test "donut: a token total reads compact in the ring, exact on hover and in the legend" do
      rows = [%{label: "a", value: 5_210_400}, %{label: "b", value: 3_880_100}]

      doc =
        doc(&Charts.donut/1, id: "d", rows: rows, unit: :tokens, center: true, label: "Tokens")

      assert doc |> LazyHTML.query("[data-center]") |> LazyHTML.text() =~ "9.09M"
      assert attr_of(doc, "[data-center]", "aria-label") == ["9,090,500"]
      assert LazyHTML.text(doc) =~ "5,210,400"
    end

    test "donut: a count total reads compact in the ring, exact on hover and in the legend" do
      rows = [%{label: "a", value: 1_234_000}, %{label: "b", value: 567}]

      doc =
        doc(&Charts.donut/1, id: "d", rows: rows, unit: :count, center: true, label: "Requests")

      assert doc |> LazyHTML.query("[data-center]") |> LazyHTML.text() |> String.trim() ==
               "1.23M"

      assert attr_of(doc, "[data-center]", "aria-label") == ["1,234,567"]
      assert attr_of(doc, "[data-center]", "data-tip-headline") == ["1,234,567"]
      assert LazyHTML.text(doc) =~ "1,234,000"
    end

    test "donut: no centre unless asked" do
      doc = doc(&Charts.donut/1, id: "d", rows: [%{label: "a", value: 1}], unit: :none)
      assert count(doc, "[data-center]") == 0
    end

    test "histogram: a bin with a drill is an anchor" do
      rows = [
        %{"bin" => 1, "from" => 0, "to" => 10, "count" => 4, "drill" => "/requests?b=1"},
        %{"bin" => 2, "from" => 10, "to" => 20, "count" => 2}
      ]

      doc = doc(&Charts.histogram/1, id: "h", rows: rows, bins: 2, label: "Latency", unit: :none)

      assert attr_of(doc, "a.ix-mark-link", "href") == ["/requests?b=1"]
      assert count(doc, "rect[data-bin]") == 2
    end
  end

  describe "immediate chart readouts" do
    test "line points expose exact values on focus and hover with generous hit areas" do
      chart =
        doc(&Charts.line/1,
          id: "interactive",
          unit: :usd,
          series: [
            %{key: "Spend", points: [{"2026-10-01", 2.51}, {"2026-10-02", 3.42, "/requests"}]}
          ]
        )

      assert count(chart, "[phx-hook=FlameTip] [data-flame-tip][popover=manual]") == 1
      assert count(chart, "svg[data-chart-nearest][role=group][aria-label]") == 1

      assert count(chart, "a[data-chart-nearest-link][tabindex='-1'] > rect[pointer-events=all]") ==
               1

      assert count(chart, "a[data-chart-nearest-link][href]") == 0
      assert count(chart, ".ix-chart-point-hit") == 2
      assert count(chart, "a.ix-chart-mark[tabindex='0'][data-tip-headline]") == 1

      assert attr_of(chart, "a.ix-mark-link", "data-tip-headline") == [
               "Spend · 2026-10-02 · $3.42"
             ]

      assert count(chart, "svg title") == 0
    end

    test "horizontal bars offer a full width target even for small values" do
      chart =
        doc(&Charts.bar/1,
          id: "bars",
          rows: [%{label: "Small", value: 1, drill: "/small"}, %{label: "Large", value: 100}],
          unit: :none
        )

      assert count(chart, "a.ix-mark-link > rect[width='100'][pointer-events=all]") == 1
      assert count(chart, "[data-flame-tip]") == 1
      assert count(chart, "svg title") == 0
    end

    test "waterfall labels truncate to their slots and preserve full names in readouts" do
      label = "Very long counterfactual prompt cache category"

      chart =
        doc(&Charts.baseline_waterfall/1,
          id: "labels",
          baseline: %{label: label, value: 100},
          steps: [%{label: "Cache", value: -10}],
          unit: :none
        )

      assert count(chart, "[data-tip-headline='#{label} · 100']") == 1
      labels = chart |> LazyHTML.query("text:not([data-value])") |> LazyHTML.text()
      assert labels =~ "…"
      refute labels =~ label
    end
  end

  test "non-drillable bars remain accessible and exact donut totals have immediate readouts" do
    bars =
      doc(&Charts.bar/1,
        id: "plain",
        rows: [%{label: "Unlinked category", value: 3}],
        unit: :none
      )

    assert count(bars, "svg[aria-hidden]") == 0

    assert count(
             bars,
             "a.ix-chart-mark[tabindex='0'][role=group][aria-label='Unlinked category · 3']"
           ) == 1

    assert count(bars, "[title]") == 0

    donut =
      doc(&Charts.donut/1,
        id: "total",
        rows: [%{label: "Known", value: 1_000_001}],
        unit: :tokens,
        center: true
      )

    assert count(
             donut,
             "[data-center][tabindex='0'][data-flame-frame][data-tip-headline='1,000,001']"
           ) == 1

    assert count(donut, "[data-center][title]") == 0
  end

  describe "token_total/2" do
    test "input plus output, from integers or decimals" do
      assert Charts.token_total(100, 10) == 110
      assert Charts.token_total(Decimal.new(1000), Decimal.new(34)) == 1034
      assert Charts.token_total(100, nil) == 100
    end

    test "unknown stays unknown: both nil is nil, never 0" do
      assert Charts.token_total(nil, nil) == nil
      assert Charts.token_total(0, 0) == 0
    end
  end

  test "plain plots use Fude and retain exact original figures and unknowns in the server table" do
    html =
      render_component(&Charts.bar/1,
        id: "requests",
        unit: :count,
        rows: [
          %{label: "Known", value: Decimal.new("1234567")},
          %{label: "Unknown", value: nil}
        ]
      )

    doc = LazyHTML.from_fragment(html)
    assert ["Fude"] = doc |> LazyHTML.query("#requests") |> LazyHTML.attribute("phx-hook")
    assert doc |> LazyHTML.query(".ix-fude-figures tbody") |> LazyHTML.text() =~ "1,234,567"
    assert doc |> LazyHTML.query(".ix-fude-figures tbody") |> LazyHTML.text() =~ "—"
    refute html =~ "fude-error"
  end

  describe "one bar, one number" do
    # Money bars without a drill went to Fude, whose browser-side currency
    # channel wrote four decimals; a linked bar of the same rows wrote cents.
    @tag :regression
    test "a money bar prints the same value text whether or not its rows link" do
      rows = [
        %{label: "Known", value: Decimal.new("0.123456789123456789")},
        %{label: "Big", value: Decimal.new("1234.5")},
        %{label: "Unknown", value: nil}
      ]

      plain = render_component(&Charts.bar/1, id: "cost", unit: :usd, rows: rows)

      linked =
        render_component(&Charts.bar/1,
          id: "cost",
          unit: :usd,
          rows: Enum.map(rows, &Map.put(&1, :drill, "/requests"))
        )

      values = fn html ->
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#cost > div > span.font-mono")
        |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
      end

      assert values.(plain) == ["$1,234.50", "$0.12", "—"]
      assert values.(plain) == values.(linked)
      refute plain =~ ~s(phx-hook="Fude")
      refute plain =~ "currency"
    end

    test "duration bars draw natively and read as DurationText" do
      doc =
        render_component(&Charts.bar/1,
          id: "lat",
          unit: :ms,
          rows: [%{label: "a", value: 1500}]
        )
        |> LazyHTML.from_fragment()

      assert doc |> LazyHTML.query("#lat") |> LazyHTML.text() =~ "1.5s"
      assert [] == doc |> LazyHTML.query("[phx-hook=Fude]") |> Enum.to_list()
    end
  end

  describe "estimated drawing" do
    test "an estimated bar is a dashed outline with the marker; a recorded bar stays solid" do
      html =
        render_component(&Charts.bar/1,
          id: "saved",
          unit: :usd,
          rows: [
            %{label: "Diverted", value: 30},
            %{label: "Compression", value: 10, estimated: true}
          ]
        )

      doc = LazyHTML.from_fragment(html)

      [estimated] = doc |> LazyHTML.query("rect[data-estimated]") |> Enum.to_list()
      [style] = LazyHTML.attribute(estimated, "style")
      assert style =~ "stroke-dasharray"
      assert style =~ "fill-opacity: 0.3"
      assert estimated |> LazyHTML.text() =~ "Compression · $10.00 · estimated"

      solid = attr_of(doc, "rect[data-mark]:not([data-estimated])", "style")
      assert [solid_style] = solid
      refute solid_style =~ "dasharray"

      assert count(doc, "[data-basis=estimated]") == 1

      assert doc |> attr_of("[data-tip-headline]", "data-tip-headline") |> Enum.uniq() == [
               "Diverted · $30.00",
               "Compression · $10.00 · estimated"
             ]

      refute html =~ "hatch"
    end

    test "a whole-chart estimate dashes every bar and shows one marker" do
      doc =
        render_component(&Charts.bar/1,
          id: "avoidable",
          unit: :count,
          estimated: true,
          rows: [%{label: "a", value: 3}, %{label: "b", value: 1}]
        )
        |> LazyHTML.from_fragment()

      assert count(doc, "rect[data-estimated]") == 2
      assert count(doc, "[data-basis=estimated]") == 1
      assert [] == doc |> LazyHTML.query("[phx-hook=Fude]") |> Enum.to_list()
    end

    test "an estimated donut part is tinted with dashed edges and outlines the centre" do
      doc =
        render_component(&Charts.donut/1,
          id: "api",
          unit: :usd,
          center: true,
          rows: [%{label: "Max", value: 30, estimated: true}, %{label: "Pro", value: 10}]
        )
        |> LazyHTML.from_fragment()

      assert count(doc, "g[data-estimated][data-slice=Max] circle") == 3
      assert count(doc, "circle[data-slice=Pro]") == 1
      assert count(doc, "figcaption .ix-swatch-est") == 1
      assert count(doc, "figcaption [data-basis=estimated]") == 1
      assert count(doc, "[data-center].ix-money-est") == 1
      assert doc |> LazyHTML.query("g[data-estimated] desc") |> LazyHTML.text() =~ "estimated"
    end

    test "a recorded donut draws no estimate" do
      doc =
        render_component(&Charts.donut/1,
          id: "paid",
          unit: :usd,
          center: true,
          rows: [%{label: "a", value: 30}, %{label: "b", value: 10}]
        )
        |> LazyHTML.from_fragment()

      assert count(doc, "[data-estimated]") == 0
      assert count(doc, ".ix-money-est") == 0
      assert count(doc, "[data-basis]") == 0
    end

    test "an estimated stacked series is dashed and marked in the legend" do
      series = [
        %{key: "paid", points: [{"2026-10-01", 10}, {"2026-10-02", 20}]},
        %{key: "api-equivalent", points: [{"2026-10-01", 5}, {"2026-10-02", 5}], estimated: true}
      ]

      doc =
        doc(&Charts.stacked/1,
          id: "st",
          x: ["2026-10-01", "2026-10-02"],
          unit: :usd,
          series: series
        )

      dashed = attr_of(doc, "rect[data-estimated]", "style")
      assert length(dashed) == 2
      assert Enum.all?(dashed, &(&1 =~ "stroke-dasharray"))
      assert count(doc, "rect[data-series=paid][data-estimated]") == 0
      assert count(doc, "figcaption [data-basis=estimated]") == 1
      assert doc |> LazyHTML.query("rect[data-estimated] desc") |> LazyHTML.text() =~ "estimated"
    end
  end

  describe "donut centre caption" do
    test "a centred donut with no caption takes the unit's" do
      for {unit, caption} <- [usd: "total", count: "total", tokens: "tokens"] do
        doc =
          render_component(&Charts.donut/1,
            id: "d",
            unit: unit,
            center: true,
            rows: [%{label: "a", value: 3}]
          )
          |> LazyHTML.from_fragment()

        assert doc |> LazyHTML.query(".ix-donut-caption") |> LazyHTML.text() == caption
      end
    end

    test "the caller's caption wins, and a donut without a centre draws neither" do
      named =
        render_component(&Charts.donut/1,
          id: "d",
          unit: :usd,
          center: true,
          caption: "spend",
          rows: [%{label: "a", value: 3}]
        )

      assert named =~ ~s(<span class="ix-donut-caption">spend</span>)

      bare =
        render_component(&Charts.donut/1, id: "d", unit: :usd, rows: [%{label: "a", value: 3}])

      refute bare =~ "ix-donut-center"
      refute bare =~ "ix-donut-caption"
    end
  end

  test "a linked mark keeps an actual anchor and native geometry" do
    html =
      render_component(&Charts.bar/1,
        id: "linked",
        rows: [%{label: "A", value: 2, drill: "/requests?a=1"}],
        unit: :none
      )

    doc = LazyHTML.from_fragment(html)
    assert [_ | _] = doc |> LazyHTML.query("a[href='/requests?a=1']") |> Enum.to_list()
    assert [] == doc |> LazyHTML.query("[phx-hook=Fude]") |> Enum.to_list()
  end

  describe "format/2" do
    test "money carries its sign and bound outside the dollar sign" do
      assert Charts.format(Decimal.new("1234.5"), :usd) == "$1,234.50"
      assert Charts.format(-12.3, :usd) == "−$12.30"
      assert Charts.format(Decimal.new("0.004"), :usd) == "<$0.01"
      assert Charts.format("-0.004", :usd) == "−<$0.01"
      assert Charts.format(0, :usd) == "$0.00"
      assert Charts.format(nil, :usd) == "—"
    end

    # A Decimal count printed "1234567" and a float "1234567.0", ungrouped.
    @tag :regression
    test "tokens and counts group an integer, a float or a Decimal" do
      for unit <- [:tokens, :count] do
        assert Charts.format(1_234_567, unit) == "1,234,567"
        assert Charts.format(1_234_567.0, unit) == "1,234,567"
        assert Charts.format(Decimal.new("1234567"), unit) == "1,234,567"
        assert Charts.format(Decimal.new("1234567.00"), unit) == "1,234,567"
        assert Charts.format(0, unit) == "0"
        assert Charts.format(nil, unit) == "—"
      end
    end
  end

  describe "the units the chart components declare" do
    @source File.read!(Path.expand("../../../lib/ixway_web/components/charts.ex", __DIR__))

    # The unit atoms named in the `unit` attr docs of the chart components.
    defp declared_units do
      ~r/how values read \(`format\/2`\): ([^"]+?); never nil/
      |> Regex.scan(@source, capture: :all_but_first)
      |> List.flatten()
      |> Enum.flat_map(&Regex.scan(~r/`:([a-z_]+)`/, &1, capture: :all_but_first))
      |> List.flatten()
      |> Enum.map(&String.to_existing_atom/1)
      |> Enum.uniq()
      |> Enum.sort()
    end

    # A value each unit has its own clause for.
    @probes %{
      usd: 1234.5,
      unit_usd: 0.0474,
      tokens: 1_234_567.0,
      count: 1_234_567.0,
      ratio: 0.634,
      ms: 1500,
      minutes: 90,
      bytes: 2048
    }

    test "the declared set is the one this test knows" do
      assert declared_units() == Enum.sort([:none | Map.keys(@probes)])
    end

    test "every declared unit but :none is read by a clause of its own, not the fallback" do
      fallback = Charts.format(1234.5, :no_such_unit)
      assert fallback == "1234.5"

      for {unit, probe} <- @probes do
        refute Charts.format(probe, unit) == Charts.format(probe, :no_such_unit),
               "#{inspect(unit)} reads like the fallback; give `Charts.format/2` a clause for it"
      end
    end

    test ":none is the bare number and a nil value is an em dash in every unit" do
      assert Charts.format(1234.5, :none) == "1234.5"
      assert Charts.format(7, :none) == "7"

      for unit <- declared_units(), do: assert(Charts.format(nil, unit) == "—")
    end
  end
end
