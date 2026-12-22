defmodule IxwayWeb.DashboardComponentsTest do
  @moduledoc """
  The three affordances every drill renders through (ADR-0064): the
  identity chip, the stat tile and the action cell each take an `href` and
  each renders a non-link for `nil` — which is the contract that lets
  `IxwayWeb.Drill.to/2` return `nil` for a missing anchor without a single
  template branching on it.
  """

  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest

  alias IxwayWeb.{DashboardComponents, DashboardMetrics}

  describe "panel" do
    test "the title block takes the slack, so the (i) and actions sit together at the right" do
      assigns = %{}

      html =
        rendered_to_string(~H"""
        <DashboardComponents.panel title="Volume">
          <:info>Definition.</:info>
          <:actions><a href="/x">Open</a></:actions>
          body
        </DashboardComponents.panel>
        """)

      title_block =
        html |> LazyHTML.from_fragment() |> LazyHTML.query(".ix-panel-head > div.flex-1")

      assert Enum.count(title_block) == 1
    end
  end

  describe "editor_surface" do
    test "the dismiss button says Cancel by default and takes another word for a read-only dialog" do
      assigns = %{}

      default =
        rendered_to_string(~H"""
        <DashboardComponents.editor_surface id="edit" title="Event">
          body
        </DashboardComponents.editor_surface>
        """)

      read_only =
        rendered_to_string(~H"""
        <DashboardComponents.editor_surface id="detail" title="Event" cancel_label="Close">
          body
        </DashboardComponents.editor_surface>
        """)

      assert dismiss_text(default, "#edit-cancel") == "Cancel"
      assert dismiss_text(read_only, "#detail-cancel") == "Close"
    end
  end

  defp dismiss_text(html, selector) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.text()
    |> String.trim()
  end

  describe "term" do
    test "a stored token renders as a phrase with its meaning on hover" do
      html = render_component(&DashboardComponents.term/1, axis: :archetype, value: "debug_loop")

      assert html =~ "Debug loop"
      # The shared top-layer tip (assets/js/popovers.js) shows it, not
      # daisyUI's CSS tooltip, which every clipping panel cut off.
      refute html =~ "tooltip"
      assert html =~ ~s(data-tip="repeated diagnose, change, verify cycles")
    end

    test "the axis decides the meaning, since a token can sit on two of them" do
      activity = render_component(&DashboardComponents.term/1, axis: :activity, value: "review")

      kind =
        render_component(&DashboardComponents.term/1, axis: :work_product_kind, value: "review")

      assert activity =~ "render judgment"
      assert kind =~ "a delivered evaluation"
    end

    test "without an axis it reads as a phrase and offers no tip" do
      html = render_component(&DashboardComponents.term/1, value: "pull_request")

      assert html =~ "Pull request"
      refute html =~ "tooltip"
      refute html =~ "data-tip"
    end

    test "a value the axis does not define still reads, just without a tip" do
      html = render_component(&DashboardComponents.term/1, axis: :archetype, value: "unplaced")

      assert html =~ "Unplaced"
      refute html =~ "data-tip"
    end

    test "nil renders an empty span, so an unlabeled cell needs no guard" do
      html = render_component(&DashboardComponents.term/1, axis: :archetype, value: nil)

      refute html =~ "data-tip"
      assert html |> String.replace(~r/<[^>]*>/, "") |> String.trim() == ""
    end

    # A hover-only tip is a definition a keyboard never reaches. The phrase
    # takes focus (which opens the shared tip), and carries the
    # meaning as its description rather than as text read in every cell.
    test "a defined term takes focus and hands its meaning to a screen reader" do
      html = render_component(&DashboardComponents.term/1, axis: :archetype, value: "debug_loop")

      assert [term] =
               html
               |> LazyHTML.from_fragment()
               |> LazyHTML.query(~s([data-tip] [role="term"][tabindex="0"]))
               |> Enum.to_list()

      assert LazyHTML.attribute(term, "aria-description") == [
               "repeated diagnose, change, verify cycles"
             ]

      assert LazyHTML.text(term) =~ "Debug loop"
    end

    test "an undefined term is not a tab stop" do
      html = render_component(&DashboardComponents.term/1, value: "pull_request")

      refute html =~ "tabindex"
      refute html =~ "aria-description"
    end
  end

  # Inside a table: an HTML parser drops a `<th>` that arrives on its own.
  defp header(sort) do
    assigns = %{sort: sort}

    rendered_to_string(~H"""
    <table>
      <thead>
        <tr>
          <DashboardComponents.sort_header
            label="Started"
            field={:started_at}
            table="runs"
            sort={@sort}
          />
        </tr>
      </thead>
    </table>
    """)
    |> LazyHTML.from_fragment()
  end

  describe "sort_header" do
    # `aria-sort` is a column header's property; on the button inside it a
    # screen reader never announced the direction.
    test "the header, not its button, says which way the column sorts" do
      doc = header({:started_at, :desc})

      assert [_] =
               doc
               |> LazyHTML.query(
                 ~s(th[scope="col"][aria-sort="descending"] > button#sort-runs-started_at)
               )
               |> Enum.to_list()

      assert doc |> LazyHTML.query("button[aria-sort]") |> Enum.to_list() == []
    end

    test "an inactive column is scoped and says it is unsorted" do
      doc = header({:other, :asc})

      assert [_] = doc |> LazyHTML.query(~s(th[scope="col"][aria-sort="none"])) |> Enum.to_list()
    end
  end

  describe "short_id" do
    test "with an href it is the anchor itself" do
      html =
        render_component(&DashboardComponents.short_id/1,
          id: "chip",
          value: "0f1e2d3c-4b5a",
          href: "/sessions/0f1e2d3c-4b5a"
        )

      assert html =~ ~s(href="/sessions/0f1e2d3c-4b5a")
      assert html =~ ~s(data-phx-link="redirect")
      assert html =~ ~s(id="chip")
      assert html =~ "0f1e2d3c"
    end

    test "without one it is the plain chip, and nil is a dash" do
      html = render_component(&DashboardComponents.short_id/1, id: "chip", value: "abc")
      refute html =~ "<a "
      assert html =~ ~s(id="chip")

      assert render_component(&DashboardComponents.short_id/1, value: nil) =~ "—"
    end
  end

  describe "stat basis" do
    defp based_stat(assigns) do
      ~H"""
      <DashboardMetrics.stat id="tile" label="Saved" basis={@basis} estimated={@estimated}>
        $1.00
      </DashboardMetrics.stat>
      """
    end

    defp stat_doc(assigns),
      do:
        render_component(&based_stat/1, Keyword.merge([basis: nil, estimated: false], assigns))
        |> LazyHTML.from_fragment()

    test "a plain tile carries no marker and no dashed border" do
      doc = stat_doc([])
      assert [] == doc |> LazyHTML.query(".ix-basis") |> Enum.to_list()
      assert [] == doc |> LazyHTML.query(".ix-stat-est") |> Enum.to_list()
    end

    test "a measured tile has the marker beside its label and stays solid" do
      doc = stat_doc(basis: :measured)
      assert doc |> LazyHTML.query(".ix-label .ix-basis") |> LazyHTML.text() =~ "measured"
      assert [] == doc |> LazyHTML.query(".ix-stat-est") |> Enum.to_list()
    end

    test "an estimated or mixed tile is dashed and says so" do
      for {assigns, word} <- [
            {[estimated: true], "estimated"},
            {[basis: :estimated], "estimated"},
            {[basis: :mixed], "mixed"}
          ] do
        doc = stat_doc(assigns)
        assert [_] = doc |> LazyHTML.query("#tile.ix-stat-est") |> Enum.to_list()
        assert doc |> LazyHTML.query(".ix-label .ix-basis") |> LazyHTML.text() =~ word
      end
    end
  end

  describe "stat" do
    defp stat(assigns) do
      ~H"""
      <DashboardMetrics.stat id="tile" label="Requests" href={@href}>42</DashboardMetrics.stat>
      """
    end

    test "with an href the whole tile navigates" do
      html = render_component(&stat/1, href: "/requests?window=day")

      assert html =~ ~s(href="/requests?window=day")
      assert html =~ ~s(data-phx-link="redirect")
      assert html =~ ~s(id="tile")
      assert html =~ "hover:bg-base-200/60"
      assert html =~ "42"
    end

    test "without one it is the tile it always was" do
      html = render_component(&stat/1, href: nil)

      refute html =~ "<a "
      assert html =~ ~s(id="tile")
      assert html =~ "42"
    end
  end

  describe "drill" do
    test "an entity target is an arrow, a scope target a magnifying glass" do
      detail =
        render_component(&DashboardComponents.drill/1,
          id: "row-1-drill",
          href: "/requests/1",
          kind: :detail,
          label: "Open request"
        )

      assert detail =~ ~s(href="/requests/1")
      assert detail =~ ~s(data-phx-link="redirect")
      assert detail =~ ~s(aria-label="Open request")
      assert detail =~ "hero-arrow-right"
      assert detail =~ ~s(id="row-1-drill")

      scope =
        render_component(&DashboardComponents.drill/1,
          href: "/requests?model=x",
          kind: :scope,
          label: "Requests for x"
        )

      assert scope =~ "hero-magnifying-glass"
      refute scope =~ "hero-arrow-right"
    end

    test "nil is an inert dash, never a link to nowhere" do
      html =
        render_component(&DashboardComponents.drill/1,
          id: "row-2-drill",
          href: nil,
          kind: :detail,
          label: "Open request"
        )

      refute html =~ "<a "
      assert html =~ ~s(id="row-2-drill")
      assert html =~ "—"
    end
  end

  describe "empty_state" do
    defp empty(assigns) do
      ~H"""
      <DashboardComponents.empty_state reason={:none_yet} title="No requests yet">
        Point a harness at the gateway and its traffic shows up here.
      </DashboardComponents.empty_state>
      """
    end

    # The body tells a reader why the table is empty and what to do about
    # it, so it sits on a text rung and not the decorative /30-/50 ones,
    # which fall under 4.5:1 against the light theme's surfaces.
    test "a reason sets the mark, and a filtered state offers Clear filters" do
      filtered =
        render_component(&DashboardComponents.empty_state/1, reason: :filtered, title: "None")

      assert filtered =~ ~s(data-reason="filtered")
      assert filtered =~ "hero-funnel"
      assert filtered =~ ~s(phx-click="clear")
      assert filtered =~ "Clear filters"

      window =
        render_component(&DashboardComponents.empty_state/1, reason: :window, title: "None")

      assert window =~ "hero-calendar"
      refute window =~ "Clear filters"

      without =
        render_component(&DashboardComponents.empty_state/1,
          reason: :filtered,
          title: "None",
          clear_event: nil
        )

      refute without =~ "Clear filters"
    end

    test "an action replaces Clear filters" do
      html =
        render_component(&DashboardComponents.empty_state/1,
          reason: :filtered,
          title: "None",
          action: [%{__slot__: :action, inner_block: fn _, _ -> "Show every outcome" end}]
        )

      assert html =~ "Show every outcome"
      refute html =~ "Clear filters"
    end

    test "the explanation is no fainter than the /60 text rung" do
      [body] =
        render_component(&empty/1, %{})
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("div > div")
        |> Enum.to_list()

      assert LazyHTML.text(body) =~ "Point a harness"
      assert text_opacity(body) >= 60
    end
  end

  describe "duration" do
    test "reads through the dashboard's one duration rule, and nil is a dash" do
      assert render_component(&DashboardComponents.duration/1, ms: 90_000) =~ "1m 30s"
      assert render_component(&DashboardComponents.duration/1, ms: 1_500) =~ "1.5s"
      assert render_component(&DashboardComponents.duration/1, ms: 412) =~ "412ms"
      assert render_component(&DashboardComponents.duration/1, ms: nil) =~ "—"
    end
  end

  defp text_opacity(node) do
    [class] = LazyHTML.attribute(node, "class")
    [rung] = Regex.run(~r{text-base-content/(\d+)}, class, capture: :all_but_first)
    String.to_integer(rung)
  end

  test "direct dashboard calls retain slots, defaults and unpriced amounts" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <DashboardComponents.stat label="Spend">
        <:info>Excludes requests without a price.</:info>
        <DashboardComponents.money amount={nil} unpriced />
      </DashboardComponents.stat>
      """)

    assert html =~ "About Spend"
    assert html =~ "Excludes requests without a price."
    assert html =~ "UNPRICED"
    refute html =~ "$0"
    assert render_component(&DashboardComponents.token_count/1, count: nil) =~ "—"
    assert DashboardComponents.percent_of(nil, 10) == "—"
    assert DashboardComponents.lead_unit(10, priced: 4) == :tokens
  end

  test "shares accept a decimal on either side and keep a zero denominator unknown" do
    assert DashboardMetrics.percent_of(Decimal.new("1.5"), 3) == "50.0%"
    assert DashboardMetrics.percent_of(1.5, Decimal.new("6")) == "25.0%"
    assert DashboardMetrics.percent_of(1, Decimal.new("0.00")) == "—"
    assert DashboardMetrics.percent_of(Decimal.new("1.5"), 0.0) == "—"
    assert DashboardMetrics.percent_of(0, Decimal.new("6")) == "0.0%"
  end

  describe "money" do
    test "headline money rounds to the cent like the table and exposes the exact amount" do
      html =
        render_component(&DashboardMetrics.money/1,
          amount: Decimal.new("12.34567"),
          compact: true
        )

      assert html =~ "$12.35"
      assert html =~ ~s(data-tip="$12.34567")
      assert html =~ ~s(tabindex="0")

      # A sub-cent amount is the same bound in a tile as in a table cell,
      # never rounded up to a cent nobody spent, never down to free.
      for amount <- ["0.000001", "-0.000001"] do
        compact =
          render_component(&DashboardMetrics.money/1,
            amount: Decimal.new(amount),
            compact: true
          )

        cell = render_component(&DashboardMetrics.money/1, amount: Decimal.new(amount))
        assert compact =~ "&lt;$0.01"
        assert cell =~ "&lt;$0.01"
        refute compact =~ "~$"
        refute compact =~ ">$0.01<"
      end
    end

    test "compact money preserves exact zero and unknown states" do
      html =
        render_component(&DashboardMetrics.money/1, amount: Decimal.new("0"), compact: true)

      assert html =~ "$0.00"
      refute html =~ "~$"
      assert render_component(&DashboardMetrics.money/1, amount: nil, compact: true) =~ "—"

      assert render_component(&DashboardMetrics.money/1,
               amount: nil,
               unpriced: true,
               compact: true
             ) =~ "UNPRICED"
    end

    test "an amount reads to the cent, never to four decimals" do
      assert render_component(&DashboardMetrics.money/1, amount: Decimal.new("2383.8080")) =~
               "$2,383.81"

      assert render_component(&DashboardMetrics.money/1, amount: Decimal.new("-1214.8778")) =~
               "−$1,214.88"
    end

    test "the dollars group and the cents never do" do
      assert DashboardMetrics.format_usd(Decimal.new("1234567.891")) == "1,234,567.89"
      assert DashboardMetrics.format_usd(Decimal.new("-1234567.891")) == "-1,234,567.89"
      assert DashboardMetrics.format_usd(Decimal.new("999.99")) == "999.99"
      assert DashboardMetrics.format_usd(Decimal.new("1000")) == "1,000.00"
    end

    test "a real cost under half a cent renders as a bound, never as free" do
      assert render_component(&DashboardMetrics.money/1, amount: Decimal.new("0.0004")) =~
               "&lt;$0.01"

      assert render_component(&DashboardMetrics.money/1, amount: Decimal.new("-0.0004")) =~
               "−&lt;$0.01"

      refute render_component(&DashboardMetrics.money/1, amount: Decimal.new("0.0004")) =~
               "$&lt;"
    end

    test "a measured zero is still a zero" do
      assert render_component(&DashboardMetrics.money/1, amount: Decimal.new("0")) =~ "$0.00"
    end

    test "nil is not zero, and unpriced is neither" do
      assert render_component(&DashboardMetrics.money/1, amount: nil) =~ "—"

      assert render_component(&DashboardMetrics.money/1,
               amount: Decimal.new("1.5"),
               unpriced: true
             ) =~ "UNPRICED"
    end

    test "floats and numeric strings read the same as a decimal" do
      assert DashboardMetrics.format_usd(2383.808) == "2,383.81"
      assert DashboardMetrics.format_usd("2383.8080") == "2,383.81"
      assert DashboardMetrics.format_usd(0) == "0.00"
      assert render_component(&DashboardMetrics.money/1, amount: 2383.808) =~ "$2,383.81"
      assert render_component(&DashboardMetrics.money/1, amount: "2383.8080") =~ "$2,383.81"
    end

    test "unit money reads one request's cost to four decimals" do
      unit = fn assigns ->
        render_component(&DashboardMetrics.money/1, Keyword.put(assigns, :unit, true))
      end

      assert unit.(amount: Decimal.new("0.047412")) =~ "$0.0474"
      assert unit.(amount: Decimal.new("0.00004")) =~ "&lt;$0.0001"
      assert unit.(amount: Decimal.new("-0.0474")) =~ "−$0.0474"
      assert unit.(amount: Decimal.new("0")) =~ "$0.0000"
      assert unit.(amount: nil) =~ "—"
      refute unit.(amount: nil) =~ "$"
      assert unit.(amount: Decimal.new("0.0474"), unpriced: true) =~ "UNPRICED"
      refute unit.(amount: Decimal.new("0.0474"), unpriced: true) =~ "$0.0474"
      assert unit.(amount: nil, pending: true) =~ "loading-dots"

      compact = unit.(amount: Decimal.new("0.047412"), compact: true)
      assert compact =~ "$0.0474"
      assert compact =~ ~s(data-tip="$0.047412")

      # Without `unit`, the same amount is paid money, to the cent.
      assert render_component(&DashboardMetrics.money/1, amount: Decimal.new("0.047412")) =~
               "$0.05"
    end
  end

  describe "money value states" do
    defp money(assigns), do: render_component(&DashboardMetrics.money/1, assigns)
    defp money_doc(assigns), do: assigns |> money() |> LazyHTML.from_fragment()

    test "without the new attributes an amount renders exactly as before" do
      # The element and its text are unchanged; only blank lines between
      # the component's alternatives differ.
      assert String.trim(money(amount: Decimal.new("12.5"))) ==
               ~s(<span phx-r class="tabular-nums ">\n  $12.50\n</span>)

      for assigns <- [[amount: 1], [amount: 1, compact: true], [amount: nil], [unpriced: true]] do
        html = money(assigns)
        refute html =~ "ix-money-est"
        refute html =~ "ix-money-sub"
        refute html =~ "withheld"
      end
    end

    test "the decision table: dash, UNPRICED, subtotal with +N, amount" do
      assert money(amount: nil, unpriced_count: 0) =~ "—"
      assert money(amount: nil, unpriced_count: nil) =~ "—"

      unpriced = money(amount: nil, unpriced_count: 12)
      assert unpriced =~ "UNPRICED"
      refute unpriced =~ "—"
      assert unpriced =~ ~s(title="12 unpriced requests are not in this amount: usage is known)

      subtotal = money_doc(amount: Decimal.new("412.07"), unpriced_count: 3)

      assert subtotal |> LazyHTML.query(".ix-money-sub .tabular-nums") |> LazyHTML.text() =~
               "$412.07"

      [badge] = subtotal |> LazyHTML.query(".ix-money-more") |> Enum.to_list()
      assert badge |> LazyHTML.text() =~ "+3"
      assert LazyHTML.attribute(badge, "title") == ["3 unpriced requests are not in this amount"]
      refute money(amount: Decimal.new("412.07"), unpriced_count: 3) =~ "UNPRICED"

      plain = money(amount: Decimal.new("412.07"), unpriced_count: 0)
      assert plain =~ "$412.07"
      refute plain =~ "ix-money-more"
    end

    test "a subtotal's badge links the excluded rows when given a href" do
      doc =
        money_doc(amount: Decimal.new("1"), unpriced_count: 1_204, unpriced_href: "/requests?u=1")

      assert [_] =
               doc |> LazyHTML.query(~s(a.ix-money-more[href="/requests?u=1"])) |> Enum.to_list()

      assert doc |> LazyHTML.query(".ix-money-more") |> LazyHTML.text() =~ "+1,204"
      assert doc |> LazyHTML.query(".ix-money-more .sr-only") |> LazyHTML.text() =~ "unpriced"

      unlinked = money_doc(amount: Decimal.new("1"), unpriced_count: 2)
      assert [] == unlinked |> LazyHTML.query("a.ix-money-more") |> Enum.to_list()
    end

    test "a measured zero subtotal is still $0.00, never a dash" do
      html = money(amount: Decimal.new("0"), unpriced_count: 4)
      assert html =~ "$0.00"
      assert html =~ "+4"
    end

    test "withheld is a word, not a dash and not the amount" do
      html = money(amount: Decimal.new("88.2"), withheld: true)
      assert html =~ "withheld"
      refute html =~ "$88.20"
      refute html =~ "—"
      assert money(amount: nil, withheld: true) =~ "withheld"
      assert money(amount: nil, withheld: true, pending: true) =~ "loading-dots"
    end

    test "unpriced wins over an amount and a count; pending wins over all" do
      assert money(amount: Decimal.new("1"), unpriced: true, unpriced_count: 3) =~ "UNPRICED"
      refute money(amount: Decimal.new("1"), unpriced: true, unpriced_count: 3) =~ "+3"
      assert money(amount: Decimal.new("1"), pending: true, unpriced_count: 3) =~ "loading-dots"
    end

    test "an estimate is outlined dashed in every amount form, never around absence" do
      for assigns <- [
            [amount: Decimal.new("88.2")],
            [amount: Decimal.new("88.2"), compact: true],
            [amount: Decimal.new("0.0474"), unit: true],
            [amount: Decimal.new("88.2"), unpriced_count: 2]
          ] do
        doc = money_doc(Keyword.put(assigns, :estimated, true))
        [outline] = doc |> LazyHTML.query(".ix-money-est") |> Enum.to_list()
        assert outline |> LazyHTML.text() =~ "$"
        assert outline |> LazyHTML.text() =~ "estimated"
        assert LazyHTML.attribute(outline, "title") == ["Estimated — not a recorded amount"]
      end

      for assigns <- [
            [amount: nil],
            [amount: nil, unpriced_count: 3],
            [unpriced: true],
            [withheld: true]
          ] do
        refute money(Keyword.put(assigns, :estimated, true)) =~ "ix-money-est", inspect(assigns)
      end

      assert money(amount: Decimal.new("0.0474"), unit: true, estimated: true) =~ "$0.0474"
    end

    test "unpriced_text/1 is one wording, singular, plural and grouped" do
      assert DashboardMetrics.unpriced_text(1) == "1 unpriced request is not in this amount"
      assert DashboardMetrics.unpriced_text(3) == "3 unpriced requests are not in this amount"

      assert DashboardMetrics.unpriced_text(12_345) ==
               "12,345 unpriced requests are not in this amount"
    end
  end

  describe "basis_marker" do
    defp marker(assigns),
      do: render_component(&DashboardMetrics.basis_marker/1, assigns) |> LazyHTML.from_fragment()

    test "each kind is a word with a title; estimates are dashed" do
      for {kind, word, dashed?} <- [
            {:measured, "measured", false},
            {:estimated, "estimated", true},
            {:mixed, "mixed", true}
          ] do
        [node] = marker(kind: kind) |> LazyHTML.query(".ix-basis") |> Enum.to_list()
        assert node |> LazyHTML.text() |> String.trim() == word
        assert LazyHTML.attribute(node, "title") == [DashboardMetrics.basis_title(kind)]
        [class] = LazyHTML.attribute(node, "class")
        assert String.contains?(class, "is-estimated") == dashed?, inspect(kind)
        assert class =~ "badge"
      end
    end

    test "a label replaces the word, not the drawing or the title" do
      [node] =
        marker(kind: :estimated, label: "API-equivalent")
        |> LazyHTML.query(".ix-basis")
        |> Enum.to_list()

      assert node |> LazyHTML.text() |> String.trim() == "API-equivalent"
      assert LazyHTML.attribute(node, "data-basis") == ["estimated"]
      assert LazyHTML.attribute(node, "title") == ["Estimated — not a recorded amount"]
    end
  end

  describe "delimit/1" do
    test "groups an integer, a whole float and a Decimal alike" do
      assert DashboardMetrics.delimit(1_234_567) == "1,234,567"
      assert DashboardMetrics.delimit(1_234_567.0) == "1,234,567"
      assert DashboardMetrics.delimit(Decimal.new("1234567")) == "1,234,567"
      assert DashboardMetrics.delimit(-1_234) == "-1,234"
      assert DashboardMetrics.delimit(0) == "0"
      assert DashboardMetrics.delimit(nil) == "—"
    end

    test "a token count's component groups a Decimal count" do
      assert render_component(&DashboardMetrics.token_count/1, count: Decimal.new("18940")) =~
               "18,940"
    end
  end

  describe "lead_unit/2" do
    test "Spend leads while at least half the requests are priced" do
      assert DashboardMetrics.lead_unit(1_000, priced: 1_000) == :spend
      assert DashboardMetrics.lead_unit(1_000, priced: 501) == :spend
      # The boundary: exactly half priced is still Spend.
      assert DashboardMetrics.lead_unit(1_000, priced: 500) == :spend
      assert DashboardMetrics.lead_unit(3, priced: 2) == :spend
    end

    test "Tokens lead when fewer than half are priced" do
      assert DashboardMetrics.lead_unit(1_000, priced: 499) == :tokens
      assert DashboardMetrics.lead_unit(3, priced: 1) == :tokens
      assert DashboardMetrics.lead_unit(10, priced: 0) == :tokens
    end

    test "the unpriced count says the same" do
      assert DashboardMetrics.lead_unit(1_000, unpriced: 500) == :spend
      assert DashboardMetrics.lead_unit(1_000, unpriced: 501) == :tokens
      assert DashboardMetrics.lead_unit(10, unpriced: 10) == :tokens
      # More unpriced than requests (counted at different moments) is none priced.
      assert DashboardMetrics.lead_unit(10, unpriced: 12) == :tokens
    end

    test "unknown or zero counts keep Spend in the lead" do
      assert DashboardMetrics.lead_unit(nil, priced: 3) == :spend
      assert DashboardMetrics.lead_unit(nil, unpriced: 3) == :spend
      assert DashboardMetrics.lead_unit(0, priced: 0) == :spend
      assert DashboardMetrics.lead_unit(0, unpriced: 0) == :spend
      assert DashboardMetrics.lead_unit(100, priced: nil) == :spend
      assert DashboardMetrics.lead_unit(100, unpriced: nil) == :spend
    end
  end
end
