defmodule IxwayWeb.BreakdownTest do
  @moduledoc """
  The breakdown panel's choice and order: a donut for up to six additive
  parts, bars beyond, the remainder then the unknowns last, and never a donut
  of a measure that cannot be summed.
  """

  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest

  alias IxwayWeb.Breakdown

  defp panel(assigns) do
    ~H"""
    <Breakdown.breakdown
      id="b"
      title="By model"
      label="Spend by model"
      rows={@rows}
      unit={@unit}
      total={assigns[:total]}
      token_total={assigns[:token_total]}
      colors={assigns[:colors]}
      max_bars={assigns[:max_bars] || 12}
    >
      <:empty>
        <p id="b-empty">Nothing here</p>
      </:empty>
      <:table>
        <table id="b-table"></table>
      </:table>
    </Breakdown.breakdown>
    """
  end

  defp doc(rows, opts \\ []) do
    assigns = opts |> Keyword.put_new(:unit, :usd) |> Keyword.put(:rows, rows) |> Map.new()
    (&panel/1) |> render_component(assigns) |> LazyHTML.from_fragment()
  end

  defp count(doc, selector), do: doc |> LazyHTML.query(selector) |> Enum.count()

  defp attrs(doc, selector, name),
    do:
      doc
      |> LazyHTML.query(selector)
      |> Enum.map(&(&1 |> LazyHTML.attribute(name) |> List.first()))

  # The legend's labels, in drawn order.
  defp legend(doc, id),
    do:
      doc
      |> LazyHTML.query("##{id} figcaption [data-flame-frame]")
      |> Enum.map(&String.trim(LazyHTML.text(&1)))

  # A linked bar chart is the native renderer: its row labels in drawn order.
  defp bar_labels(doc, id),
    do:
      doc
      |> LazyHTML.query("##{id} > div > [data-flame-frame]")
      |> Enum.map(&String.trim(LazyHTML.text(&1)))

  defp rows(count, extra \\ %{}) do
    for n <- 1..count do
      Map.merge(%{label: "m#{n}", value: n * 10, drill: "/models/m#{n}"}, extra)
    end
  end

  describe "donut or bars" do
    test "six additive parts are a donut with the total in its centre" do
      doc = doc(rows(6))

      assert count(doc, "#b-viz-chart #b-donut circle[data-slice]") == 6
      assert count(doc, "#b-bar") == 0

      assert String.trim(LazyHTML.text(LazyHTML.query(doc, "#b-donut [data-center]"))) ==
               "$210.00"

      # Ranked, never folded: six named parts and no synthetic remainder.
      assert legend(doc, "b-donut") == ~w(m6 m5 m4 m3 m2 m1)
    end

    test "seven parts are sorted bars" do
      doc = doc(rows(7))

      assert count(doc, "#b-donut") == 0
      assert count(doc, "#b-viz-chart #b-bar rect[data-mark]") == 7
      assert bar_labels(doc, "b-bar") == ~w(m7 m6 m5 m4 m3 m2 m1)
    end

    test "a remainder counts as a part: six rows and a remainder are bars" do
      assert count(doc(rows(5), total: 200), "#b-donut circle[data-slice]") == 6
      assert count(doc(rows(6), total: 300), "#b-donut") == 0
      assert count(doc(rows(6), total: 300), "#b-bar") == 1
    end

    test "a unit that cannot be summed is never a donut, however few the parts" do
      for unit <- [:ratio, :ms, :minutes, nil] do
        doc = doc([%{label: "a", value: 0.4}, %{label: "b", value: 0.2}], unit: unit)

        assert count(doc, "#b-donut") == 0, "#{inspect(unit)} drew a donut"
        assert count(doc, "[data-slice]") == 0
        assert count(doc, "#b-bar") == 1
      end

      assert Breakdown.mode(2, :ratio) == :bars
      assert Breakdown.mode(2, :ms) == :bars
      assert Breakdown.mode(6, :usd) == :donut
      assert Breakdown.mode(7, :usd) == :bars
      assert Breakdown.mode(2, [:usd, :ms]) == :bars
    end

    test "a ranking that cannot be summed gets no remainder" do
      rows = for n <- 1..5, do: %{label: "r#{n}", value: n / 10, drill: "/r/#{n}"}
      doc = doc(rows, unit: :ratio, total: 9, max_bars: 3)

      assert bar_labels(doc, "b-bar") == ~w(r5 r4 r3)
    end
  end

  describe "order" do
    test "the donut pins the remainder after the ranked parts and unknowns last" do
      rows = [
        %{label: "blind", value: nil},
        %{label: "small", value: 10},
        %{label: "big", value: 50},
        %{label: "partial", value: 99, unpriced: true}
      ]

      doc = doc(rows, total: 200)

      assert legend(doc, "b-donut") == ["big", "small", "other", "blind", "partial"]
      # other is what the rows leave of the total: 200 - 50 - 10 - 99.
      assert LazyHTML.text(LazyHTML.query(doc, "#b-donut circle[data-slice=other] desc")) =~
               "$41.00"

      # unknown is not zero: no arc for the row with no value.
      assert count(doc, "#b-donut circle[data-slice=blind]") == 0

      assert String.trim(LazyHTML.text(LazyHTML.query(doc, "#b-donut [data-center]"))) ==
               "$200.00"
    end

    test "bars fold the rows past the limit into other, then list the unpriced" do
      rows =
        rows(9) ++
          [
            %{label: "unpriced-a", value: nil, unpriced: true, drill: "/u/a"},
            %{label: "unpriced-b", value: 500, unpriced: true, drill: "/u/b"}
          ]

      doc = doc(rows, max_bars: 4)

      assert bar_labels(doc, "b-bar") == ~w(m9 m8 m7 other unpriced-a unpriced-b)
      # m1..m6 folded: 10 + 20 + 30 + 40 + 50 + 60.
      assert doc
             |> attrs("#b-bar [data-tip-headline^=other]", "data-tip-headline")
             |> Enum.uniq() == ["other · $210.00"]
    end

    test "bars add what the total holds beyond the rows to other" do
      doc = doc(rows(7), total: 300)

      assert bar_labels(doc, "b-bar") == ~w(m7 m6 m5 m4 m3 m2 m1 other)
      assert "other · $20.00" in attrs(doc, "#b-bar [data-tip-headline]", "data-tip-headline")
    end

    test "rows that are the whole total get no remainder" do
      doc = doc(rows(3), total: 60)
      assert legend(doc, "b-donut") == ~w(m3 m2 m1)
    end
  end

  describe "switches and table" do
    test "the table is behind Chart | Table and the chart is the default" do
      doc = doc(rows(3))

      assert count(doc, "#b-viz[data-view=chart] #b-viz-table #b-table") == 1
      assert count(doc, "#b-viz-show-chart[aria-pressed=true]") == 1
      assert count(doc, "#b-viz-show-table[aria-pressed=false]") == 1
    end

    test "there is no Cost | Tokens switch without token values" do
      doc = doc(rows(3))

      assert count(doc, "[data-measure-set]") == 0
      assert count(doc, "#b-donut-tokens") == 0
    end

    test "token values add the switch and the same encoding in tokens" do
      rows = [
        %{label: "priced", value: 5, tokens: 100},
        %{label: "free", value: nil, tokens: 900, unpriced: true},
        %{label: "blind", value: 1, tokens: nil}
      ]

      doc = doc(rows)

      assert count(doc, "#b-viz[data-measure=cost] [data-measure-set]") == 2
      assert count(doc, "#b-viz-as-cost #b-donut") == 1
      assert count(doc, "#b-viz-as-tokens #b-donut-tokens") == 1
      # Unpriced is a statement about cost: the row still ranks by its tokens.
      assert legend(doc, "b-donut") == ~w(priced blind free)
      assert legend(doc, "b-donut-tokens") == ~w(free priced blind)
      assert count(doc, "#b-donut-tokens circle[data-slice=blind]") == 0
    end

    test "both measures share one encoding" do
      rows = for n <- 1..6, do: %{label: "m#{n}", value: n, tokens: n * 100}
      doc = doc(rows, token_total: 5_000)

      assert count(doc, "#b-donut") == 0
      assert count(doc, "#b-bar") == 1
      assert count(doc, "#b-bar-tokens") == 1
    end

    test "no rows shows the empty slot and no chart or switch" do
      doc = doc([])

      assert count(doc, "#b-empty") == 1
      assert count(doc, "#b-viz") == 0
      assert count(doc, "#b-viz-switch") == 0
    end

    test "every id derives from the one id" do
      doc = doc(rows(3, %{tokens: 10}))

      for id <-
            ~w(b-panel b-viz b-viz-show-chart b-viz-show-table b-viz-measure-cost b-viz-measure-tokens b-viz-chart b-viz-table b-donut b-donut-tokens) do
        assert count(doc, "##{id}") == 1, "no ##{id}"
      end
    end
  end

  describe "colour" do
    test "without a mapping hues follow rank, as the donut always has" do
      doc = doc(rows(3))

      assert attrs(doc, "#b-donut circle[data-slice]", "style") == [
               "stroke: var(--flame-session-line)",
               "stroke: var(--flame-agent-line)",
               "stroke: var(--flame-turn-line)"
             ]
    end

    test "a view's mapping keeps an entity's colour whatever its rank" do
      colors = Breakdown.colors(~w(m1 m2))
      assert colors == %{"m1" => "session", "m2" => "agent"}

      first = doc(rows(3), colors: colors)
      second = doc([%{label: "m2", value: 1}, %{label: "m1", value: 9}], colors: colors)

      for doc <- [first, second] do
        assert attrs(doc, "#b-donut circle[data-slice=m1]", "style") ==
                 ["stroke: var(--flame-session-line)"]

        assert attrs(doc, "#b-donut circle[data-slice=m2]", "style") ==
                 ["stroke: var(--flame-agent-line)"]
      end

      # The row the mapping does not name is the view's "other" hue.
      assert attrs(first, "#b-donut circle[data-slice=m3]", "style") ==
               ["stroke: var(--flame-overhead-line)"]
    end

    test "a row's key, not its label, is what the mapping names" do
      rows = [%{key: {:model, 1}, label: "shown name", value: 3}]
      doc = doc(rows, colors: %{{:model, 1} => "block"})

      assert attrs(doc, "#b-donut circle[data-slice]", "style") ==
               ["stroke: var(--flame-block-line)"]
    end

    test "the remainder is the neutral hue" do
      doc = doc(rows(2), total: 100, colors: Breakdown.colors(~w(m1 m2)))

      assert attrs(doc, "#b-donut circle[data-slice=other]", "style") ==
               ["stroke: var(--flame-overhead-line)"]
    end
  end

  test "without a table slot the rows are listed by the shared table" do
    assigns = %{rows: [%{label: "only", value: "4.50", tokens: 1_234}]}

    html =
      render_component(
        fn assigns ->
          ~H"""
          <Breakdown.breakdown
            id="d"
            title="By model"
            rows={@rows}
            unit={:usd}
            heading="Model"
            measure="Spend"
          />
          """
        end,
        assigns
      )

    doc = LazyHTML.from_fragment(html)
    assert count(doc, "#d-viz-table") == 1
    assert LazyHTML.text(LazyHTML.query(doc, "#d-viz-table")) =~ "only"
    assert LazyHTML.text(LazyHTML.query(doc, "#d-viz-table")) =~ "$4.50"
    assert LazyHTML.text(LazyHTML.query(doc, "#d-viz-table")) =~ "1,234"
  end

  defp render_doc(fun, assigns), do: fun |> render_component(assigns) |> LazyHTML.from_fragment()

  defp default_table(rows, extra \\ %{}) do
    assigns = Map.merge(%{rows: rows, columns: [], total: nil, panel_id: nil}, extra)

    render_doc(
      fn assigns ->
        ~H"""
        <Breakdown.breakdown
          id="t"
          panel_id={@panel_id}
          title="Spend by person"
          rows={@rows}
          unit={:usd}
          total={@total}
          heading="Person"
          measure="Spend"
          columns={@columns}
        />
        """
      end,
      assigns
    )
  end

  describe "the default table" do
    test "money cells carry the +N and UNPRICED states and the estimate outline" do
      rows = [
        %{label: "ada", value: "412.07", unpriced_count: 3, unpriced_href: "/requests?u=1"},
        %{label: "grace", value: nil, unpriced_count: 12},
        %{label: "linus", value: "9.50", estimated: true},
        %{label: "local", value: nil, unpriced: true}
      ]

      doc = default_table(rows)
      table = doc |> LazyHTML.query("#t-viz-table") |> LazyHTML.text()

      assert table =~ "$412.07"
      assert count(doc, "#t-viz-table .ix-money-more") == 1
      assert attrs(doc, "#t-viz-table a.ix-money-more", "href") == ["/requests?u=1"]
      assert table |> String.split("UNPRICED") |> length() == 3
      assert count(doc, "#t-viz-table .ix-money-est") == 1
    end

    test "extra columns keep the page's own measures, formatted by unit" do
      rows = [%{label: "ada", value: "4.50", requests: 1_234, input: 5_000_000, ttft: nil}]

      doc =
        default_table(rows, %{
          columns: [
            %{label: "Requests", field: :requests, unit: :count},
            %{label: "Input", field: :input, unit: :tokens},
            %{label: "TTFT p50", field: :ttft, unit: :ms}
          ]
        })

      table = doc |> LazyHTML.query("#t-viz-table") |> LazyHTML.text()

      for text <- ["Requests", "Input", "TTFT p50", "1,234", "5,000,000", "—"],
          do: assert(table =~ text, "missing #{text}")
    end

    test "the remainder of a stated total is pinned under the table" do
      doc = default_table([%{label: "ada", value: 60}], %{total: 100})

      assert doc |> LazyHTML.query("#t-other") |> LazyHTML.text() =~ "$40.00"
      assert count(default_table([%{label: "ada", value: 60}]), "#t-other") == 0
    end

    test "a page can keep its panel id" do
      assert count(default_table([%{label: "a", value: 1}], %{panel_id: "kept"}), "section#kept") ==
               1
    end
  end

  describe "empty state" do
    test "no rows and no slot is the shared empty state, named by its reason" do
      doc =
        render_doc(
          fn assigns ->
            ~H"""
            <Breakdown.breakdown
              id="e"
              title="Spend by person"
              rows={[]}
              unit={:usd}
              empty_reason={:filtered}
              empty_title="No people match these filters"
            />
            """
          end,
          %{}
        )

      assert count(doc, "#e-empty.ix-empty[data-reason=filtered]") == 1
      assert doc |> LazyHTML.query("#e-empty") |> LazyHTML.text() =~ "No people match"
      assert count(doc, "#e-viz") == 0
    end
  end

  describe "estimated" do
    test "the panel's estimated flag dashes every part and every money cell" do
      doc =
        render_doc(
          fn assigns ->
            ~H"""
            <Breakdown.breakdown
              id="x"
              title="Avoidable by cause"
              rows={[%{label: "a", value: 3}, %{label: "b", value: 1}]}
              unit={:usd}
              estimated
            />
            """
          end,
          %{}
        )

      assert count(doc, "#x-donut g[data-estimated]") == 2
      assert count(doc, "#x-viz-table .ix-money-est") == 2
    end
  end

  describe "colors/2" do
    test "ranks {key, value} pairs, largest first, unknown last, ties by key" do
      colors = Breakdown.colors([{"small", 1}, {"none", nil}, {"big", "9.5"}, {"also", 1}])

      assert colors == %{
               "big" => "session",
               "also" => "agent",
               "small" => "turn",
               "none" => "message"
             }
    end

    test "names at most the palette's hues, or fewer with limit" do
      keys = for n <- 1..8, do: "k#{n}"

      assert map_size(Breakdown.colors(keys)) == length(IxwayWeb.Charts.palette())
      assert Breakdown.colors(keys, limit: 2) == %{"k1" => "session", "k2" => "agent"}
      assert Breakdown.hue(Breakdown.colors(keys), "k8") == IxwayWeb.Charts.other_hue()
    end

    test "the same key wears the same hue in a donut, a stacked chart and a line" do
      colors = Breakdown.colors([{"sonnet", 10}, {"haiku", 30}])

      donut =
        render_doc(&IxwayWeb.Charts.donut/1,
          id: "d",
          colors: colors,
          unit: :usd,
          rows: [%{label: "sonnet", value: 10}, %{label: "haiku", value: 30}]
        )

      series = [
        %{key: "sonnet", points: [{"2026-10-01", 1}, {"2026-10-02", 2}]},
        %{key: "haiku", points: [{"2026-10-01", 3}, {"2026-10-02", 4}]}
      ]

      stacked =
        render_doc(&IxwayWeb.Charts.stacked/1,
          id: "s",
          colors: colors,
          unit: :usd,
          x: ["2026-10-01", "2026-10-02"],
          series: Enum.reverse(series)
        )

      line =
        render_doc(&IxwayWeb.Charts.line/1, id: "l", colors: colors, unit: :usd, series: series)

      assert attrs(donut, "circle[data-slice=haiku]", "style") ==
               ["stroke: var(--flame-session-line)"]

      assert attrs(donut, "circle[data-slice=sonnet]", "style") ==
               ["stroke: var(--flame-agent-line)"]

      assert attrs(stacked, "rect[data-series=haiku]", "style") |> Enum.uniq() ==
               [
                 "fill: var(--flame-session-fill); stroke: var(--flame-session-line); stroke-width: 0.5"
               ]

      assert attrs(stacked, "rect[data-series=sonnet]", "style") |> Enum.uniq() ==
               [
                 "fill: var(--flame-agent-fill); stroke: var(--flame-agent-line); stroke-width: 0.5"
               ]

      assert attrs(line, "polyline[data-series=haiku]", "style") ==
               ["stroke: var(--flame-session-line)"]

      assert attrs(line, "polyline[data-series=sonnet]", "style") ==
               ["stroke: var(--flame-agent-line)"]
    end

    test "an entity outside the mapping takes the other hue in every chart" do
      colors = Breakdown.colors(["sonnet"])

      donut =
        render_doc(&IxwayWeb.Charts.donut/1,
          id: "d",
          colors: colors,
          unit: :usd,
          rows: [%{label: "sonnet", value: 10}, %{label: "stranger", value: 5}]
        )

      stacked =
        render_doc(&IxwayWeb.Charts.stacked/1,
          id: "s",
          colors: colors,
          unit: :count,
          x: ["2026-10-01"],
          series: [%{key: "stranger", points: [{"2026-10-01", 1}]}]
        )

      assert attrs(donut, "circle[data-slice=stranger]", "style") ==
               ["stroke: var(--flame-overhead-line)"]

      assert [style] = attrs(stacked, "rect[data-series=stranger]", "style")
      assert style =~ "--flame-overhead-line"
    end

    test "nothing is ever painted lime or a route tint, even from a bad mapping" do
      bad = %{"a" => "primary", "b" => "route-local", "c" => "route-cloud"}
      rows = for key <- ~w(a b c d), do: %{label: key, value: 2}

      html =
        [
          render_component(&IxwayWeb.Charts.donut/1,
            id: "d",
            colors: bad,
            unit: :usd,
            rows: rows
          ),
          render_component(&IxwayWeb.Charts.donut/1, id: "d2", unit: :usd, rows: rows),
          render_component(&IxwayWeb.Charts.stacked/1,
            id: "s",
            colors: bad,
            unit: :usd,
            x: ["x"],
            series: for(key <- ~w(a b c), do: %{key: key, points: [{"x", 1}]})
          ),
          render_component(&IxwayWeb.Charts.line/1,
            id: "l",
            colors: bad,
            unit: :usd,
            series: for(key <- ~w(a b c), do: %{key: key, points: [{"2026-10-01", 1}]})
          ),
          (&panel/1) |> render_component(%{rows: rows, unit: :usd, colors: bad}),
          (&panel/1) |> render_component(%{rows: rows(9), unit: :usd, colors: bad})
        ]
        |> Enum.join()

      for banned <- ["primary", "lime", "route-local", "route-cloud"],
          do: refute(html =~ "var(--#{banned}", "painted #{banned}")

      refute html =~ "--flame-primary"

      for hue <- Map.values(Breakdown.colors(for n <- 1..9, do: n)),
          do: assert(hue in IxwayWeb.Charts.palette())
    end
  end
end
