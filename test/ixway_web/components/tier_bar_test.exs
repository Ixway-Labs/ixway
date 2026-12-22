defmodule IxwayWeb.TierBarTest do
  @moduledoc """
  The token tier bar: fixed order and hue, unknown kept apart from zero, and
  an accessible name that states every tier.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias IxwayWeb.DashboardMetrics

  defp doc(assigns),
    do:
      (&DashboardMetrics.tier_bar/1)
      |> render_component(Keyword.put_new(assigns, :id, "t"))
      |> LazyHTML.from_fragment()

  defp attrs(doc, selector, name),
    do:
      doc
      |> LazyHTML.query(selector)
      |> Enum.map(&(&1 |> LazyHTML.attribute(name) |> List.first()))

  defp count(doc, selector), do: doc |> LazyHTML.query(selector) |> Enum.count()

  @full [uncached_input: 1_200, cache_read: 8_000, cache_write: 300, output: 500]

  test "segments keep the fixed order and the fixed hues" do
    doc = doc(@full)

    assert attrs(doc, "#t .ix-tier-seg", "data-tier") ==
             ~w(uncached_input cache_read cache_write output)

    styles = attrs(doc, "#t .ix-tier-seg", "style")

    for {style, hue, tokens} <-
          Enum.zip([styles, ~w(message block agent turn), [1_200, 8_000, 300, 500]]) do
      assert style =~ "var(--flame-#{hue}-line)"
      assert style =~ "flex-grow: #{tokens}"
    end
  end

  test "the accessible name and each segment's title state the count and share" do
    doc = doc(@full)

    assert attrs(doc, "#t [role=img]", "aria-label") == [
             "Token tiers: Uncached input 1,200 (12.0%), Cache read 8,000 (80.0%), " <>
               "Cache write 300 (3.0%), Output 500 (5.0%)"
           ]

    assert attrs(doc, "#t .ix-tier-seg", "title") == [
             "Uncached input · 1,200 · 12.0%",
             "Cache read · 8,000 · 80.0%",
             "Cache write · 300 · 3.0%",
             "Output · 500 · 5.0%"
           ]
  end

  test "the regular size carries a legend with exactly the four tier names" do
    doc = doc(@full)

    labels =
      doc
      |> LazyHTML.query("#t .ix-tier-key > span")
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.split() |> Enum.join(" ")))

    assert labels == [
             "Uncached input 1.2k",
             "Cache read 8k",
             "Cache write 300",
             "Output 500"
           ]

    assert attrs(doc, "#t .ix-tier-key [aria-label]", "aria-label") ==
             ["1,200", "8,000", "300", "500"]
  end

  test "the compact size is the bar alone" do
    doc = doc(Keyword.put(@full, :size, :compact))

    assert count(doc, "#t.ix-tier.is-compact .ix-tier-seg") == 4
    assert count(doc, "#t .ix-tier-key") == 0
  end

  test "an unreported tier draws no segment and is named as not reported" do
    doc = doc(uncached_input: 4_000, cache_read: 1_500, output: 500)

    assert attrs(doc, "#t .ix-tier-seg", "data-tier") == ~w(uncached_input cache_read output)

    assert attrs(doc, "#t [role=img]", "aria-label") == [
             "Token tiers: Uncached input 4,000 (66.7%), Cache read 1,500 (25.0%), " <>
               "Cache write not reported, Output 500 (8.3%)"
           ]

    assert LazyHTML.text(LazyHTML.query(doc, "#t [data-tier-key=cache_write]")) =~ "—"
    refute LazyHTML.text(LazyHTML.query(doc, "#t [data-tier-key=cache_write]")) =~ "0"
  end

  test "a measured zero draws no segment and stays a zero" do
    doc = doc(uncached_input: 900, cache_read: 0, cache_write: 0, output: 100)

    assert attrs(doc, "#t .ix-tier-seg", "data-tier") == ~w(uncached_input output)
    assert hd(attrs(doc, "#t [role=img]", "aria-label")) =~ "Cache read 0 (0.0%)"
    assert LazyHTML.text(LazyHTML.query(doc, "#t [data-tier-key=cache_read]")) =~ "0"
  end

  test "nothing reported is an em dash, not an empty bar" do
    doc = doc([])

    assert count(doc, ".ix-tier") == 0
    assert count(doc, "[role=img]") == 0
    assert String.trim(LazyHTML.text(LazyHTML.query(doc, "#t"))) == "—"
    assert attrs(doc, "#t", "title") == ["Not reported"]
  end

  test "every reported tier at zero draws an empty track, not an em dash" do
    doc = doc(uncached_input: 0, cache_read: 0, cache_write: 0, output: 0)

    assert count(doc, "#t.ix-tier.is-empty [role=img]") == 1
    assert count(doc, "#t .ix-tier-seg") == 0
    assert hd(attrs(doc, "#t [role=img]", "aria-label")) =~ "Output 0 (—)"
  end

  test "the label names what the bar measures" do
    doc = doc(Keyword.put(@full, :label, "Request tokens"))
    assert hd(attrs(doc, "#t [role=img]", "aria-label")) =~ ~r/^Request tokens: Uncached input/
  end

  test "Decimal and float counts are rounded to whole tokens" do
    doc =
      doc(
        uncached_input: Decimal.new("1200"),
        cache_read: Decimal.new("7999.6"),
        cache_write: 300.4,
        output: 500
      )

    assert attrs(doc, "#t [role=img]", "aria-label") == [
             "Token tiers: Uncached input 1,200 (12.0%), Cache read 8,000 (80.0%), " <>
               "Cache write 300 (3.0%), Output 500 (5.0%)"
           ]

    assert hd(attrs(doc, "#t .ix-tier-seg", "style")) =~ "flex-grow: 1200"
  end

  test "a heading names the bar and states the reported tiers' sum" do
    doc = doc(Keyword.merge(@full, heading: "gpu-box-1", size: :compact))

    assert LazyHTML.text(LazyHTML.query(doc, "#t .ix-tier-head > span:first-child")) ==
             "gpu-box-1"

    assert attrs(doc, "#t .ix-tier-total [aria-label]", "aria-label") == ["10,000"]
    assert attrs(doc, "#t .ix-tier-total", "title") == ["Sum of the four tiers"]
    assert count(doc, "#t.is-compact .ix-tier-seg") == 4
  end

  test "a heading's sum says when a tier was not reported" do
    doc = doc(uncached_input: 4_000, cache_read: 1_500, output: 500, heading: "anthropic")

    assert attrs(doc, "#t .ix-tier-total [aria-label]", "aria-label") == ["6,000"]
    assert attrs(doc, "#t .ix-tier-total", "title") == ["Sum of the reported tiers only"]
  end

  test "a heading with nothing reported keeps its name and reads an em dash" do
    doc = doc(heading: "anthropic")

    assert count(doc, "#t [role=img]") == 0
    assert LazyHTML.text(LazyHTML.query(doc, "#t .ix-tier-head")) =~ "anthropic"
    assert LazyHTML.text(LazyHTML.query(doc, "#t .ix-tier-head")) =~ "—"
  end

  test "without a heading there is no heading line" do
    assert count(doc(@full), "#t .ix-tier-head") == 0
  end
end
