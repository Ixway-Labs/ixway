defmodule IxwayWeb.VizTest do
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest

  defp page(assigns) do
    ~H"""
    <IxwayWeb.Viz.viz id="v" title="Spend">
      <:info>excl. ixway</:info>
      <:chart><svg id="the-chart"></svg></:chart>
      <:table>
        <table id="the-table"></table>
      </:table>
    </IxwayWeb.Viz.viz>
    """
  end

  test "both views render, the chart is the default, and toggling is client-side" do
    html = render_component(&page/1, %{})
    doc = LazyHTML.from_fragment(html)

    assert LazyHTML.query(doc, "#v[data-view=chart] #the-chart") |> Enum.count() == 1
    assert LazyHTML.query(doc, "#v #the-table") |> Enum.count() == 1
    assert LazyHTML.query(doc, "#v-show-chart[aria-pressed=true]") |> Enum.count() == 1
    assert LazyHTML.query(doc, "#v-show-table[aria-pressed=false]") |> Enum.count() == 1
    assert html =~ "excl. ixway"
    # a JS command, not a server event
    assert html =~ "set_attr"
    refute html =~ ~s(phx-click="toggle")
  end

  test "the buttons have accessible names and sit in a named group" do
    doc = LazyHTML.from_fragment(render_component(&page/1, %{}))
    assert LazyHTML.text(LazyHTML.query(doc, "#v-show-chart")) =~ "Chart"
    assert LazyHTML.text(LazyHTML.query(doc, "#v-show-table")) =~ "Table"

    assert LazyHTML.query(doc, ~s(div[role=group][aria-label="Spend display"])) |> Enum.count() ==
             1
  end

  defp measured(assigns) do
    ~H"""
    <IxwayWeb.Viz.viz id="v" title="Spend">
      <:chart><svg id="cost-chart"></svg></:chart>
      <:tokens><svg id="tokens-chart"></svg></:tokens>
      <:table>
        <table id="the-table"></table>
      </:table>
    </IxwayWeb.Viz.viz>
    """
  end

  test "without a tokens slot there is no measure switch" do
    doc = LazyHTML.from_fragment(render_component(&page/1, %{}))
    assert LazyHTML.query(doc, "[data-measure-set]") |> Enum.count() == 0
    assert LazyHTML.query(doc, "#v[data-measure]") |> Enum.count() == 0
    assert LazyHTML.query(doc, ".ix-viz-cost, .ix-viz-tokens") |> Enum.count() == 0
  end

  test "a tokens slot adds a Cost | Tokens switch with both renderings in the DOM" do
    html = render_component(&measured/1, %{})
    doc = LazyHTML.from_fragment(html)

    assert LazyHTML.query(doc, "#v[data-measure=cost]") |> Enum.count() == 1
    assert LazyHTML.query(doc, "#v-as-cost #cost-chart") |> Enum.count() == 1
    assert LazyHTML.query(doc, "#v-as-tokens #tokens-chart") |> Enum.count() == 1
    assert LazyHTML.query(doc, "#v-measure-cost[aria-pressed=true]") |> Enum.count() == 1
    assert LazyHTML.query(doc, "#v-measure-tokens[aria-pressed=false]") |> Enum.count() == 1

    assert LazyHTML.query(doc, ~s(div[role=group][aria-label="Spend measure"])) |> Enum.count() ==
             1

    # Chart | Table is still there, and the switch is a JS command
    assert LazyHTML.query(doc, "#v-show-chart[aria-pressed=true]") |> Enum.count() == 1
    refute html =~ ~s(phx-click="measure")
  end
end
