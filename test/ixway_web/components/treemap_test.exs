defmodule IxwayWeb.TreemapTest do
  @moduledoc """
  The treemap's layout is pure: every item gets an area proportional to its
  value, inside the box, overlapping nothing. The component draws one mark per
  rectangle with the readout's lines, a header where a node has children, and
  a zoom button or a link where the node asks for one.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias IxwayWeb.Treemap

  @box {0.0, 0.0, 1000.0, 520.0}

  defp area(%{w: w, h: h}), do: w * h
  defp count(doc, selector), do: doc |> LazyHTML.query(selector) |> Enum.count()

  describe "squarify/2" do
    test "areas are proportional to values and fill the box" do
      items = Enum.map([60, 25, 10, 4, 1], &%{value: &1})
      placed = Treemap.squarify(items, @box)

      assert length(placed) == 5
      total = 1000.0 * 520.0

      for item <- placed do
        assert_in_delta area(item) / total, item.value / 100, 1.0e-9
      end

      assert_in_delta placed |> Enum.map(&area/1) |> Enum.sum(), total, 1.0e-6
    end

    test "every rectangle sits inside the box and none overlap" do
      placed = Treemap.squarify(Enum.map(1..30, &%{value: &1 * 1.0}), @box)

      for %{x: x, y: y, w: w, h: h} <- placed do
        assert x >= -1.0e-9 and y >= -1.0e-9
        assert x + w <= 1000.0 + 1.0e-6 and y + h <= 520.0 + 1.0e-6
      end

      for {a, i} <- Enum.with_index(placed), {b, j} <- Enum.with_index(placed), i < j do
        overlap_w = min(a.x + a.w, b.x + b.w) - max(a.x, b.x)
        overlap_h = min(a.y + a.h, b.y + b.h) - max(a.y, b.y)
        refute overlap_w > 1.0e-6 and overlap_h > 1.0e-6
      end
    end

    test "rectangles stay near square where the values allow it" do
      placed = Treemap.squarify(Enum.map(1..12, fn _ -> %{value: 1} end), @box)
      worst = placed |> Enum.map(&max(&1.w / &1.h, &1.h / &1.w)) |> Enum.max()
      assert worst < 3.0
    end

    test "nothing of zero is drawn, and an empty or zero box draws nothing" do
      assert [%{value: 2}] = Treemap.squarify([%{value: 0}, %{value: 2}], @box)
      assert Treemap.squarify([], @box) == []
      assert Treemap.squarify([%{value: 1}], {0.0, 0.0, 0.0, 10.0}) == []
    end
  end

  describe "treemap/1" do
    defp nodes do
      [
        %{
          id: "t-a",
          value: 70,
          label: "Alpha",
          sub: "$7.00",
          href: "/workforce?org_unit=a",
          link: :patch,
          tip: %{headline: "Alpha", sub: "$7.00 · 70.0%"},
          children: [
            %{
              id: "t-a-g0",
              value: 50,
              label: "implement",
              tone: 0,
              zoom: %{block: "unit:a", group: "implement"},
              children: [
                %{id: "t-a-g0-s0", value: 30, label: "#12 Fix it", href: "/sessions/s1"},
                %{id: "t-a-g0-s1", value: 20, label: "Session s2", hatched: true}
              ]
            },
            %{id: "t-a-g1", value: 20, label: "explore", tone: :other, children: []}
          ]
        },
        %{id: "t-b", value: 30, label: "Beta", tip: %{headline: "Beta"}},
        %{id: "t-z", value: 0, label: "Nothing"}
      ]
    end

    test "draws a mark per rectangle, with headers, links, zoom and the readout" do
      html = render_component(&Treemap.treemap/1, id: "t", nodes: nodes(), label: "A test map")
      doc = LazyHTML.from_fragment(html)
      ids = doc |> LazyHTML.query("[id]") |> LazyHTML.attribute("id")

      assert "t-a" in ids
      assert "t-b" in ids
      refute "t-z" in ids

      # The block's header opens its level; the group's opens its zoom.
      assert count(doc, ~s(a#t-a-head[href="/workforce?org_unit=a"])) == 1

      assert count(doc, ~s(button#t-a-g0-head[phx-click="zoom"][phx-value-group="implement"])) ==
               1

      # A session with a page is a link; one that shipped nothing is hatched.
      assert count(doc, ~s(a#t-a-g0-s0[href="/sessions/s1"])) == 1
      assert count(doc, "#t-a-g0-s1.is-hatched") == 1
      assert count(doc, "#t-a-g0.is-tone-session") == 1
      assert count(doc, "#t-a-g1.is-tone-other") == 1

      # The readout's lines ride on the mark for flame_tip.js.
      assert count(doc, ~s(#t-a-head[data-tip-sub="$7.00 · 70.0%"])) == 1
      # The readout is keyed, so a patch that re-cuts the map keeps its node.
      assert count(doc, ~s(#t[phx-hook=FlameTip] #t-tip[data-flame-tip][popover="manual"])) == 1
    end

    test "positions are percentages of the frame" do
      html = render_component(&Treemap.treemap/1, id: "t", nodes: nodes(), label: "A test map")

      [style] =
        html |> LazyHTML.from_fragment() |> LazyHTML.query("#t-a") |> LazyHTML.attribute("style")

      assert style =~ ~r/^left:[\d.]+%;top:[\d.]+%;width:[\d.]+%;height:[\d.]+%$/
    end

    test "with nothing to draw it says so" do
      html =
        render_component(&Treemap.treemap/1,
          id: "t",
          nodes: [%{id: "x", value: 0}],
          label: "Empty",
          empty: "No spend"
        )

      assert html =~ "No spend"
    end
  end
end
