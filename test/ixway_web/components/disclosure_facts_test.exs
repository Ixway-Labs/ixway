defmodule IxwayWeb.DisclosureFactsTest do
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest

  alias IxwayWeb.DashboardComponents

  defp disclosure(assigns) do
    ~H"""
    <DashboardComponents.disclosure
      summary="How it works"
      id="d1"
      count={@count}
      open={@open}
      data-x="1"
    >
      Body text
    </DashboardComponents.disclosure>
    """
  end

  defp fact_list(assigns) do
    ~H"""
    <DashboardComponents.fact_list id="f1">
      <:item label="Tier">premium</:item>
      <:item label="Floor" hint="requested">large</:item>
      <:item label="Fallback">—</:item>
    </DashboardComponents.fact_list>
    """
  end

  defp q(html, sel), do: html |> LazyHTML.from_fragment() |> LazyHTML.query(sel)

  test "disclosure is a closed native details with summary, body and rest attrs" do
    html = render_component(&disclosure/1, count: nil, open: false)
    assert [_] = Enum.to_list(q(html, "details.ix-disclosure#d1[data-x]"))
    refute html =~ ~s(open)
    assert LazyHTML.text(q(html, "details > summary")) =~ "How it works"
    assert LazyHTML.text(q(html, ".ix-disclosure-body")) =~ "Body text"
    assert Enum.empty?(q(html, ".ix-disclosure-count"))
  end

  test "disclosure honours open and draws a count badge" do
    html = render_component(&disclosure/1, count: 4, open: true)
    assert [_] = Enum.to_list(q(html, "details[open]"))
    assert LazyHTML.text(q(html, "summary .ix-disclosure-count")) == "4"
  end

  test "facts renders a dl of label/value pairs with optional hints" do
    html = render_component(&fact_list/1, [])
    assert [_] = Enum.to_list(q(html, "dl.ix-facts#f1"))
    assert [_, _, _] = Enum.to_list(q(html, "dl > .ix-facts-item > dt"))
    assert LazyHTML.text(q(html, ".ix-facts-item:first-child dd")) =~ "premium"
    assert [_] = Enum.to_list(q(html, ".ix-facts-hint"))
    assert LazyHTML.text(q(html, ".ix-facts-hint")) == "requested"
    assert html =~ "—"
  end
end
