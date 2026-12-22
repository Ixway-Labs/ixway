defmodule IxwayWeb.FlameGraph do
  @moduledoc """
  The accretion tree, drawn.

  Geometry and rendering live here; `IxwayWeb.SessionLive.Show` keeps the data
  and the events. The layout is deliberately separable from the component so it
  can be asserted on directly — a frame's width is a claim about tokens, and a
  claim worth testing.

  ## Nested `<svg>`, borrowed from DockYard's `flame_on`

  The shape of the renderer is adapted from
  [flame_on](https://github.com/DockYard/flame_on) (MIT): each frame is its own
  `<svg>` element rather than a `<div>`, positioned inside the parent viewport.

  That is not cosmetic. A nested `<svg>` establishes a new viewport, which
  clips its children, so a frame's label is truncated by the frame's own edge
  for free. The `<div>` version could not do this and compensated by hiding the
  label on anything under 4% wide — which on a real session is nearly every
  frame, and is the single reason the graph was unreadable. Every frame now
  carries its name.

  What is *not* borrowed is flame_on's fixed 1276px canvas and its
  hash-a-colour-per-module scheme. Offsets and widths here are percentages of
  the parent viewport, so the graph is responsive without a horizontal
  scrollbar, and colour comes from the validated categorical palette in
  `app.css` keyed by node kind — which is semantic here, where flame_on's
  modules are open-ended.

  ## What the drawing asserts

  * **Width is `total`.** A frame is as wide as the tokens beneath it, and
    children divide their parent exactly, because `Ixway.Observe.Tree`
    guarantees `total = self + Σ children.total`.
  * **A frame with nothing attributed still exists.** A block in the thread
    that no request attributed has zero tokens and would be zero pixels wide.
    It takes a fixed sliver instead, drawn on the surface colour with a dashed
    border, so its existence is visible while its area claims nothing. That is
    the provenance rule applied to geometry: absence must not render as a
    measurement, but neither may it render as nothing at all.
  * **Estimated composition propagates.** A frame is drawn dashed when most of
    its total came from non-exact attributions — including a structural node
    whose own `method` is `nil` because containment has no method. The previous
    rendering treated every `nil` method as an estimate, which desaturated
    every session, agent, turn and message frame in the graph: the whole thing
    was faded, and the distinction provenance exists to draw carried no
    information.
  """

  use Phoenix.Component

  alias Ixway.Observe.FlameNode

  # A row and the surface gap under it. The gap is what separates frames in
  # adjacent rows; horizontal neighbours are separated by their own borders.
  @row_height 26
  @row_gap 4

  # What an unattributed frame gets, as a percentage of the whole graph's
  # width, capped so a parent full of them still leaves room for its measured
  # children.
  @sliver 0.5
  @sliver_cap 0.3

  # Below this, a frame is thinner than its own border and drawing it produces
  # noise rather than information.
  @min_width 0.06

  # The narrowest slice the range selector will let you hold. Below it the
  # handles overlap and there is nothing left to grab.
  @min_span 0.25

  @full_window {0.0, 100.0}

  @doc "Height of one frame row, in pixels."
  @spec row_height() :: pos_integer()
  def row_height, do: @row_height

  @doc "The whole extent — the window a graph opens at."
  @spec full_window() :: {float(), float()}
  def full_window, do: @full_window

  @doc "Whether a window shows less than the whole extent."
  @spec zoomed?(window :: {number(), number()}) :: boolean()
  def zoomed?({from, to}), do: from > 0.0 or to < 100.0

  @doc """
  How much a window magnifies, as a multiple.

  Shown next to the selector, because at 40× a frame's *drawn* width is no
  longer its share of the subtree and the reader is owed the number that says
  so.
  """
  @spec magnification(window :: {number(), number()}) :: float()
  def magnification({from, to}), do: Float.round(100 / max(to - from, @min_span), 1)

  @typedoc "One laid-out frame: a node plus where it goes."
  @type frame :: %{
          id: String.t(),
          key: String.t(),
          kind: String.t(),
          name: String.t(),
          method: String.t() | nil,
          self_tokens: non_neg_integer(),
          total_tokens: non_neg_integer(),
          row: non_neg_integer(),
          left: float(),
          width: float(),
          share: float(),
          estimated?: boolean(),
          measured?: boolean(),
          clipped?: boolean()
        }

  @doc """
  Lays a subtree out as rows of frames, at full extent.

  Offsets and widths are percentages of the visible root, so the result is
  resolution-independent and the whole thing is CSS once it reaches the
  browser. Returns frames in draw order (parents before children).

  Nothing is dropped here — that is `focus/2`'s job, because what is too thin
  to draw depends on how far the reader has zoomed in.
  """
  @spec layout(nodes :: [FlameNode.t()]) :: [frame()]
  def layout([]), do: []

  def layout([root | _rest] = nodes) do
    by_parent = Enum.group_by(nodes, & &1.parent_id)
    estimated = estimated_totals(nodes, by_parent)
    total = max(root.total_tokens, 1)

    root
    |> place(by_parent, estimated, 0.0, 100.0, total, root.depth, [])
    |> Enum.reverse()
  end

  @doc """
  Narrows laid-out frames to a horizontal window, and says what it dropped.

  This is the second zoom, and it is a different one from re-rooting. Clicking
  a frame changes *which subtree* is on screen; the window changes **how much
  of one row** is, at every depth at once. A long conversation is fifty blocks
  wide and five deep, so the interesting question is usually "what is going on
  in that band" rather than "what is inside that one node" — and answering it
  by drilling in means losing the siblings the band was interesting relative
  to.

  Frames that straddle an edge are **clipped rather than scaled**, so a frame
  that began before the window still shows at the window's edge and keeps its
  label. Its drawn width is then no longer its share, which is why a clipped
  frame is marked, `magnification/1` is on screen, and the readout keeps
  quoting true tokens.

  Returns `{frames, dropped}`, where `dropped` counts only frames inside the
  window that are too thin to draw. Frames outside it are not "dropped" —
  the window itself says where they went.
  """
  @spec focus(frames :: [frame()], window :: {number(), number()}) ::
          {[frame()], non_neg_integer()}
  def focus(frames, window \\ @full_window) do
    {from, to} = normalize_window(window)
    span = to - from

    {kept, dropped} =
      Enum.reduce(frames, {[], 0}, fn frame, {kept, dropped} ->
        case fit(frame, from, to, span) do
          {:ok, fitted} -> {[fitted | kept], dropped}
          :too_small -> {kept, dropped + 1}
          :outside -> {kept, dropped}
        end
      end)

    {Enum.reverse(kept), dropped}
  end

  defp fit(frame, from, to, span) do
    left = max(frame.left, from)
    right = min(frame.left + frame.width, to)
    width = (right - left) / span * 100

    cond do
      right <= left ->
        :outside

      width < @min_width ->
        :too_small

      true ->
        {:ok,
         %{
           frame
           | left: (left - from) / span * 100,
             width: width,
             clipped?: frame.left < from or frame.left + frame.width > to
         }}
    end
  end

  @doc """
  Clamps a window into range: inside 0..100 and never narrower than a grab.

  Public because the bounds are the client's too — the selector enforces the
  same ones while dragging, and a drag that ends outside them must land on the
  value the server would have chosen rather than snap somewhere else on the
  next render.
  """
  @spec normalize_window(window :: {number(), number()}) :: {float(), float()}
  def normalize_window({from, to}) do
    from = from |> max(0) |> min(100 - @min_span) |> then(&(&1 * 1.0))
    to = to |> min(100) |> max(from + @min_span) |> then(&(&1 * 1.0))
    {from, to}
  end

  @doc """
  The bands a range selector draws as its thumbnail.

  The top two levels under the root: enough shape to aim at, few enough frames
  that the selector stays chrome rather than becoming a second graph.
  """
  @spec overview(frames :: [frame()]) :: [frame()]
  def overview(frames) do
    case Enum.filter(frames, &(&1.row in 1..2)) do
      [] -> Enum.filter(frames, &(&1.row == 0))
      bands -> bands
    end
  end

  defp place(node, by_parent, estimated, left, width, total, base_depth, acc) do
    frame = %{
      id: node.id,
      key: node.sort_key,
      kind: node.kind,
      name: node.name,
      method: node.method,
      self_tokens: node.self_tokens,
      total_tokens: node.total_tokens,
      row: node.depth - base_depth,
      left: left,
      width: width,
      share: node.total_tokens / total,
      measured?: node.total_tokens > 0,
      estimated?: estimated?(node, Map.get(estimated, node.id, 0)),
      clipped?: false,
      # Carried through so a caller can annotate frames against what the
      # reference points at — the insight tooltips match on these. `Map.get`
      # because synthetic trees (the billed view) may not carry refs.
      ref_kind: Map.get(node, :ref_kind),
      ref_id: Map.get(node, :ref_id)
    }

    children = by_parent |> Map.get(node.id, []) |> Enum.sort_by(& &1.sort_key)

    {acc, _offset} =
      children
      |> Enum.zip(child_widths(children, width))
      |> Enum.reduce({[frame | acc], left}, fn {child, child_width}, {acc, offset} ->
        {place(child, by_parent, estimated, offset, child_width, total, base_depth, acc),
         offset + child_width}
      end)

    acc
  end

  # More than half of what this frame contains was arrived at by something
  # other than measurement. A structural node inherits the character of what it
  # holds, which is the only honest reading — it has no method of its own.
  defp estimated?(%{total_tokens: 0}, _estimated), do: true
  defp estimated?(node, estimated), do: estimated * 2 > node.total_tokens

  # Bottom-up, mirroring `Ixway.Observe.Tree.accumulate/2`: how many of the
  # tokens under a node came from a non-exact attribution.
  defp estimated_totals(nodes, by_parent) do
    nodes
    |> Enum.sort_by(& &1.depth, :desc)
    |> Enum.reduce(%{}, fn node, totals ->
      from_children =
        by_parent |> Map.get(node.id, []) |> Enum.map(&Map.get(totals, &1.id, 0)) |> Enum.sum()

      own =
        if IxwayWeb.DashboardComponents.exact_method?(node.method), do: 0, else: node.self_tokens

      Map.put(totals, node.id, own + from_children)
    end)
  end

  defp child_widths([], _parent_width), do: []

  defp child_widths(children, parent_width) do
    measured = children |> Enum.map(& &1.total_tokens) |> Enum.sum()
    divide(children, parent_width, measured)
  end

  # Nothing under here was attributed at all. Even shares keep the structure
  # legible without any one child claiming area it did not earn.
  defp divide(children, parent_width, 0) do
    List.duplicate(parent_width / length(children), length(children))
  end

  defp divide(children, parent_width, measured) do
    blanks = Enum.count(children, &(&1.total_tokens == 0))
    reserved = min(blanks * @sliver, parent_width * @sliver_cap)
    per_blank = if blanks == 0, do: 0.0, else: reserved / blanks
    remaining = parent_width - reserved

    Enum.map(children, fn
      %{total_tokens: 0} -> per_blank
      child -> remaining * (child.total_tokens / measured)
    end)
  end

  @doc "Total pixel height of a laid-out graph."
  @spec height(frames :: [frame()]) :: pos_integer()
  def height([]), do: @row_height
  def height(frames), do: rows(frames) * (@row_height + @row_gap) - @row_gap

  defp rows(frames), do: 1 + Enum.reduce(frames, 0, &max(&1.row, &2))

  @doc """
  The five kinds the palette keys, in tree order, for a legend.

  `overhead` is deliberately absent — it is the residual, drawn hatched, and
  the legend names it separately rather than as a sixth peer.
  """
  @spec legend() :: [{String.t(), String.t()}]
  def legend do
    [
      {"session", "session"},
      {"agent", "agent"},
      {"turn", "turn"},
      {"message", "message"},
      {"block", "content block"}
    ]
  end

  attr :kind, :string, required: true, values: ~w(session agent turn message block overhead)

  @doc "The matching frame colour for a legend, hatched for unplaced tokens."
  @spec legend_swatch(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def legend_swatch(assigns) do
    ~H"""
    <span
      class="inline-block size-3 rounded-[3px] border-[1.5px]"
      style={legend_style(@kind)}
    ></span>
    """
  end

  defp legend_style("overhead"),
    do:
      "background: repeating-linear-gradient(45deg, var(--flame-overhead-fill) 0 3px, var(--flame-overhead-line) 3px 5px); border-color: var(--flame-overhead-line)"

  defp legend_style(kind),
    do: "background: var(--flame-#{kind}-fill); border-color: var(--flame-#{kind}-line)"

  attr :id, :string, required: true
  attr :frames, :list, required: true, doc: "output of `layout/1`"
  attr :event, :string, default: "zoom", doc: "phx-click event a frame sends"
  attr :in_flight, :integer, default: 0, doc: "requests running but not yet in the tree"

  attr :frame_href, :any,
    default: nil,
    doc: """
    a function from a frame to the page it opens, or nil. The frame's own
    click stays the zoom; the anchor rides on its label, so a frame that
    restates an entity (a billed request) can be opened as well as zoomed.
    Built with `IxwayWeb.Drill.to/2`, so a frame with no anchor gets nil
    and draws its label plainly.
    """

  @doc """
  Draws laid-out frames.

  The hover readout is a `popover="manual"` child of the hooked wrapper:
  `FlameTip` opens it in the browser's top layer and places it in viewport
  coordinates, so the panel or scroller around the graph cannot clip it.
  """
  @spec flame_graph(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def flame_graph(assigns) do
    assigns =
      assigns
      |> assign(:height, height(assigns.frames))
      |> assign(:row_height, @row_height)
      |> assign(:row_gap, @row_gap)

    ~H"""
    <div id={@id} phx-hook="FlameTip" class="relative">
      <%!--
        No `viewBox`, deliberately. A viewBox plus `preserveAspectRatio="none"`
        would let the frames be laid out in convenient 0..100 units, but the
        same non-uniform scale reaches the type inside them — a nested `<svg>`
        without its own viewBox inherits the transform, and a frame cannot
        carry one because its pixel width is not known until layout. Leaving
        the outer viewport unscaled keeps one user unit at one CSS pixel, and
        the percentage x/width below do the arithmetic instead.
      --%>
      <svg
        class="flame-graph"
        width="100%"
        height={@height}
        xmlns="http://www.w3.org/2000/svg"
        role="group"
        aria-label="Accretion tree"
      >
        <defs>
          <%!--
            The residual's texture. `patternUnits` is user space so the hatch
            holds a constant angle and pitch whatever a frame's width, rather
            than stretching with it — and pitch and stripe are tuned against
            the label rather than for their own sake. A heavier hatch reads
            better from across the room and drops the residual's own name to
            roughly 3:1, which is the name that most needs reading.
          --%>
          <pattern
            id={"#{@id}-hatch"}
            width="9"
            height="9"
            patternUnits="userSpaceOnUse"
            patternTransform="rotate(45)"
          >
            <rect width="9" height="9" style="fill: var(--flame-overhead-fill)" />
            <line
              x1="0"
              y1="0"
              x2="0"
              y2="9"
              style="stroke: var(--flame-overhead-line); stroke-width: 1.5; opacity: 0.65"
            />
          </pattern>
        </defs>

        <%!--
          Each frame is a viewport of its own, which is the whole trick: it
          clips its label to its own edge, so a name never has to be hidden for
          being too long to fit.
        --%>
        <svg
          :for={frame <- @frames}
          id={"frame-#{frame.id}"}
          class="flame-frame"
          x={pct(frame.left)}
          y={frame.row * (@row_height + @row_gap)}
          width={pct(frame.width)}
          height={@row_height}
          role="group"
          data-flame-frame
          data-name={frame.name}
          data-kind={frame.kind}
          data-total={frame.total_tokens}
          data-self={frame.self_tokens}
          data-share={:erlang.float_to_binary(frame.share * 100, decimals: 1)}
          data-method={frame.method}
          data-tip-headline={headline(frame)}
          data-tip-sub={subhead(frame)}
          data-tip-insight={frame[:insight]}
          data-tip-detail={"#{frame.kind} · #{frame.name}"}
          data-tip-note={method_title(frame)}
        >
          <rect
            data-flame-zoom
            phx-click={@event}
            phx-value-key={frame.key}
            tabindex="0"
            role="button"
            aria-label={"Zoom to #{aria_label(frame)}. #{method_title(frame)}"}
            x="0"
            y="0"
            width="100%"
            height={@row_height}
            rx={if frame.clipped?, do: "0", else: "3"}
            style={fill_style(frame, @id)}
            stroke-dasharray={frame.estimated? && "4 2.5"}
          />
          <% href = @frame_href && @frame_href.(frame) %>
          <.link :if={href} navigate={href} class="flame-frame-link">
            <title>Open {frame.name}</title>
            <text x="7" y={@row_height / 2}>{frame.name}</text>
          </.link>
          <text :if={!href} x="7" y={@row_height / 2}>{frame.name}</text>
          <text
            :if={frame.width > 11 and frame.measured?}
            class="flame-count"
            x="100%"
            dx="-7"
            y={@row_height / 2}
            text-anchor="end"
          >
            {IxwayWeb.DashboardMetrics.delimit(frame.total_tokens)}
          </text>
        </svg>
      </svg>

      <%!--
        Plain positioned HTML rather than a marker inside the SVG. The first
        attempt nested an `<svg>` at `x="100%"` and drew its rect at `x="-12"`
        — outside that viewport, and a nested viewport clips, so the marker was
        invisible in precisely the case it exists for. There is no coordinate
        arithmetic left here to get wrong.

        A request still running has contributed nothing to measure: its tokens
        do not exist until the response reports usage. So this is a fixed width
        beside the root rather than a share — every other frame's width is a
        claim about tokens, and this one has none to make.
      --%>
      <div
        :if={@in_flight > 0}
        id={"#{@id}-in-flight"}
        class="flame-pending absolute right-0 top-0 rounded-[3px]"
        style={"height: #{@row_height}px; width: 12px"}
        data-flame-frame
        aria-label={"#{@in_flight} request(s) in flight, not yet in this tree"}
        data-tip-headline={"#{@in_flight} in flight"}
        data-tip-sub="running now — nothing to place yet"
        data-tip-detail="A request enters the tree when it settles and its usage is attributed."
      >
      </div>

      <div
        data-flame-tip
        role="tooltip"
        popover="manual"
        class="ix-tip"
      >
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :frames, :list, required: true, doc: "output of `overview/1`"
  attr :from, :float, required: true
  attr :to, :float, required: true
  attr :event, :string, default: "window", doc: "event a committed drag sends"
  attr :class, :any, default: nil

  @doc """
  A range selector over the graph's horizontal extent.

  Two handles and the band between them, over a thumbnail of the top two
  levels — a blank track gives a reader nothing to aim at, and aiming is the
  whole point.

  Three gestures, because people try all three: drag a handle to move one edge,
  drag the band to pan, drag bare track to select a fresh range under the
  pointer. Arrow keys move a focused handle by 2%, shift by 10%.

  Dragging is local and only the *release* is a LiveView event. A round trip
  per pointer move would make the handles feel tethered, and the frames cannot
  be re-laid-out client-side anyway: which frames survive a zoom is a decision
  about tokens, and tokens live on the server.
  """
  @spec flame_range(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def flame_range(assigns) do
    ~H"""
    <div
      id={@id}
      phx-hook=".FlameBrush"
      data-event={@event}
      data-from={pct(@from)}
      data-to={pct(@to)}
      class={[
        "flame-range relative h-6 rounded border border-base-300 bg-base-200",
        @class
      ]}
    >
      <span
        :for={frame <- @frames}
        class="absolute rounded-[1px]"
        style={
          "left: #{pct(frame.left)}; width: #{pct(max(frame.width, 0.2))}; " <>
            "top: #{(frame.row - 1) * 9 + 3}px; height: 7px; " <>
            "background: var(--flame-#{frame.kind}-line)"
        }
      ></span>

      <div
        data-scrim="from"
        class="absolute inset-y-0 left-0 rounded-l bg-base-200/85"
        style={"width: #{pct(@from)}"}
      >
      </div>
      <div
        data-scrim="to"
        class="absolute inset-y-0 rounded-r bg-base-200/85"
        style={"left: #{pct(@to)}; width: #{pct(100 - @to)}"}
      >
      </div>

      <div
        data-window
        class="flame-range-window absolute inset-y-0 border-x-2 border-base-content/70"
        style={"left: #{pct(@from)}; width: #{pct(@to - @from)}"}
      >
        <button
          :for={{edge, value, side} <- [{"from", @from, "-left-1"}, {"to", @to, "-right-1"}]}
          type="button"
          data-handle={edge}
          role="slider"
          aria-label={"#{edge} of the visible range"}
          aria-valuemin="0"
          aria-valuemax="100"
          aria-valuenow={round(value)}
          aria-valuetext={"#{round(value)}% across"}
          class={[
            "flame-range-handle absolute inset-y-0 z-10 my-auto h-5 w-2.5 rounded-sm",
            "border border-base-100 bg-base-content/80 shadow-sm",
            "focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-1",
            side
          ]}
        ></button>
      </div>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".FlameBrush">
        // The drag is local; the release is the event. Bounds are duplicated
        // from `FlameGraph.normalize_window/1` on purpose — a drag that ends
        // out of range has to land where the server would put it, or the next
        // render visibly snaps the handle somewhere the reader did not drop it.
        const MIN_SPAN = 0.25
        const clamp = (v, lo, hi) => Math.min(Math.max(v, lo), hi)

        export default {
          mounted() {
            this.sync()

            this.el.addEventListener("pointerdown", (e) => {
              e.preventDefault()
              const handle = e.target.closest?.("[data-handle]")
              const band = e.target.closest?.("[data-window]")

              if (handle) {
                this.drag = {mode: handle.dataset.handle, x: e.clientX, from: this.from, to: this.to}
              } else if (band) {
                this.drag = {mode: "pan", x: e.clientX, from: this.from, to: this.to}
              } else {
                // Pressing bare track starts a fresh selection under the
                // pointer — the gesture people try first, and without it the
                // only way to move a long way is to drag one handle past the
                // other.
                const at = this.at(e.clientX)
                this.drag = {mode: "new", x: e.clientX, anchor: at}
                this.move(this.drag, 0)
                this.paint()
              }

              this.el.setPointerCapture(e.pointerId)
            })

            this.el.addEventListener("pointermove", (e) => {
              if (!this.drag) return
              this.move(this.drag, this.delta(e.clientX - this.drag.x))
              this.paint()
            })

            const release = (e) => {
              if (!this.drag) return
              this.drag = null
              if (this.el.hasPointerCapture(e.pointerId)) this.el.releasePointerCapture(e.pointerId)
              this.commit()
            }
            this.el.addEventListener("pointerup", release)
            this.el.addEventListener("pointercancel", release)

            // Same range, same commit, from the keyboard.
            this.el.addEventListener("keydown", (e) => {
              const handle = e.target.closest?.("[data-handle]")
              if (!handle) return
              const step = e.shiftKey ? 10 : 2
              const by = {ArrowLeft: -step, ArrowRight: step, Home: -100, End: 100}[e.key]
              if (by === undefined) return
              e.preventDefault()
              this.move({mode: handle.dataset.handle, from: this.from, to: this.to}, by)
              this.paint()
              this.commit()
            })
          },

          // The server is the authority on where the window ended up.
          updated() { if (!this.drag) this.sync() },

          sync() {
            this.from = parseFloat(this.el.dataset.from)
            this.to = parseFloat(this.el.dataset.to)
          },

          delta(pixels) {
            return (pixels / this.el.getBoundingClientRect().width) * 100
          },

          at(clientX) {
            const box = this.el.getBoundingClientRect()
            return clamp(((clientX - box.left) / box.width) * 100, 0, 100)
          },

          move(start, by) {
            if (start.mode === "from") {
              this.from = clamp(start.from + by, 0, start.to - MIN_SPAN)
              this.to = start.to
            } else if (start.mode === "to") {
              this.to = clamp(start.to + by, start.from + MIN_SPAN, 100)
              this.from = start.from
            } else if (start.mode === "new") {
              const edge = clamp(start.anchor + by, 0, 100)
              this.from = Math.min(start.anchor, edge)
              this.to = Math.max(start.anchor, edge)
              if (this.to - this.from < MIN_SPAN) {
                this.to = Math.min(this.from + MIN_SPAN, 100)
                this.from = this.to - MIN_SPAN
              }
            } else {
              const span = start.to - start.from
              this.from = clamp(start.from + by, 0, 100 - span)
              this.to = this.from + span
            }
          },

          paint() {
            const band = this.el.querySelector("[data-window]")
            band.style.left = `${this.from}%`
            band.style.width = `${this.to - this.from}%`

            const before = this.el.querySelector("[data-scrim='from']")
            before.style.width = `${this.from}%`

            const after = this.el.querySelector("[data-scrim='to']")
            after.style.left = `${this.to}%`
            after.style.width = `${100 - this.to}%`
          },

          commit() {
            this.pushEvent(this.el.dataset.event, {from: this.from, to: this.to})
          },
        }
      </script>
    </div>
    """
  end

  # Floats reach CSS and SVG as text, and Elixir renders small ones in
  # scientific notation — `1.0e-5%` is not a length, it is a silently ignored
  # attribute. Fixed decimals everywhere a number becomes a position.
  defp pct(value), do: :erlang.float_to_binary(value * 1.0, decimals: 4) <> "%"

  # Blocks that no request attributed are drawn on the surface, not in their
  # kind's colour: they have no measured area, and a filled frame would say
  # they did. The residual gets the hatch.
  defp fill_style(%{measured?: false, kind: kind}, _id) do
    "fill: var(--color-base-200); stroke: var(--flame-#{kind}-line)"
  end

  defp fill_style(%{kind: "overhead"}, id) do
    "fill: url(##{id}-hatch); stroke: var(--flame-overhead-line)"
  end

  defp fill_style(%{kind: kind}, _id) do
    "fill: var(--flame-#{kind}-fill); stroke: var(--flame-#{kind}-line)"
  end

  defp headline(%{measured?: false}), do: "No tokens attributed"

  defp headline(frame),
    do: "#{IxwayWeb.DashboardMetrics.delimit(frame.total_tokens)} tokens"

  defp subhead(%{measured?: false}), do: "in the thread, attributed elsewhere"

  defp subhead(frame),
    do: "#{:erlang.float_to_binary(frame.share * 100, decimals: 1)}% of this subtree"

  # Every *number* carries a method, and two kinds of frame have no
  # number of their own to carry one: a structural node restates what it holds,
  # and an unattributed block holds nothing. Labelling either "No provenance
  # recorded" reads as a gap in the ledger when it is a property of the shape.
  defp method_title(%{total_tokens: 0}), do: "Nothing attributed to this frame"

  defp method_title(%{self_tokens: 0, method: nil}),
    do: "Contains other frames — its width is their total"

  defp method_title(frame), do: IxwayWeb.DashboardComponents.provenance_title(frame.method)

  defp aria_label(%{measured?: false} = frame) do
    "#{frame.kind}: #{frame.name} — no tokens attributed"
  end

  defp aria_label(frame) do
    "#{frame.kind}: #{frame.name} — " <>
      "#{IxwayWeb.DashboardMetrics.delimit(frame.total_tokens)} tokens, " <>
      "#{:erlang.float_to_binary(frame.share * 100, decimals: 1)}% of this view"
  end
end
