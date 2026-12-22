defmodule IxwayWeb.FlameGraphTest do
  @moduledoc """
  The flame graph's geometry, which is a set of claims about tokens.

  A frame's width says "this many of the session's tokens are under here", and
  the two rules that are easy to get silently wrong are the ones asserted here:
  children have to divide their parent exactly, and a frame that measured
  nothing must not *look* measured — in either direction. It used to fail both.
  A block no request attributed collapsed to zero width and vanished, and every
  structural node was drawn as an estimate because containment has no
  `method`, which faded the entire graph and left the measured/estimated
  distinction carrying no information at all.
  """

  use ExUnit.Case, async: true

  alias Ixway.Observe.FlameNode
  alias IxwayWeb.FlameGraph

  defp flame_node(attrs) do
    struct!(
      FlameNode,
      Keyword.merge(
        [
          id: Ecto.UUID.generate(),
          parent_id: nil,
          self_tokens: 0,
          total_tokens: 0,
          method: nil,
          kind: "block",
          name: "block"
        ],
        attrs
      )
    )
  end

  # session > agent > two blocks, one exact and one estimated.
  defp tree(block_attrs) do
    root = flame_node(id: "root", sort_key: "0000", depth: 0, kind: "session", name: "session")

    agent =
      flame_node(
        id: "agent",
        parent_id: "root",
        sort_key: "0000.0001",
        depth: 1,
        kind: "agent",
        name: "claude-code"
      )

    blocks =
      block_attrs
      |> Enum.with_index(1)
      |> Enum.map(fn {attrs, index} ->
        flame_node(
          Keyword.merge(
            [
              id: "block-#{index}",
              parent_id: "agent",
              sort_key: "0000.0001.#{String.pad_leading("#{index}", 4, "0")}",
              depth: 2,
              kind: "block"
            ],
            attrs
          )
        )
      end)

    totals = blocks |> Enum.map(& &1.total_tokens) |> Enum.sum()

    [
      %{root | total_tokens: totals},
      %{agent | total_tokens: totals} | blocks
    ]
  end

  defp by_id(frames), do: Map.new(frames, &{&1.id, &1})

  describe "layout/1" do
    test "children divide their parent's width exactly" do
      frames =
        tree([
          [name: "system", self_tokens: 75, total_tokens: 75, method: "usage_exact"],
          [name: "text", self_tokens: 25, total_tokens: 25, method: "usage_exact"]
        ])
        |> FlameGraph.layout()

      found = by_id(frames)

      assert_in_delta found["block-1"].left, 0.0, 0.001
      assert_in_delta found["block-1"].width, 75.0, 0.001
      assert_in_delta found["block-2"].left, 75.0, 0.001
      assert_in_delta found["block-2"].width, 25.0, 0.001

      # And they land inside the parent rather than beside it.
      assert_in_delta found["block-2"].left + found["block-2"].width,
                      found["agent"].left + found["agent"].width,
                      0.001
    end

    test "a block nothing was attributed to keeps a visible sliver" do
      # Normal, not exotic: a chained request attributes only its suffix, so a
      # block already paid for earlier in the session claims no tokens here.
      # Proportional width makes it zero pixels wide, and the reader sees a
      # message with three blocks that draws two.
      frames =
        tree([
          [name: "system", self_tokens: 90, total_tokens: 90, method: "usage_exact"],
          [name: "cached", self_tokens: 0, total_tokens: 0],
          [name: "text", self_tokens: 10, total_tokens: 10, method: "usage_exact"]
        ])
        |> FlameGraph.layout()

      found = by_id(frames)

      assert found["block-2"].width > 0,
             "an unattributed block was laid out at zero width and cannot be seen"

      refute found["block-2"].measured?

      # The sliver comes out of its measured siblings, not out of thin air:
      # the three still tile the parent.
      total = Enum.sum(Enum.map(~w(block-1 block-2 block-3), &found[&1].width))
      assert_in_delta total, found["agent"].width, 0.001

      # And it stays a sliver — it must not read as a real share.
      assert found["block-2"].width < 1.0
    end

    test "children with nothing attributed anywhere still share the parent evenly" do
      frames =
        tree([
          [name: "a", self_tokens: 0, total_tokens: 0],
          [name: "b", self_tokens: 0, total_tokens: 0]
        ])
        |> FlameGraph.layout()

      found = by_id(frames)

      assert_in_delta found["block-1"].width, 50.0, 0.001
      assert_in_delta found["block-2"].width, 50.0, 0.001
    end

    test "a structural node over exact attributions is not drawn as an estimate" do
      frames =
        tree([
          [name: "system", self_tokens: 75, total_tokens: 75, method: "usage_exact"],
          [name: "text", self_tokens: 25, total_tokens: 25, method: "usage_exact"]
        ])
        |> FlameGraph.layout()

      found = by_id(frames)

      refute found["agent"].estimated?,
             "a structural node was faded for having no method of its own"

      refute found["root"].estimated?
      refute found["block-1"].estimated?
    end

    test "a structural node over mostly-estimated attributions is drawn as an estimate" do
      frames =
        tree([
          [name: "system", self_tokens: 75, total_tokens: 75, method: "estimate"],
          [name: "text", self_tokens: 25, total_tokens: 25, method: "usage_exact"]
        ])
        |> FlameGraph.layout()

      found = by_id(frames)

      assert found["agent"].estimated?
      assert found["block-1"].estimated?
      refute found["block-2"].estimated?
    end

    test "a residual is an estimate even though its arithmetic is exact" do
      frames =
        tree([[name: "not in thread", self_tokens: 100, total_tokens: 100, method: "unplaced"]])
        |> FlameGraph.layout()

      assert by_id(frames)["block-1"].estimated?
    end

    test "rows are relative to the visible root, so a zoom starts at the top" do
      [_root, agent | blocks] =
        tree([[name: "system", self_tokens: 10, total_tokens: 10, method: "usage_exact"]])

      frames = FlameGraph.layout([agent | blocks])
      found = by_id(frames)

      assert found["agent"].row == 0
      assert found["block-1"].row == 1
      assert_in_delta found["agent"].width, 100.0, 0.001
    end

    test "an empty subtree lays out to nothing rather than crashing" do
      assert FlameGraph.layout([]) == []
    end
  end

  describe "focus/2" do
    # Four equal blocks, so every window lands on a boundary I can state.
    defp quarters do
      tree([
        [name: "a", self_tokens: 25, total_tokens: 25, method: "usage_exact"],
        [name: "b", self_tokens: 25, total_tokens: 25, method: "usage_exact"],
        [name: "c", self_tokens: 25, total_tokens: 25, method: "usage_exact"],
        [name: "d", self_tokens: 25, total_tokens: 25, method: "usage_exact"]
      ])
      |> FlameGraph.layout()
    end

    test "the full window changes nothing" do
      frames = quarters()
      {focused, dropped} = FlameGraph.focus(frames, FlameGraph.full_window())

      assert dropped == 0
      assert Enum.map(focused, & &1.id) == Enum.map(frames, & &1.id)
      assert_in_delta by_id(focused)["block-3"].left, 50.0, 0.001
    end

    test "a half window doubles what is inside it and drops what is not" do
      {focused, _dropped} = FlameGraph.focus(quarters(), {50.0, 100.0})
      found = by_id(focused)

      refute Map.has_key?(found, "block-1"), "a frame left of the window was drawn"
      refute Map.has_key?(found, "block-2")

      assert_in_delta found["block-3"].left, 0.0, 0.001
      assert_in_delta found["block-3"].width, 50.0, 0.001
      assert_in_delta found["block-4"].left, 50.0, 0.001
    end

    test "a frame straddling an edge is clipped, and says so" do
      # Clipping rather than scaling is what keeps its label on screen. The
      # cost is that its drawn width is no longer its share, so it has to be
      # marked — the tooltip still quotes the true token count.
      {focused, _dropped} = FlameGraph.focus(quarters(), {40.0, 90.0})
      found = by_id(focused)

      assert found["block-2"].clipped?, "a half-visible frame was not marked clipped"
      assert_in_delta found["block-2"].left, 0.0, 0.001
      assert_in_delta found["block-2"].width, 20.0, 0.001

      refute found["block-3"].clipped?, "a fully visible frame was marked clipped"
    end

    test "the root is clipped rather than vanishing, so the row stays" do
      {focused, _dropped} = FlameGraph.focus(quarters(), {30.0, 60.0})
      found = by_id(focused)

      assert found["root"].clipped?
      assert_in_delta found["root"].width, 100.0, 0.001
    end

    test "narrowing the window reveals frames that were too thin to draw" do
      # The whole reason the drop is honest: it is a property of the zoom, not
      # of the tree. A frame under a thousandth of the extent has nowhere to be
      # drawn at 1x and plenty of room at 100x.
      frames =
        tree([
          [name: "huge", self_tokens: 1_000_000, total_tokens: 1_000_000, method: "usage_exact"],
          [name: "speck", self_tokens: 200, total_tokens: 200, method: "usage_exact"]
        ])
        |> FlameGraph.layout()

      {wide, dropped} = FlameGraph.focus(frames, FlameGraph.full_window())

      assert dropped > 0, "a frame far too thin to draw was drawn anyway"
      refute Map.has_key?(by_id(wide), "block-2")

      {near, _dropped} = FlameGraph.focus(frames, {99.9, 100.0})
      assert Map.has_key?(by_id(near), "block-2"), "zooming did not bring the frame back"
    end

    test "an inverted or out-of-range window is clamped rather than trusted" do
      # The client sends these, and a drag that ends off the end of the track
      # must land where the server would put it.
      assert FlameGraph.normalize_window({-40, 180}) == {0.0, 100.0}

      {from, to} = FlameGraph.normalize_window({80, 20})
      assert from == 80.0
      assert to > from, "an inverted window produced a non-positive span"

      # And it still lays out rather than dividing by zero.
      {focused, _dropped} = FlameGraph.focus(quarters(), {80, 20})
      assert focused != []
    end

    test "zoomed?/1 and magnification/1 describe the window a reader sees" do
      refute FlameGraph.zoomed?(FlameGraph.full_window())
      assert FlameGraph.zoomed?({10.0, 90.0})

      assert FlameGraph.magnification(FlameGraph.full_window()) == 1.0
      assert FlameGraph.magnification({0.0, 10.0}) == 10.0
    end
  end

  describe "overview/1" do
    test "is the two levels under the root, so the selector has something to aim at" do
      frames =
        FlameGraph.layout(
          tree([[name: "a", self_tokens: 10, total_tokens: 10, method: "usage_exact"]])
        )

      rows = frames |> FlameGraph.overview() |> Enum.map(& &1.row) |> Enum.uniq()

      assert rows != []
      assert Enum.all?(rows, &(&1 in 1..2))
    end

    test "falls back to the root rather than rendering a blank track" do
      root =
        flame_node(id: "only", sort_key: "0000", depth: 0, kind: "session", name: "session")

      frames = FlameGraph.layout([%{root | total_tokens: 5, self_tokens: 5}])

      assert [%{row: 0}] = FlameGraph.overview(frames)
    end
  end

  describe "height/1" do
    test "grows a row at a time" do
      one =
        FlameGraph.layout(
          tree([[name: "a", self_tokens: 1, total_tokens: 1, method: "usage_exact"]])
        )

      assert FlameGraph.height(one) > FlameGraph.height([])
      assert FlameGraph.height([]) == FlameGraph.row_height()
    end
  end
end
