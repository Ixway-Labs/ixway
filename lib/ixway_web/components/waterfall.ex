defmodule IxwayWeb.Waterfall do
  @moduledoc """
  A session's requests on a wall clock, one lane per agent.

  ## Why this is not the flame graph with a different width

  It is the obvious idea and it does not work. The accretion tree stores each
  unique block **once** — that is the whole reason it is O(n) rather than
  O(n²) — so a block has no duration. It was sent in forty requests across
  twenty minutes; asking when it happened has no answer. Duration is a property
  of *requests*, and the tree does not have requests in it.

  Above the message level the tree could be re-weighted, but no weighting
  shows the two things this view exists for.

  **Requests overlap.** A fanned-out session can hold several times its wall
  clock in upstream work, with many requests in flight at the peak. The tree
  draws concurrent subagents as sibling frames with nothing saying they ran at
  once.

  **The wait is not the prompt.** Time to first token grows far more slowly
  than input size, because of caching, so the token graph does not predict
  this one, which is the whole argument for drawing both.

  ## What a bar claims

  A bar spans `requested_at` to `completed_at`. The pale part is the wait
  before first byte and the solid part is generation, which is the split that
  matters: a short `utility` call is nearly all wait and a compaction is
  mostly generation, and they are the same
  shape on any chart that only plots duration.

  Bars are laid out as percentages of the session's own wall clock, which is
  what lets `IxwayWeb.FlameGraph.flame_range/1` drive this view unchanged — the
  range selector reads `left`, `width`, `kind` and `row`, and a bar has all
  four.
  """

  use Phoenix.Component

  import IxwayWeb.DashboardMetrics, only: [delimit: 1]

  alias IxwayWeb.Terms

  @lane_height 20
  @lane_gap 5

  # The turn band. Under each agent's lane when the session has more than one
  # agent — turns of different agents overlap in time, and one strip would
  # stack them — and one full-height "turns" lane otherwise.
  @band_height 6
  @band_gap 1

  # Narrower than this and a bar is thinner than the border around it. Bars are
  # dropped far more often here than frames are in the flame graph: a session
  # is hundreds of requests over an hour, and most of them are sub-pixel until
  # you narrow the range.
  @min_width 0.04

  # A request that never completed has no far end. It gets a fixed stub so it
  # is visible as *started* without claiming a duration nobody measured.
  @stub 0.35

  @typedoc "One request, placed."
  @type bar :: %{
          id: String.t(),
          row: non_neg_integer(),
          kind: String.t(),
          class: String.t() | nil,
          status: String.t() | nil,
          model: String.t() | nil,
          left: float(),
          width: float(),
          wait: float(),
          ms: non_neg_integer() | nil,
          ttft_ms: non_neg_integer() | nil,
          input_tokens: non_neg_integer() | nil,
          output_tokens: non_neg_integer() | nil,
          inflight: non_neg_integer() | nil,
          requested_at: DateTime.t(),
          started_ms: non_neg_integer(),
          complete?: boolean(),
          pending?: boolean(),
          clipped?: boolean()
        }

  # `request_class` is not a fifth peer of the flame graph's node kinds — it is
  # a different axis that happens to want the same five slots. Reusing them
  # keeps one palette on the page rather than two competing ones.
  @palette %{
    "main" => "message",
    "subagent" => "agent",
    "utility" => "overhead",
    "compaction" => "turn",
    "probe" => "block"
  }

  @doc "The palette key a request class draws in."
  @spec palette(class :: String.t() | nil) :: String.t()
  def palette(class), do: Map.get(@palette, class, "block")

  @doc "The classes present in a set of bars, for a legend, in palette order."
  @spec legend(bars :: [bar()]) :: [String.t()]
  def legend(bars) do
    present = MapSet.new(bars, & &1.class)

    (Map.keys(@palette) ++ [nil])
    |> Enum.filter(&MapSet.member?(present, &1))
    |> Enum.map(&(&1 || "unclassified"))
  end

  # The turn band's colours, by activity: the closed activity axis is a
  # category, so it draws on the categorical scale (the `--flame-*` hues the
  # breakdown panels share), never on a status colour. Status red and amber
  # mark outcomes only. Explore and research are the same kind of work and
  # share a hue; review takes the neutral "other" hue.
  @activity_palette [
    {"explore", "session"},
    {"research", "session"},
    {"diagnose", "agent"},
    {"fix", "turn"},
    {"implement", "message"},
    {"test", "block"},
    {"review", "overhead"}
  ]

  @activity_hue Map.new(@activity_palette)

  @doc "The categorical hue an activity draws in."
  @spec activity_hue(activity :: String.t() | nil) :: String.t()
  def activity_hue(activity), do: Map.get(@activity_hue, activity, "overhead")

  @doc "The inline style an activity's legend swatch draws in."
  @spec activity_swatch(activity :: String.t() | nil) :: String.t()
  def activity_swatch(nil), do: "background: var(--color-base-300)"
  def activity_swatch(activity), do: "background: var(--flame-#{activity_hue(activity)}-line)"

  @doc "The CSS colour an activity's band cell fills with."
  @spec activity_fill(activity :: String.t() | nil) :: String.t()
  def activity_fill(nil), do: "var(--color-base-300)"

  def activity_fill(activity) do
    "color-mix(in oklab, var(--flame-#{activity_hue(activity)}-line) 70%, transparent)"
  end

  @doc """
  The activities present in a band, for a legend, in palette order — with
  anything outside the closed axis after them and `unlabeled` last.
  """
  @spec activity_legend(cells :: [map()]) :: [{String.t() | nil, String.t()}]
  def activity_legend(cells) do
    present = cells |> Enum.map(& &1.activity) |> Enum.uniq()
    known = Enum.map(@activity_palette, &elem(&1, 0))
    other = present |> Enum.reject(&(is_nil(&1) or &1 in known)) |> Enum.sort()

    (known ++ other ++ [nil])
    |> Enum.filter(&(&1 in present))
    |> Enum.map(&{&1, &1 || IxwayWeb.Terms.missing(:activity)})
  end

  @doc """
  Places a timeline's requests as bars, in percentages of its wall clock.

  Returns `{bars, extent}` where `extent` is the session's span in
  milliseconds — the number every offset is a fraction of, and the one the
  axis labels count up to.

  A request still *running* (`pending?: true` on the pseudo-request, no
  `completed_at`) is placed against `now`: its bar reaches the moment of the
  read and grows on the page's tick, which is the half that stayed open
  — the settled half of live visibility shipped with the in-flight rows, the
  growing bar needed a clock. A settled request with no completion is a
  different fact (interrupted) and keeps its stub width.
  """
  @spec layout(timeline :: map(), now :: DateTime.t() | nil) :: {[bar()], non_neg_integer()}
  def layout(timeline, now \\ nil)
  def layout(%{requests: []}, _now), do: {[], 0}

  def layout(%{requests: requests, lanes: lanes}, now) do
    rows = lane_rows(lanes)
    {from, extent} = axis(requests, now)

    {Enum.map(requests, &place(&1, rows, from, extent, now)), extent}
  end

  defp lane_rows(lanes) do
    lanes |> Enum.with_index() |> Map.new(fn {lane, index} -> {lane.id, index} end)
  end

  # The one axis everything on the waterfall is placed against: the earliest
  # dispatch, and the span from it to the latest end.
  defp axis(requests, now) do
    from = requests |> Enum.map(& &1.requested_at) |> Enum.min(DateTime)
    to = requests |> Enum.map(&bar_end(&1, now)) |> Enum.max(DateTime)

    # A session of one instantaneous request still has to divide by something.
    {from, max(DateTime.diff(to, from, :millisecond), 1)}
  end

  defp bar_end(%{completed_at: %DateTime{} = completed}, _now), do: completed
  defp bar_end(%{pending?: true, requested_at: requested}, now), do: now || requested
  defp bar_end(%{requested_at: requested}, _now), do: requested

  defp place(request, rows, from, extent, now) do
    started = DateTime.diff(request.requested_at, from, :millisecond)

    ms =
      cond do
        request.completed_at ->
          DateTime.diff(request.completed_at, request.requested_at, :millisecond)

        request[:pending?] && now ->
          max(DateTime.diff(now, request.requested_at, :millisecond), 0)

        true ->
          nil
      end

    ttft =
      request.first_byte_at &&
        DateTime.diff(request.first_byte_at, request.requested_at, :millisecond)

    width = span_width(ms, extent)

    %{
      id: request.id,
      row: Map.get(rows, request.agent_id, 0),
      kind: palette(request.class),
      class: request.class,
      status: request.status,
      model: request.model,
      left: started / extent * 100,
      width: width,
      wait: wait_fraction(ttft, ms),
      ms: ms,
      ttft_ms: ttft,
      input_tokens: request.input_tokens,
      output_tokens: request.output_tokens,
      inflight: request.inflight,
      requested_at: request.requested_at,
      started_ms: started,
      complete?: not is_nil(request.completed_at),
      pending?: request[:pending?] == true,
      clipped?: false
    }
  end

  defp span_width(nil, _extent), do: @stub
  defp span_width(ms, extent), do: max(ms / extent * 100, 0.0)

  # How much of a bar is the wait before the first byte. A request with no
  # first byte recorded is all wait — it never produced one.
  defp wait_fraction(nil, _ms), do: 1.0
  defp wait_fraction(_ttft, nil), do: 1.0
  defp wait_fraction(_ttft, 0), do: 1.0
  defp wait_fraction(ttft, ms), do: min(ttft / ms, 1.0)

  @doc """
  Narrows bars to a horizontal window, and says how many were too thin to draw.

  Mirrors `IxwayWeb.FlameGraph.focus/2` — the same clipping, the same contract,
  the same reason for it. The extra work here is the wait/generation split:
  clipping a bar's left edge moves the boundary *within* the bar, so `wait` is
  recomputed against what survived rather than carried over.
  """
  @spec focus(bars :: [bar()], window :: {number(), number()}) ::
          {[bar()], non_neg_integer()}
  def focus(bars, window \\ {0.0, 100.0}) do
    {from, to} = IxwayWeb.FlameGraph.normalize_window(window)
    span = to - from

    {kept, dropped} =
      Enum.reduce(bars, {[], 0}, fn bar, {kept, dropped} ->
        case fit(bar, from, to, span) do
          {:ok, fitted} -> {[fitted | kept], dropped}
          :too_small -> {kept, dropped + 1}
          :outside -> {kept, dropped}
        end
      end)

    {Enum.reverse(kept), dropped}
  end

  defp fit(bar, from, to, span) do
    left = max(bar.left, from)
    right = min(bar.left + max(bar.width, @stub), to)
    width = (right - left) / span * 100

    cond do
      right <= left -> :outside
      width < @min_width -> :too_small
      true -> {:ok, clip(bar, left, right, from, to, span)}
    end
  end

  defp clip(bar, left, right, from, to, span) do
    boundary = bar.left + max(bar.width, @stub) * bar.wait
    visible = max(right - left, 1.0e-9)

    %{
      bar
      | left: (left - from) / span * 100,
        width: (right - left) / span * 100,
        wait: (min(max(boundary, left), right) - left) / visible,
        clipped?: bar.left < from or bar.left + bar.width > to
    }
  end

  @typedoc "One timed turn, placed on the bars' axis."
  @type cell :: %{
          turn_id: String.t(),
          row: non_neg_integer(),
          left: float(),
          width: float(),
          activity: String.t() | nil,
          domain: String.t() | nil,
          labeled?: boolean(),
          summary: String.t() | nil,
          reason: String.t() | nil,
          agent_kind: String.t() | nil,
          requests: non_neg_integer() | nil,
          billed_tokens: non_neg_integer() | nil,
          calls: non_neg_integer(),
          started_ms: non_neg_integer(),
          ms: non_neg_integer() | nil,
          clipped?: boolean()
        }

  @doc """
  Places a session path's timed turns as band cells, on the **same axis** as
  `layout/2` places the timeline's bars — the same origin, the same extent —
  so a cell sits beside the requests that ran while the turn did.

  Path's shape strip re-laid on a wall clock. One cell per turn with a
  `started_at`; a turn no request placed in time has no place here and is
  counted in words by the summary strip instead. The strip's width-by-tokens
  encoding is the one thing a time axis cannot also carry: tokens stay in the
  readout and the ledger row.

  A cell's `row` is its agent's lane, which is where the component draws it
  when the session has more than one agent; with one agent every cell lands
  on a single band beneath the lanes regardless of `row`.
  """
  @spec turn_band(turns :: [map()], timeline :: map(), now :: DateTime.t() | nil) :: [cell()]
  def turn_band(turns, timeline, now \\ nil)
  def turn_band([], _timeline, _now), do: []
  def turn_band(_turns, %{requests: []}, _now), do: []

  def turn_band(turns, %{requests: requests, lanes: lanes}, now) do
    rows = lane_rows(lanes)
    {from, extent} = axis(requests, now)

    for %{started_at: %DateTime{} = started} = turn <- turns do
      started_ms = DateTime.diff(started, from, :millisecond)
      ms = turn.ended_at && max(DateTime.diff(turn.ended_at, started, :millisecond), 0)

      %{
        turn_id: turn.turn_id,
        row: Map.get(rows, turn.agent_id, 0),
        left: started_ms / extent * 100,
        width: if(ms, do: ms / extent * 100, else: 0.0),
        activity: turn.activity,
        domain: turn.domain,
        labeled?: turn.labeled?,
        summary:
          if(Map.get(turn, :provisional?, false) and is_binary(turn.summary),
            do: "Observed so far: " <> turn.summary,
            else: turn.summary
          ),
        reason: turn.reason,
        agent_kind: turn.agent_kind,
        requests: turn.requests,
        billed_tokens: turn.billed_tokens,
        calls: length(turn.calls),
        started_ms: started_ms,
        ms: ms,
        clipped?: false
      }
    end
  end

  @doc """
  Narrows band cells to a horizontal window.

  As `focus/2` for bars, except that nothing is dropped for being thin: a
  cell is an anchor to a ledger row as much as a mark, and an instantaneous
  turn still happened, so it keeps the minimum drawable width instead.
  """
  @spec focus_band(cells :: [cell()], window :: {number(), number()}) :: [cell()]
  def focus_band(cells, window \\ {0.0, 100.0}) do
    {from, to} = IxwayWeb.FlameGraph.normalize_window(window)
    span = to - from

    for cell <- cells,
        left = max(cell.left, from),
        right = min(cell.left + max(cell.width, @min_width), to),
        right > left do
      %{
        cell
        | left: (left - from) / span * 100,
          width: max((right - left) / span * 100, @min_width),
          clipped?: cell.left < from or cell.left + cell.width > to
      }
    end
  end

  @doc """
  Evenly spaced elapsed-time ticks across an extent.

  Elapsed rather than clock time: a reader looking at one session wants "four
  minutes in", and a wall-clock label makes them subtract.
  """
  @spec ticks(
          extent_ms :: non_neg_integer(),
          window :: {number(), number()},
          count :: pos_integer()
        ) ::
          [%{at: float(), at_ms: non_neg_integer(), label: String.t()}]
  def ticks(extent_ms, window \\ {0.0, 100.0}, count \\ 6)
  def ticks(0, _window, _count), do: []

  def ticks(extent_ms, {from, to}, count) do
    # How far apart the ticks sit: past the hour a zoomed axis needs the
    # seconds to tell its labels apart (`IxwayWeb.DurationText.tick/2`).
    step_ms = (to - from) / 100 * extent_ms / count

    for i <- 0..count do
      at = i / count * 100
      at_ms = round((from + (to - from) * (at / 100)) / 100 * extent_ms)
      # `at_ms` as well as the label: an axis that can be read as a date
      # needs the offset as a number, and re-deriving it in the view would
      # be the same arithmetic in a second place.
      %{at: at, at_ms: at_ms, label: IxwayWeb.DurationText.tick(at_ms, step_ms)}
    end
  end

  @doc """
  The instant the axis starts at — the session's earliest dispatch.

  The offsets every bar and tick carries are measured from here, so a
  surface rendering the axis as wall-clock time needs it; `layout/2` uses
  the same `axis/2` to place the bars.
  """
  @spec origin(timeline :: map()) :: DateTime.t() | nil
  def origin(%{requests: []}), do: nil

  def origin(%{requests: requests}),
    do: requests |> Enum.map(& &1.requested_at) |> Enum.min(DateTime)

  @doc """
  A millisecond count on this axis, as a reader would say it.

  `IxwayWeb.DurationText.tick/1`: the dashboard's one duration rule, with the
  origin reading `"0s"` rather than as a measurement.
  """
  @spec elapsed(ms :: integer()) :: String.t()
  def elapsed(ms), do: IxwayWeb.DurationText.tick(ms)

  @doc """
  The band a range selector draws as its thumbnail.

  Every bar collapsed onto one row. `FlameGraph.overview/1` takes the top two
  levels of a tree, which is the right answer there and the wrong one here:
  lanes are agents, not depth, so "the first two lanes" is an arbitrary pair of
  subagents. What a reader aims at on a time axis is *when there was traffic*,
  which is every lane at once.
  """
  @spec overview(bars :: [bar()]) :: [bar()]
  def overview(bars), do: Enum.map(bars, &%{&1 | row: 1})

  attr :id, :string, required: true
  attr :bars, :list, required: true, doc: "output of `focus/2`"
  attr :lanes, :list, required: true
  attr :ticks, :list, default: []
  attr :event, :string, default: "inspect_request"
  attr :band, :list, default: [], doc: "output of `focus_band/2`; nothing draws no band"
  attr :band_event, :string, default: "focus_turn"

  @doc """
  Draws placed bars, and the turn band beneath them.

  Same nested-`<svg>` construction as the flame graph, for the same reason: a
  bar is its own viewport, so a label is clipped by the bar's own edge. Unlike
  the flame graph, most bars carry no label at all — a session is hundreds of
  requests and the lane already names the agent, so a name goes on a bar only
  once it is wide enough to be a thing the reader is looking at rather than one
  tick among three hundred.

  The band is a thin strip under each agent's lane when the session has more
  than one agent (turns of different agents overlap in time, and one strip
  would stack them), and one full-height `turns` lane otherwise. Its cells
  carry the same `data-tip-*` lines as the bars, so the one `FlameTip` hook
  reads both.
  """
  @spec waterfall(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def waterfall(assigns) do
    per_lane? = assigns.band != [] and Enum.count(assigns.lanes, & &1.id) > 1
    single? = assigns.band != [] and not per_lane?
    pitch = @lane_height + @lane_gap + if(per_lane?, do: @band_height + @band_gap, else: 0)
    rows = max(length(assigns.lanes), 1) + if(single?, do: 1, else: 0)

    assigns =
      assigns
      |> assign(:lane_height, @lane_height)
      |> assign(:lane_gap, @lane_gap)
      |> assign(:band_height, if(per_lane?, do: @band_height, else: @lane_height))
      |> assign(:band_gap, @band_gap)
      |> assign(:pitch, pitch)
      |> assign(:per_lane?, per_lane?)
      |> assign(:single?, single?)
      |> assign(:band_row, length(assigns.lanes))
      |> assign(:height, rows * pitch - @lane_gap)

    ~H"""
    <div id={@id} phx-hook="FlameTip" class="relative flex gap-2">
      <div class="w-48 shrink-0 pt-px">
        <%!--
          A lane is named for its agent (`Ixway.Observe.SessionAgents`): the
          task its spawn call stated, indented under the agent that spawned
          it. Fourteen lanes that each said "subagent" told a reader nothing
          about which bar was whose.
        --%>
        <div
          :for={{lane, index} <- Enum.with_index(@lanes)}
          id={"lane-#{index}"}
          class="flex items-center gap-1 overflow-hidden whitespace-nowrap text-xs text-base-content/70"
          style={"height: #{@pitch - @lane_gap}px; margin-bottom: #{@lane_gap}px; padding-left: #{lane_indent(lane)}px"}
          title={lane_title(lane)}
        >
          <span :if={lane_depth(lane) > 0} class="shrink-0 text-base-content/40">↳</span>
          <span class="min-w-0 grow truncate">{lane_label(lane)}</span>
          <span class="shrink-0 tabular-nums">{lane.requests}</span>
          <span class="sr-only">lane {index + 1}</span>
        </div>
        <div
          :if={@single?}
          class="flex items-center justify-end gap-1.5 overflow-hidden whitespace-nowrap text-xs text-base-content/60"
          style={"height: #{@lane_height}px; margin-bottom: #{@lane_gap}px"}
          title={"turns · #{length(@band)} placed in time"}
        >
          <span class="truncate">turns</span>
          <span class="shrink-0 tabular-nums">{length(@band)}</span>
        </div>
      </div>

      <div class="relative grow">
        <svg
          class="flame-graph"
          width="100%"
          height={@height}
          xmlns="http://www.w3.org/2000/svg"
          role="group"
          aria-label="Requests over time"
        >
          <%!-- Behind the bars: the lane bands and the elapsed-time grid. --%>
          <rect
            :for={index <- 0..(max(length(@lanes), 1) - 1)}
            x="0"
            y={index * @pitch}
            width="100%"
            height={@lane_height}
            rx="2"
            class="flame-lane"
          />
          <rect
            :if={@single?}
            x="0"
            y={@band_row * @pitch}
            width="100%"
            height={@lane_height}
            rx="2"
            class="flame-lane"
          />
          <line
            :for={tick <- @ticks}
            x1={"#{tick.at}%"}
            x2={"#{tick.at}%"}
            y1="0"
            y2={@height}
            class="flame-grid"
          />

          <svg
            :for={bar <- @bars}
            id={"bar-#{bar.id}"}
            class="flame-frame"
            x={pct(bar.left)}
            y={bar.row * @pitch}
            width={pct(bar.width)}
            height={@lane_height}
            phx-click={@event}
            phx-value-id={bar.id}
            phx-keydown={@event}
            phx-key="Enter"
            tabindex="0"
            role="button"
            aria-label={aria_label(bar)}
            data-flame-frame
            data-tip-headline={headline(bar)}
            data-tip-sub={split_phrase(bar)}
            data-tip-insight={bar[:insight]}
            data-tip-detail={subject(bar)}
            data-tip-note={tokens_phrase(bar)}
            data-tip-extra={context_phrase(bar)}
          >
            <%!--
              Two rects, not one with a gradient: the boundary is a measured
              instant and a gradient would blur exactly the number this view
              exists to show.
            --%>
            <rect
              x="0"
              y="0"
              width={pct(bar.wait * 100)}
              height={@lane_height}
              rx="2"
              style={"fill: var(--flame-#{bar.kind}-line); opacity: .38"}
            />
            <rect
              x={pct(bar.wait * 100)}
              y="0"
              width="100%"
              height={@lane_height}
              rx="2"
              style={"fill: var(--flame-#{bar.kind}-line)"}
              stroke-dasharray={not bar.complete? && "3 2"}
            />
            <text :if={bar.width > 3} x="6" y={@lane_height / 2} class="flame-on-mark">
              {label(bar)}
            </text>
          </svg>

          <%!--
            The turn band. A cell is what Path's shape strip was — one turn,
            coloured by activity, linking to its ledger row — placed where the
            turn ran rather than sized by what it cost. Click or Enter pages
            the ledger to the row and marks it.
          --%>
          <g :if={@band != []} id="turn-band" role="group" aria-label="Turns over time">
            <svg
              :for={cell <- @band}
              id={"turn-#{cell.turn_id}"}
              class="flame-frame"
              x={pct(cell.left)}
              y={cell_y(cell, @per_lane?, @pitch, @lane_height, @band_gap, @band_row)}
              width={pct(cell.width)}
              height={@band_height}
              phx-click={@band_event}
              phx-value-turn={cell.turn_id}
              phx-keydown={@band_event}
              phx-key="Enter"
              tabindex="0"
              role="button"
              aria-label={cell_aria_label(cell)}
              data-flame-frame
              data-turn-id={cell.turn_id}
              data-lane={cell.row}
              data-tip-headline={cell.summary || cell.reason}
              data-tip-sub={cell_sub(cell)}
              data-tip-detail={cell_detail(cell)}
              data-tip-extra={cell_context(cell)}
            >
              <rect
                x="0"
                y="0"
                width="100%"
                height="100%"
                rx="1"
                style={"fill: #{activity_fill(cell.activity)}"}
              />
            </svg>
          </g>
        </svg>

        <div class="mt-1 flex justify-between text-xs tabular-nums text-base-content/60">
          <span :for={tick <- @ticks}>{tick.label}</span>
        </div>
      </div>

      <%!--
        The hover readout, a direct child of the hooked element. It is a
        `popover="manual"` that `FlameTip` opens in the top layer and places in
        viewport coordinates, so the panel around the timeline cannot clip it.
      --%>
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

  defp pct(value), do: :erlang.float_to_binary(value * 1.0, decimals: 4) <> "%"

  # Lanes from `Ixway.Observe.SessionAgents.arrange_lanes/2` carry a label and
  # a depth; a caller that passes bare lanes still gets the kind, unindented.
  defp lane_label(lane), do: Map.get(lane, :label) || lane.kind
  defp lane_depth(lane), do: Map.get(lane, :depth) || 0

  # Capped so a deep fork chain cannot push its label out of the column.
  defp lane_indent(lane), do: min(lane_depth(lane), 4) * 10

  # "Mostly", because an agent is not one model: routing can serve one
  # agent's requests from several, and the roster names the one that served
  # most of them. The goal follows on a line of its own.
  defp lane_title(lane) do
    head =
      [
        lane_label(lane),
        Map.get(lane, :subagent_type),
        Map.get(lane, :model) && "mostly #{lane.model}",
        "#{lane.requests} requests"
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.join(" · ")

    case Map.get(lane, :goal) do
      nil -> head
      goal -> head <> "\nGoal: " <> goal
    end
  end

  # Under its agent's lane, or on the one band beneath every lane.
  defp cell_y(cell, true, pitch, lane_height, band_gap, _band_row),
    do: cell.row * pitch + lane_height + band_gap

  defp cell_y(_cell, false, pitch, _lane_height, _band_gap, band_row), do: band_row * pitch

  defp cell_sub(%{labeled?: false}), do: "unlabeled"
  defp cell_sub(cell), do: "#{cell.activity} · #{cell.domain}"

  # Loop depth, cost and calls — the ledger row's gutter, on hover. Absent
  # figures are absent here too rather than zero.
  defp cell_detail(cell) do
    [
      cell.requests && "#{delimit(cell.requests)} req",
      cell.billed_tokens && "#{delimit(cell.billed_tokens)} tokens",
      "#{delimit(cell.calls)} #{if cell.calls == 1, do: "call", else: "calls"}"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp cell_context(cell) do
    [
      cell.agent_kind,
      "started #{elapsed(cell.started_ms)} in",
      cell.ms && "#{elapsed(cell.ms)} long"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp cell_aria_label(cell) do
    "#{cell.agent_kind || "turn"} turn at #{elapsed(cell.started_ms)} — #{cell.summary || cell.reason}"
  end

  defp label(bar), do: bar.class || "unclassified"

  # The readout's lines are public: the ledger's request disclosures quote a
  # request in exactly the words its bar does, so a reader moving between the
  # two holds one vocabulary and the two can never disagree about a number.

  @doc """
  A bar's headline: its duration, or which of the two facts a missing
  completion is. Running and interrupted wear the same missing completion;
  the pending flag is what tells them apart.
  """
  @spec headline(bar :: bar()) :: String.t()
  def headline(%{pending?: true} = bar), do: "Still running — #{elapsed(bar.ms)} so far"
  def headline(%{complete?: false}), do: "Never completed"
  def headline(bar), do: "#{Terms.measure(:duration)} #{elapsed(bar.ms)}"

  @doc """
  The wait/generate split. The split is the point: a utility call and a
  compaction are the same shape on a chart that only plots duration, and
  opposite ones here.
  """
  @spec split_phrase(bar :: bar()) :: String.t()
  def split_phrase(%{ttft_ms: nil}), do: "no first byte recorded"

  def split_phrase(bar),
    do:
      "#{Terms.measure(:ttft)} #{elapsed(bar.ttft_ms)} · generating #{elapsed(max((bar.ms || 0) - bar.ttft_ms, 0))}"

  @doc """
  What the request cost, in the other currency, with the generation rate
  where it is measurable. The flame graph answers "which content" and this
  answers "which request"; the same token counts appear on both, against the
  two different things they are a property of. `nil` when nothing was
  reported.
  """
  @spec tokens_phrase(bar :: bar()) :: String.t() | nil
  def tokens_phrase(%{input_tokens: nil, output_tokens: nil}), do: nil

  def tokens_phrase(bar) do
    "#{delimit(bar.input_tokens)} in → " <>
      "#{delimit(bar.output_tokens)} out" <> rate(bar)
  end

  # Output tokens per second of generation. This is the number that decides
  # whether a backend is worth routing to, and it cannot be read off either
  # axis on its own — it is the one thing that needs both.
  defp rate(%{ms: ms, ttft_ms: ttft, output_tokens: out})
       when is_integer(ms) and is_integer(ttft) and is_integer(out) and out > 0 do
    case ms - ttft do
      generating when generating >= 250 ->
        " · #{IxwayWeb.Metric.throughput(out, generating)}"

      _too_short ->
        ""
    end
  end

  defp rate(_bar), do: ""

  defp subject(bar) do
    case bar.model do
      nil -> label(bar)
      model -> "#{label(bar)} · #{model}"
    end
  end

  @doc """
  Where the request sat: how far into the session it started, the depth it
  faced on arrival, and its status where that was not `ok`.
  """
  @spec context_phrase(bar :: bar()) :: String.t()
  def context_phrase(bar) do
    [
      "started #{elapsed(bar.started_ms)} in",
      queue_phrase(bar.inflight),
      status_phrase(bar.status)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  # `inflight_at_dispatch` is the depth this request faced on arrival — the
  # displacement cost, and the only place it is visible to a reader.
  defp queue_phrase(nil), do: nil
  defp queue_phrase(0), do: "backend idle"
  defp queue_phrase(1), do: "1 already in flight"
  defp queue_phrase(n), do: "#{n} already in flight"

  defp status_phrase(nil), do: nil
  defp status_phrase("ok"), do: nil
  defp status_phrase(status), do: status

  defp aria_label(bar) do
    "#{label(bar)} request at #{elapsed(bar.started_ms)} — #{detail(bar)}"
  end

  defp detail(%{pending?: true}), do: "still running"
  defp detail(%{complete?: false}), do: "never completed"

  defp detail(bar) do
    "#{Terms.measure(:duration)} #{elapsed(bar.ms)}, #{wait_phrase(bar.ttft_ms)}" <>
      model_phrase(bar.model)
  end

  defp wait_phrase(nil), do: "no first byte recorded"
  defp wait_phrase(ttft), do: "#{Terms.measure(:ttft)} #{elapsed(ttft)}"

  defp model_phrase(nil), do: ""
  defp model_phrase(model), do: " · #{model}"
end
