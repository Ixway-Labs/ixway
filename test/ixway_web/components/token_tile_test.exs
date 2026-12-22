defmodule IxwayWeb.TokenTileTest do
  @moduledoc """
  The token tile: `in → out` compact with the exact counts on hover, the
  cache-read share of input as its hint, and unknown kept apart from zero.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias IxwayWeb.DashboardMetrics

  defp doc(assigns),
    do:
      (&DashboardMetrics.token_tile/1)
      |> render_component(Keyword.put_new(assigns, :id, "t"))
      |> LazyHTML.from_fragment()

  defp text(doc, selector),
    do: doc |> LazyHTML.query(selector) |> LazyHTML.text() |> String.split() |> Enum.join(" ")

  defp attrs(doc, selector, name),
    do:
      doc
      |> LazyHTML.query(selector)
      |> Enum.map(&(&1 |> LazyHTML.attribute(name) |> List.first()))

  test "reads Tokens, in → out compact, with the exact counts on hover" do
    doc = doc(input: 48_700_000, output: 1_310_000, cache_read: 41_900_000)

    assert text(doc, "#t .ix-label") == "Tokens"
    assert text(doc, "#t .ix-stat-value") == "48.7M → 1.31M"
    assert attrs(doc, "#t .ix-stat-value [data-tip]", "data-tip") == ["48,700,000", "1,310,000"]
  end

  test "the hint is the cache-read share of input" do
    doc = doc(input: 48_700_000, output: 1_310_000, cache_read: 41_900_000)
    assert text(doc, "#t .ix-stat-note") == "86.0% cache read"
  end

  test "a measured zero cache read is 0.0%, not left off" do
    assert text(doc(input: 1_000, output: 10, cache_read: 0), "#t .ix-stat-note") ==
             "0.0% cache read"
  end

  test "no share, no hint: cache read unknown, input unknown or input zero" do
    for assigns <- [
          [input: 1_000, output: 10, cache_read: nil],
          [input: nil, output: 10, cache_read: 5],
          [input: 0, output: 0, cache_read: 0]
        ] do
      assert doc(assigns) |> LazyHTML.query("#t .ix-stat-note") |> Enum.count() == 0,
             inspect(assigns)
    end
  end

  test "an unknown side is an em dash, never a zero" do
    assert text(doc(input: nil, output: 1_310_000), "#t .ix-stat-value") == "— → 1.31M"
    assert text(doc(input: 2_000, output: nil), "#t .ix-stat-value") == "2k → —"
    assert text(doc(input: 0, output: 0), "#t .ix-stat-value") == "0 → 0"
  end

  test "both sides unknown is a single em dash" do
    assert text(doc(input: nil, output: nil, cache_read: nil), "#t .ix-stat-value") == "—"
  end

  test "Decimal sums are accepted, and the share is of them" do
    doc = doc(input: Decimal.new("2000"), output: Decimal.new("500"), cache_read: 500)

    assert text(doc, "#t .ix-stat-value") == "2k → 500"
    assert text(doc, "#t .ix-stat-note") == "25.0% cache read"
  end

  test "a drilling tile is a link, and the label can carry a qualifier" do
    doc = doc(input: 10, output: 5, href: "/requests", label: "Billed tokens")

    assert attrs(doc, "a#t", "href") == ["/requests"]
    assert text(doc, ".ix-label") == "Billed tokens"
  end

  test "the info slot draws an (i) in the corner" do
    html =
      render_component(&DashboardMetrics.token_tile/1,
        id: "t",
        input: 10,
        output: 5,
        info: [%{__slot__: :info, label: "About tokens", inner_block: fn _, _ -> "Defined." end}]
      )

    doc = LazyHTML.from_fragment(html)

    assert doc |> LazyHTML.query(".ix-stat-info") |> Enum.count() == 1
    assert html =~ "About tokens"
    assert html =~ "Defined."
  end
end
