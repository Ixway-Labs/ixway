defmodule IxwayWeb.Treemap do
  @moduledoc """
  A squarified treemap (Bruls, Huizing and van Wijk): nested rectangles whose
  areas are their values, up to three levels deep.

  Laid out in Elixir like `IxwayWeb.Charts` and drawn as HTML rather than
  SVG. Every rectangle is an absolutely positioned element whose position is a
  percentage of the frame, so text renders at its CSS size at any width
  instead of scaling with a viewBox, and the 12px floor holds. When the frame's
  shape departs from the nominal `1000 × 520` the rectangles stretch with it.
  Areas stay proportional; only their squareness suffers.

  A node is a map:

    * `:id` — its DOM id, unique on the page
    * `:value` — its size, a non-negative number. A node of zero is not drawn
    * `:label`, `:sub` — the header (a node with children) or the cell's text
    * `:children` — nodes drawn inside it, below its header
    * `:tone` — `0..4` (the categorical `flame-*` scale), `:other`, or `nil`
      for neutral
    * `:hatched` — draws the cell hatched, which the caller's legend names
    * `:href` and `:link` (`:navigate` or `:patch`) — the header or cell is
      a link
    * `:zoom` — `phx-value-*` attributes for a `zoom` event on the header or overflow cell,
      when the node has no `:href`
    * `:tip` — the hover readout: `headline`, `sub`, `insight`, `detail`,
      `note` and `extra` lines for `assets/js/flame_tip.js`

  A cell carries its text when it has nominal room for any; whether the name
  and the figure show is the cell's own container query (`bundle.css`), so a
  frame drawn narrower than nominal drops text rather than clipping it to
  `$…`.

  Hover and focus show the readout. The frame is an image of the figures, not
  the only way to them: callers put it in an `IxwayWeb.Viz` whose table holds
  the same numbers.
  """

  use Phoenix.Component

  @width 1000.0
  @height 520.0

  # Nominal units, against @width × @height.
  @gap %{1 => 3.0, 2 => 1.0, 3 => 0.5}
  @head %{1 => 30.0, 2 => 34.0}

  @tones %{0 => "session", 1 => "agent", 2 => "turn", 3 => "message", 4 => "block"}

  @tip_attrs [
    headline: "data-tip-headline",
    sub: "data-tip-sub",
    insight: "data-tip-insight",
    detail: "data-tip-detail",
    note: "data-tip-note",
    extra: "data-tip-extra"
  ]

  @typedoc "A rectangle: x, y, width, height."
  @type box :: {float(), float(), float(), float()}

  @doc """
  Lays `items` (maps with a `:value`) out in `box`, largest first. Each item
  comes back with `:x`, `:y`, `:w` and `:h`. Items of zero or less are
  dropped: they have no area to draw.
  """
  @spec squarify(items :: [map()], box :: box()) :: [map()]
  def squarify(items, {x, y, w, h}) do
    items =
      items
      |> Enum.filter(&(&1.value > 0))
      |> Enum.sort_by(& &1.value, :desc)

    total = items |> Enum.map(& &1.value) |> Enum.sum()

    if total <= 0 or w <= 0 or h <= 0 do
      []
    else
      scale = w * h / total

      items
      |> Enum.map(&{&1, &1.value * scale})
      |> layout({x, y, w, h}, [])
    end
  end

  defp layout([], _box, acc), do: acc |> Enum.reverse() |> List.flatten()

  defp layout(items, {x, y, w, h}, acc) do
    {row, rest} = take_row(items, min(w, h))
    area = row |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    if w >= h do
      # The row runs down the left edge as a column.
      cw = area / h

      {placed, _y} =
        Enum.map_reduce(row, y, fn {item, a}, cy ->
          ch = a / cw
          {Map.merge(item, %{x: x, y: cy, w: cw, h: ch}), cy + ch}
        end)

      layout(rest, {x + cw, y, w - cw, h}, [placed | acc])
    else
      rh = area / w

      {placed, _x} =
        Enum.map_reduce(row, x, fn {item, a}, cx ->
          cw = a / rh
          {Map.merge(item, %{x: cx, y: y, w: cw, h: rh}), cx + cw}
        end)

      layout(rest, {x, y + rh, w, h - rh}, [placed | acc])
    end
  end

  # Grows the row while the worst aspect ratio in it improves.
  defp take_row([first | rest], side), do: take_row(rest, [first], worst([first], side), side)

  defp take_row([next | rest] = items, row, ratio, side) do
    candidate = row ++ [next]
    candidate_ratio = worst(candidate, side)

    if candidate_ratio > ratio,
      do: {row, items},
      else: take_row(rest, candidate, candidate_ratio, side)
  end

  defp take_row([], row, _ratio, _side), do: {row, []}

  defp worst(row, side) do
    areas = Enum.map(row, &elem(&1, 1))
    s = Enum.sum(areas)
    {mn, mx} = Enum.min_max(areas)
    max(side * side * mx / (s * s), s * s / (side * side * mn))
  end

  @doc """
  The frame's elements, flat and in paint order: each node's rectangle, then
  its header, then its children's. Depth 1 is the outermost.
  """
  @spec cells(nodes :: [map()]) :: [map()]
  def cells(nodes), do: place(nodes, {0.0, 0.0, @width, @height}, 1)

  defp place(nodes, box, depth) do
    nodes
    |> squarify(box)
    |> Enum.flat_map(fn node -> place_node(node, depth) end)
  end

  defp place_node(node, depth) do
    gap = Map.get(@gap, depth, 0.5)
    {x, y, w, h} = {node.x + gap, node.y + gap, node.w - 2 * gap, node.h - 2 * gap}
    children = Map.get(node, :children, [])

    # Under a nominal unit a rectangle is a hairline; its parent's ground
    # carries its area instead.
    if w < 1.0 or h < 1.0 do
      []
    else
      head = if children == [], do: 0.0, else: head(depth, w, h)
      kind = if children == [], do: :cell, else: :frame
      rect = %{node: node, depth: depth, kind: kind, box: {x, y, w, h}}

      head_cell =
        if head > 0,
          do: [%{node: node, depth: depth, kind: :head, box: {x, y, w, head}}],
          else: []

      [rect | head_cell] ++ place(children, {x, y + head, w, h - head}, depth + 1)
    end
  end

  # A header only where its text has room.
  defp head(depth, w, h) do
    full = Map.get(@head, depth, 0.0)
    if full > 0 and w > 80 and h > full * 2.2, do: full, else: 0.0
  end

  attr :id, :string, required: true
  attr :nodes, :list, required: true, doc: "the outermost nodes; see the moduledoc"
  attr :label, :string, required: true, doc: "the frame's accessible name: what it shows"
  attr :empty, :string, default: "Nothing to draw", doc: "the text when no node has a value"

  @doc "The treemap frame."
  @spec treemap(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def treemap(assigns) do
    assigns = assign(assigns, :cells, cells(assigns.nodes))

    ~H"""
    <div id={@id} class="ix-treemap" phx-hook="FlameTip" role="group" aria-label={@label}>
      <p :if={@cells == []} id={"#{@id}-empty"} class="ix-treemap-empty">{@empty}</p>
      <%= for cell <- @cells do %>
        <.cell cell={cell} />
      <% end %>
      <div id={"#{@id}-tip"} data-flame-tip role="tooltip" popover="manual" class="ix-tip"></div>
    </div>
    """
  end

  attr :cell, :map, required: true

  defp cell(%{cell: %{kind: :frame}} = assigns) do
    ~H"""
    <div
      id={@cell.node.id}
      class={["ix-treemap-frame", "is-depth-#{@cell.depth}", tone_class(@cell.node)]}
      style={position(@cell.box)}
      data-flame-frame
      aria-hidden="true"
      {tip_data(@cell.node)}
    >
    </div>
    """
  end

  defp cell(%{cell: %{kind: :head}} = assigns) do
    assigns = assign(assigns, :node, assigns.cell.node)

    ~H"""
    <.mark
      node={@node}
      id={"#{@node.id}-head"}
      class={["ix-treemap-head", "is-depth-#{@cell.depth}"]}
      style={position(@cell.box)}
      zoom
    >
      <span class="ix-treemap-name">{@node[:label]}</span>
      <span :if={@node[:sub]} class="ix-treemap-sub">{@node.sub}</span>
    </.mark>
    """
  end

  defp cell(%{cell: %{kind: :cell}} = assigns) do
    {_x, _y, w, h} = assigns.cell.box

    assigns =
      assigns
      |> assign(:node, assigns.cell.node)
      |> assign(:text?, w > 30 and h > 14)

    ~H"""
    <.mark
      node={@node}
      id={@node.id}
      class={[cell_class(@cell), @text? && "has-text"]}
      style={position(@cell.box)}
      tabindex={if(@cell.depth > 1 and is_nil(@node[:zoom]), do: "-1")}
      zoom={is_map(@node[:zoom])}
    >
      <%= if @text? do %>
        <span :if={@node[:label]} class="ix-treemap-name">{@node.label}</span>
        <span :if={@node[:sub]} class="ix-treemap-sub">{@node.sub}</span>
      <% end %>
    </.mark>
    """
  end

  attr :node, :map, required: true
  attr :id, :string, required: true
  attr :class, :any, required: true
  attr :style, :string, required: true
  attr :tabindex, :string, default: nil
  attr :zoom, :boolean, default: false, doc: "a node with `:zoom` and no `:href` is a zoom button"
  slot :inner_block, required: true

  # One mark: a link, a zoom button, or a plain element. Each carries the
  # readout's lines for `FlameTip`.
  defp mark(%{node: %{href: href}} = assigns) when is_binary(href) do
    ~H"""
    <.link
      :if={@node[:link] == :patch}
      id={@id}
      class={[@class, "ix-mark-link"]}
      style={@style}
      patch={@node.href}
      tabindex={@tabindex}
      data-flame-frame
      {tip(@node)}
    >
      {render_slot(@inner_block)}
    </.link>
    <.link
      :if={@node[:link] != :patch}
      id={@id}
      class={[@class, "ix-mark-link"]}
      style={@style}
      navigate={@node.href}
      tabindex={@tabindex}
      data-flame-frame
      {tip(@node)}
    >
      {render_slot(@inner_block)}
    </.link>
    """
  end

  defp mark(%{zoom: true, node: %{zoom: zoom}} = assigns) when is_map(zoom) do
    ~H"""
    <button
      id={@id}
      type="button"
      class={[@class, "ix-mark-link"]}
      style={@style}
      phx-click="zoom"
      data-flame-frame
      {zoom_values(@node.zoom)}
      {tip(@node)}
    >
      {render_slot(@inner_block)}
    </button>
    """
  end

  defp mark(assigns) do
    ~H"""
    <div id={@id} class={@class} style={@style} role="group" data-flame-frame {tip(@node)}>
      {render_slot(@inner_block)}
    </div>
    """
  end

  defp cell_class(cell) do
    [
      "ix-treemap-cell",
      "is-depth-#{cell.depth}",
      tone_class(cell.node),
      cell.node[:hatched] && "is-hatched"
    ]
  end

  defp tone_class(node) do
    case node[:tone] do
      nil -> nil
      :other -> "is-tone-other"
      n when is_map_key(@tones, n) -> "is-tone-#{@tones[n]}"
    end
  end

  defp position({x, y, w, h}) do
    "left:#{pct(x, @width)}%;top:#{pct(y, @height)}%;width:#{pct(w, @width)}%;height:#{pct(h, @height)}%"
  end

  defp pct(v, of), do: :erlang.float_to_binary(v / of * 100, decimals: 3)

  defp tip(node),
    do: Map.put(tip_data(node), "aria-label", get_in(node, [:tip, :headline]) || node[:label])

  defp tip_data(node) do
    tip = node[:tip] || %{}

    for {key, attr} <- @tip_attrs, value = tip[key], value not in [nil, ""], into: %{} do
      {attr, value}
    end
  end

  defp zoom_values(zoom), do: Map.new(zoom, fn {k, v} -> {"phx-value-#{k}", v} end)
end
