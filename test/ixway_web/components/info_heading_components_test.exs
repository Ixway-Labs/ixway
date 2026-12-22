defmodule IxwayWeb.InfoHeadingComponentsTest do
  @moduledoc """
  The shared chrome the display rules lean on (R3-R6, R12): the `<.info>`
  popover, and the scope line, Ask button, `:info` slots, subtitle title and
  stat delta that `page_heading`, `panel` and `stat` gained. The old call
  shapes are held in `dashboard_components_test.exs`.
  """

  use IxwayWeb.ConnCase, async: false

  import Phoenix.Component
  import Phoenix.LiveViewTest

  alias IxwayWeb.{DashboardComponents, DashboardMetrics}

  defp info(assigns) do
    ~H"""
    <DashboardComponents.info label="About unpriced" align={@align}>
      No price on file.
    </DashboardComponents.info>
    """
  end

  describe "info" do
    test "is a button named by its label, with the popover text beside it" do
      html = render_component(&info/1, align: :start)
      doc = LazyHTML.from_fragment(html)

      assert [_] =
               Enum.to_list(
                 LazyHTML.query(doc, ~s(button[type=button][aria-label="About unpriced"]))
               )

      assert LazyHTML.text(LazyHTML.query(doc, ".ix-info-pop[role=note]")) =~ "No price on file."
      refute html =~ "ix-info-end"
    end

    test "the definition is a manual popover, so no clipping ancestor can cut it off" do
      doc = LazyHTML.from_fragment(render_component(&info/1, align: :start))
      pop = LazyHTML.query(doc, ".ix-info > .ix-info-pop")

      assert LazyHTML.attribute(pop, "popover") == ["manual"]
      assert LazyHTML.attribute(pop, "data-align") == ["start"]
    end

    test "a right-hand placement hangs from the end" do
      html = render_component(&info/1, align: :end)
      assert html =~ "ix-info-end"
      assert html =~ ~s(data-align="end")
    end
  end

  defp heading(assigns) do
    ~H"""
    <DashboardComponents.page_heading
      title="Spend"
      scope={@scope}
      ask={@ask}
      current_scope={@current_scope}
    >
      <:info label="About spend">Priced requests only.</:info>
    </DashboardComponents.page_heading>
    """
  end

  describe "page_heading" do
    setup :register_and_log_in_user

    test "carries the scope line and an (i) named for the title", %{user: user} do
      html =
        render_component(&heading/1,
          scope: "7d · 3,030 requests · updated 14:02",
          ask: nil,
          current_scope: Ixway.Access.scope(user)
        )

      assert html =~ "7d · 3,030 requests · updated 14:02"
      assert html =~ ~s(aria-label="About spend")
      assert html =~ "Priced requests only."
    end

    test "the heading exposes bounded context to the palette only when supplied",
         %{user: user} do
      scope = Ixway.Access.scope(user)

      without = render_component(&heading/1, scope: nil, ask: nil, current_scope: scope)
      refute without =~ "data-page-ask-context"

      with_ask =
        render_component(&heading/1,
          scope: nil,
          ask: %{label: "Spend · 7d", nested: %{drop: "me"}},
          current_scope: scope
        )

      assert with_ask =~ "data-page-ask-context"
      refute with_ask =~ "ixway:ask-open"
      assert with_ask =~ "Spend · 7d"
      refute with_ask =~ "nested"
    end

    test "a viewer without a drawer receives no context" do
      html = render_component(&heading/1, scope: nil, ask: %{label: "x"}, current_scope: nil)
      refute html =~ "data-page-ask-context"
    end

    test "the deprecated description still renders" do
      html =
        render_component(
          &DashboardComponents.page_heading/1,
          %{
            title: "Sessions",
            inner_block: [%{__slot__: :inner_block, inner_block: fn _, _ -> "A sentence." end}]
          }
        )

      assert html =~ "A sentence."
    end
  end

  defp panel(assigns) do
    ~H"""
    <DashboardComponents.panel title="By model" subtitle={@subtitle}>
      <:info label="About by model">Spend per model.</:info>
      body
    </DashboardComponents.panel>
    """
  end

  describe "panel" do
    test "has an (i) and a title attribute carrying the full subtitle" do
      html = render_component(&panel/1, subtitle: "Ordered by spend, unpriced excluded")

      assert html =~ ~s(aria-label="About by model")
      assert html =~ ~s(title="Ordered by spend, unpriced excluded")
    end

    test "a markup subtitle gets no title attribute" do
      html = render_component(&panel/1, subtitle: Phoenix.HTML.raw("<b>x</b>"))
      refute html =~ ~s(title=")
    end
  end

  defp stat(assigns) do
    ~H"""
    <DashboardMetrics.stat id="tile" label="Spend" href={@href} delta={@delta}>
      $10
      <:info label="About spend">Priced only.</:info>
    </DashboardMetrics.stat>
    """
  end

  describe "stat" do
    test "a good delta is signed, worded and green" do
      html =
        render_component(&stat/1,
          href: nil,
          delta: %{value: "-12%", direction: :down, good: :down}
        )

      assert html =~ "-12%"
      assert html =~ "is-good"
      assert html =~ "down"
      assert html =~ ~s(aria-label="About spend")
    end

    test "a delta against the good direction is bad, a flat one neither" do
      bad =
        render_component(&stat/1, href: nil, delta: %{value: "+5%", direction: :up, good: :down})

      flat =
        render_component(&stat/1, href: nil, delta: %{value: "0%", direction: :flat, good: :up})

      assert bad =~ "is-bad"
      refute flat =~ "is-good"
      refute flat =~ "is-bad"
      assert flat =~ "0%"
    end

    test "a drilling tile keeps its link and its (i) outside it" do
      html =
        render_component(&stat/1,
          href: "/spend",
          delta: %{value: "+1%", direction: :up, good: :up}
        )

      doc = LazyHTML.from_fragment(html)
      assert [_] = Enum.to_list(LazyHTML.query(doc, ~s(a[href="/spend"])))
      assert [] = Enum.to_list(LazyHTML.query(doc, "a button"))
    end
  end

  describe "the Ask drawer" do
    setup :register_and_log_in_user

    test "shows what the page attached as a chip, and drops it on a plain open", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spend")
      drawer = find_live_child(view, "ask-drawer-live")

      render_hook(drawer, "open", %{
        "location" => "/spend",
        "context" => %{"label" => "Spend · 7d", "deep" => %{"x" => 1}}
      })

      assert has_element?(drawer, "#ask-drawer-attached", "Spend · 7d")

      render_hook(drawer, "open", %{"location" => "/spend", "context" => nil})
      refute has_element?(drawer, "#ask-drawer-attached")
    end
  end
end
