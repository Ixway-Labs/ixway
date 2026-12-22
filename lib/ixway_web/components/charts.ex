defmodule IxwayWeb.Charts do
  @moduledoc """
  Server-rendered SVG charts for query results (ADR-0068, ADR-0016's chart
  exception), built the way `IxwayWeb.FlameGraph` is: layout in Elixir,
  inline `<svg>` in HEEx, with shared immediate hover/focus readouts.

  Every mark takes an optional `drill` href (R11): a mark with one is an
  `<a>` around the SVG mark. Build it with `IxwayWeb.Drill.to/2`, which
  carries `via`; a chart never spells a URL itself. A nil value is absence,
  not zero: no mark is drawn and the title reads `—`. `stacked/1`, `spark/1`,
  `meter/1` and `baseline_waterfall/1` extend the kit below.

  Six function components over an `Ixway.Query.Presenter.Result`'s
  columns and rows: `line/1` (a timeseries, one polyline per series),
  `bar/1` (horizontal bars for one key and one measure), `donut/1` (a
  pie: one arc per key value, the top five and an `other`), `histogram/1`
  (the planner's `width_bucket` bins as columns), `stat/1` (a row of
  tiles for an ungrouped aggregate) and `table/1` (every shape's
  fallback, with an optional drill link per row).

  Colour is the five-hue categorical palette `app.css` declares as
  `--flame-*-line`, theme-aware because the variables are; the sixth slot,
  `--flame-overhead-line`, is reserved for "other" for the default six-part view. Explicit top-ten
  donut views may opt into more arcs while retaining the same palette. Values are formatted by the column's unit: money
  as `IxwayWeb.Metric.money/1`, tokens and counts delimited, milliseconds and
  ratios rounded.
  """

  use Phoenix.Component

  import IxwayWeb.Charts.Drawing,
    only: [mark: 1, readout: 1, view_hue: 3, estimated_style: 1, fmt: 1]

  alias IxwayWeb.Charts.{Drawing, TimeSeries}
  alias IxwayWeb.Metric

  attr :id, :string, required: true

  attr :series, :list,
    required: true,
    doc:
      "[%{key, points: [{iso_time, value} | {iso_time, value, drill}]}]; a nil value draws no mark, `drill` is a href (build it with `IxwayWeb.Drill.to/2`, which carries `via`)"

  attr :unit, :atom,
    required: true,
    doc:
      "how values read (`format/2`): `:usd`, `:unit_usd`, `:tokens`, `:count`, `:ratio`, `:ms`, `:minutes`, `:bytes`, or `:none` for a chart that is genuinely unitless; never nil"

  attr :label, :string, default: nil, doc: "the chart's accessible name: what it shows"

  attr :colors, :map,
    default: nil,
    doc:
      "the view's colours, `%{key => hue}` from `IxwayWeb.Breakdown.colors/2`: a key it names keeps that hue, any other key takes the \"other\" hue. Without it, hues follow rank"

  @doc "A timeseries: one polyline per series over a shared time axis."
  @spec line(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def line(assigns), do: TimeSeries.line(assigns)

  attr :id, :string, required: true

  attr :rows, :list,
    required: true,
    doc:
      "[%{label, value, drill, estimated}], at most 25 drawn; a nil value draws no bar, `drill` is a href, `estimated: true` draws that bar as an estimate"

  attr :unit, :atom,
    required: true,
    doc:
      "how values read (`format/2`): `:usd`, `:unit_usd`, `:tokens`, `:count`, `:ratio`, `:ms`, `:minutes`, `:bytes`, or `:none` for a chart that is genuinely unitless; never nil"

  attr :label, :string, default: nil, doc: "the chart's accessible name: what it shows"

  attr :ordered, :boolean,
    default: false,
    doc: "keep the caller's order, e.g. leaders by value then pinned remainders"

  attr :estimated, :boolean,
    default: false,
    doc: "every bar is an estimate, not a recorded figure: dashed outline, one marker"

  attr :renderer, :atom, default: :auto, values: [:auto, :native]

  @doc """
  Horizontal bars, longest first unless `ordered`.

  Every value prints through `format/2`, whichever renderer draws it. Money
  (`:usd`), durations (`:ms`, `:minutes`), linked rows and estimated rows
  always draw natively: Fude writes numbers in its own forms in the browser
  and has no dashed mark. Other plain bars draw through Fude, with the exact
  server-formatted figures in an accessible table.

  An estimated bar (a row's `estimated: true`, or the chart's `estimated`)
  is a dashed outline over a faint tint, never the solid fill of a recorded
  figure, and its value carries the `estimated` marker.
  """
  @spec bar(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def bar(assigns) do
    if native_bar?(assigns) do
      native_bar(assigns)
    else
      rows =
        assigns
        |> bar_rows()
        |> Enum.map(&%{x: &1.label, series: "", value: &1.value})

      assigns = assign(assigns, :rows, rows)

      ~H"<IxwayWeb.FudeCharts.bar id={@id} rows={@rows} unit={@unit} label={@label} />"
    end
  end

  # Fude formats numbers in the browser; money and durations must read as
  # `format/2` prints them, and Fude has no dashed mark for an estimate.
  @native_units [:usd, :unit_usd, :ms, :minutes]

  defp native_bar?(%{renderer: :native}), do: true
  defp native_bar?(%{estimated: true}), do: true
  defp native_bar?(%{unit: unit}) when unit in @native_units, do: true

  defp native_bar?(%{rows: rows}),
    do: Enum.any?(rows, &(Map.get(&1, :drill) || Map.get(&1, :estimated) == true))

  # At most 25 bars, longest first unless the caller's order is the point.
  defp bar_rows(%{ordered: true, rows: rows}), do: Enum.take(rows, 25)

  defp bar_rows(%{rows: rows}),
    do: rows |> Enum.sort_by(&{&1.value != nil, number(&1.value)}, :desc) |> Enum.take(25)

  defp native_bar(assigns) do
    rows = bar_rows(assigns)

    max = rows |> Enum.map(&number(&1.value)) |> Enum.max(fn -> 0 end)
    max = if max == 0, do: 1, else: max

    rows =
      Enum.map(
        rows,
        &Map.put(&1, :estimated, assigns.estimated or Map.get(&1, :estimated) == true)
      )

    assigns = assign(assigns, rows: rows, max: max)

    ~H"""
    <div id={@id} class="flex flex-col gap-1.5" role="group" aria-label={@label} phx-hook="FlameTip">
      <div
        :for={row <- @rows}
        class="grid grid-cols-[minmax(0,1fr)_minmax(3rem,2fr)_auto] items-center gap-3 text-sm sm:grid-cols-[minmax(6rem,14rem)_1fr_auto]"
      >
        <.link
          :if={Map.get(row, :drill)}
          navigate={row.drill}
          class="truncate link link-hover"
          data-flame-frame
          data-tip-headline={bar_headline(row, @unit)}
        >{row.label || "—"}</.link>
        <span
          :if={!Map.get(row, :drill)}
          class="truncate"
          tabindex="0"
          data-flame-frame
          data-tip-headline={bar_headline(row, @unit)}
        >
          {row.label || "—"}
        </span>
        <svg
          viewBox="0 0 100 10"
          preserveAspectRatio="none"
          class="h-7 w-full"
        >
          <.mark
            href={Map.get(row, :drill)}
            label={bar_headline(row, @unit)}
          >
            <rect
              :if={row.value != nil}
              x="0"
              y="0"
              width="100"
              height="10"
              fill="transparent"
              pointer-events="all"
            />
            <rect
              :if={row.value != nil and !row.estimated}
              x="0"
              y="0"
              height="10"
              width={fmt(number(row.value) / @max * 100)}
              style="fill: var(--flame-agent-fill); stroke: var(--flame-agent-line); stroke-width: 0.5"
              data-mark
            >
              <desc>{row.label || "—"} · {format(row.value, @unit)}</desc>
            </rect>
            <rect
              :if={row.value != nil and row.estimated}
              x="0.4"
              y="0.6"
              height="8.8"
              width={fmt(max(number(row.value) / @max * 100 - 0.8, 0))}
              style={estimated_style("agent")}
              data-mark
              data-estimated
            >
              <desc>{row.label || "—"} · {format(row.value, @unit)} · estimated</desc>
            </rect>
          </.mark>
        </svg>
        <span
          :if={!row.estimated or @estimated}
          class="font-mono tabular-nums text-base-content/80"
        >{format(row.value, @unit)}</span>
        <span
          :if={row.estimated and !@estimated}
          class="inline-flex items-center gap-1.5 font-mono tabular-nums text-base-content/80"
        >
          {format(row.value, @unit)}
          <IxwayWeb.DashboardMetrics.basis_marker kind={:estimated} class="badge-xs" />
        </span>
      </div>
      <p :if={@estimated} class="flex justify-end">
        <IxwayWeb.DashboardMetrics.basis_marker kind={:estimated} />
      </p>
      <.readout />
    </div>
    """
  end

  defp bar_headline(%{estimated: true} = row, unit),
    do: "#{row.label || "—"} · #{format(row.value, unit)} · estimated"

  defp bar_headline(row, unit), do: "#{row.label || "—"} · #{format(row.value, unit)}"

  attr :id, :string, required: true

  attr :rows, :list,
    required: true,
    doc:
      "[%{label, value, drill, key, hue, estimated}]; up to `max_parts` arcs, folding overflow into `other`. A nil value draws no arc and reads `—`; `drill` is a href. `key` names the row in `colors` (the label when absent); a row's own `hue` (one of `palette/0`) wins over both. `estimated: true` draws that arc as an estimate"

  attr :unit, :atom,
    required: true,
    doc:
      "how values read (`format/2`): `:usd`, `:unit_usd`, `:tokens`, `:count`, `:ratio`, `:ms`, `:minutes`, `:bytes`, or `:none` for a chart that is genuinely unitless; never nil"

  attr :max_parts, :integer,
    default: 6,
    doc: "maximum arcs including the remainder; use 11 for an explicit top-ten view"

  attr :ordered, :boolean,
    default: false,
    doc: "keep the caller's order, e.g. leaders by value, then the remainder, then unknowns"

  attr :center, :boolean, default: false, doc: "print the total in the ring (additive rows only)"

  attr :caption, :string,
    default: nil,
    doc:
      "the small caption under the centre total; with `center` and none given, the unit's (`total` for money and counts, `tokens`)"

  attr :label, :string, default: nil, doc: "the chart's accessible name: what it shows"

  attr :colors, :map,
    default: nil,
    doc:
      "the view's colours, `%{key => hue}` from `IxwayWeb.Breakdown.colors/2`: a key it names keeps that hue, any other key takes the \"other\" hue. Without it, hues follow rank"

  @doc """
  A donut: one arc per key value, largest first, with a legend that carries
  the share.

  With `center`, the total sits in the ring with a caption: the caller's, or
  the unit's when none is given (`total` for `:usd` and `:count`, `tokens`
  for `:tokens`). A donut without `center` draws no total.

  An estimated part (`estimated: true` on its row) is a faint tint with
  dashed edges, never the solid arc of a recorded figure, and its legend
  entry carries the `estimated` marker. When any part is estimated, the
  centre total is outlined dashed too: it is not wholly a recorded figure.
  Parts folded into `other` make it estimated only when all of them are.
  """
  @spec donut(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def donut(assigns) do
    rows = donut_rows(assigns.rows, assigns.max_parts, assigns.ordered)
    sum = donut_sum(rows)
    total = if is_nil(sum) or sum == 0, do: 1, else: sum
    circumference = 2 * :math.pi() * 40

    {arcs, _offset} =
      rows
      |> Enum.with_index()
      |> Enum.map_reduce(0, fn {row, i}, offset ->
        share = (row.value || 0) / total
        length = share * circumference

        {%{
           label: row.label || "—",
           value: row.value,
           drill: row.drill,
           share: share,
           hue: row.hue || view_hue(assigns.colors, row.key, i),
           dash: "#{fmt(length)} #{fmt(circumference - length)}",
           offset: fmt(-offset),
           estimated: row.estimated,
           edges: row.estimated && arc_edges(share, offset / circumference)
         }, offset + length}
      end)

    assigns =
      assign(assigns,
        arcs: arcs,
        sum: sum,
        caption: assigns.caption || (assigns.center && center_caption(assigns.unit)),
        estimated?: Enum.any?(arcs, & &1.estimated)
      )

    ~H"""
    <figure id={@id} class="flex flex-wrap items-center gap-6" phx-hook="FlameTip">
      <div class="relative h-40 w-40">
        <svg viewBox="0 0 100 100" class="h-40 w-40" role="group" aria-label={@label || "pie"}>
          <circle cx="50" cy="50" r="40" fill="none" stroke-width="16" class="stroke-base-300" />
          <%= for arc <- @arcs, arc.value != nil, !arc.estimated do %>
            <.mark
              href={arc.drill}
              label={"#{arc.label} · #{format(arc.value, @unit)} · #{Float.round(arc.share * 100, 1)}%"}
            >
              <circle
                cx="50"
                cy="50"
                r="40"
                fill="none"
                stroke-width="16"
                stroke-dasharray={arc.dash}
                stroke-dashoffset={arc.offset}
                transform="rotate(-90 50 50)"
                style={"stroke: var(--flame-#{arc.hue}-line)"}
                data-slice={arc.label}
                data-mark
              >
                <desc>
                  {arc.label} · {format(arc.value, @unit)} · {Float.round(arc.share * 100, 1)}%
                </desc>
              </circle>
            </.mark>
          <% end %>
          <%= for arc <- @arcs, arc.value != nil, arc.estimated do %>
            <.mark
              href={arc.drill}
              label={"#{arc.label} · #{format(arc.value, @unit)} · #{Float.round(arc.share * 100, 1)}% · estimated"}
            >
              <g transform="rotate(-90 50 50)" data-slice={arc.label} data-mark data-estimated>
                <circle
                  cx="50"
                  cy="50"
                  r="40"
                  fill="none"
                  stroke-width="16"
                  stroke-dasharray={arc.dash}
                  stroke-dashoffset={arc.offset}
                  style={"stroke: var(--flame-#{arc.hue}-fill); stroke-opacity: 0.45"}
                />
                <circle
                  :for={edge <- arc.edges}
                  cx="50"
                  cy="50"
                  r={edge.r}
                  fill="none"
                  stroke-width="0.8"
                  stroke-dasharray={edge.dash}
                  stroke-dashoffset={edge.offset}
                  style={"stroke: var(--flame-#{arc.hue}-line)"}
                />
                <desc>
                  {arc.label} · {format(arc.value, @unit)} · {Float.round(arc.share * 100, 1)}% · estimated
                </desc>
              </g>
            </.mark>
          <% end %>
        </svg>
        <div :if={@center} class="ix-donut-center">
          <span
            class={["ix-donut-total", @estimated? && "ix-money-est"]}
            data-center
            tabindex="0"
            data-flame-frame
            aria-label={center_exact(@sum, @unit)}
            data-tip-headline={center_exact(@sum, @unit)}
          >
            {center_text(@sum, @unit)}
          </span>
          <span :if={@caption} class="ix-donut-caption">{@caption}</span>
        </div>
      </div>
      <figcaption class="flex min-w-0 max-w-full flex-col gap-1 text-sm">
        <span :for={arc <- @arcs} class="inline-flex items-center gap-2">
          <span
            :if={!arc.estimated}
            class="inline-block h-2.5 w-2.5 shrink-0 rounded-full"
            style={"background: var(--flame-#{arc.hue}-line)"}
          />
          <span
            :if={arc.estimated}
            class="ix-swatch-est inline-block h-2.5 w-2.5 shrink-0 rounded-full"
            style={"--c: var(--flame-#{arc.hue}-line)"}
          />
          <span
            :if={!arc.estimated}
            class="min-w-0 wrap-anywhere"
            tabindex="0"
            data-flame-frame
            data-tip-headline={"#{arc.label} · #{format(arc.value, @unit)}"}
          >{arc.label}</span>
          <span
            :if={arc.estimated}
            class="min-w-0 wrap-anywhere"
            tabindex="0"
            data-flame-frame
            data-tip-headline={"#{arc.label} · #{format(arc.value, @unit)} · estimated"}
          >{arc.label}</span>
          <IxwayWeb.DashboardMetrics.basis_marker
            :if={arc.estimated}
            kind={:estimated}
            class="badge-xs shrink-0"
          />
          <span class="shrink-0 whitespace-nowrap font-mono tabular-nums text-base-content/70">
            <%= if arc.value == nil do %>
              —
            <% else %>
              {format(arc.value, @unit)} · {Float.round(arc.share * 100, 1)}%
            <% end %>
          </span>
        </span>
      </figcaption>
      <.readout />
    </figure>
    """
  end

  defp donut_rows(rows, max_parts, ordered) do
    {top, rest} =
      rows
      |> Enum.map(
        &%{
          label: &1.label,
          key: Map.get(&1, :key, &1.label),
          value: &1.value && max(number(&1.value), 0),
          drill: Map.get(&1, :drill),
          hue: donut_hue(Map.get(&1, :hue)),
          estimated: Map.get(&1, :estimated) == true
        }
      )
      |> donut_order(ordered)
      |> Enum.split(if(length(rows) <= max_parts, do: max_parts, else: max(max_parts - 1, 1)))

    case Enum.reject(rest, &is_nil(&1.value)) do
      [] ->
        top ++ Enum.filter(rest, &is_nil(&1.value))

      known ->
        top ++
          [
            %{
              label: "other",
              key: "other",
              value: known |> Enum.map(& &1.value) |> Enum.sum(),
              drill: nil,
              hue: other_hue(),
              estimated: Enum.all?(known, & &1.estimated)
            }
          ]
    end
  end

  # The inner and outer edges of an estimated arc, each a run of short
  # dashes over the arc's length at that radius and one gap for the rest of
  # the ring. `start` is where the arc begins, as a fraction of the ring.
  @edge_dash 1.6
  @edge_gap 1.2

  defp arc_edges(share, start) do
    for r <- [32, 48] do
      ring = 2 * :math.pi() * r
      length = share * ring

      %{
        r: r,
        dash: edge_dash(length, ring),
        offset: fmt(-start * ring)
      }
    end
  end

  defp edge_dash(length, ring) when length <= @edge_dash,
    do: "#{fmt(length)} #{fmt(ring - length)}"

  defp edge_dash(length, ring) do
    period = @edge_dash + @edge_gap
    dashes = trunc((length + @edge_gap) / period)
    drawn = dashes * period - @edge_gap

    (List.duplicate("#{@edge_dash} #{@edge_gap}", dashes - 1) ++
       ["#{@edge_dash} #{fmt(ring - drawn + 0.0)}"])
    |> Enum.join(" ")
  end

  defp center_caption(:usd), do: "total"
  defp center_caption(:count), do: "total"
  defp center_caption(:tokens), do: "tokens"
  defp center_caption(_unit), do: nil

  defp donut_order(rows, true), do: rows
  defp donut_order(rows, false), do: Enum.sort_by(rows, &{&1.value != nil, &1.value || 0}, :desc)

  # Only a hue the palette declares: anything else falls back to position.
  defp donut_hue(hue), do: if(hue in palette() or hue == other_hue(), do: hue)

  defp donut_sum(rows) do
    known = for row <- rows, row.value != nil, do: row.value
    if known == [] and rows != [], do: nil, else: Enum.sum(known)
  end

  attr :id, :string, required: true

  attr :rows, :list,
    required: true,
    doc: "[%{bin, from, to, count, drill}], the planner's buckets; `drill` is a href"

  attr :bins, :integer, required: true

  attr :unit, :atom,
    required: true,
    doc:
      "how values read (`format/2`): `:usd`, `:unit_usd`, `:tokens`, `:count`, `:ratio`, `:ms`, `:minutes`, `:bytes`, or `:none` for a chart that is genuinely unitless; never nil"

  attr :label, :string, default: nil, doc: "the chart's accessible name: what it shows"

  @doc "A histogram: one column per bin the planner cut, empty bins drawn empty."
  @spec histogram(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def histogram(assigns) do
    canvas = Drawing.dimensions()
    by_bin = Map.new(assigns.rows, &{&1["bin"], &1})
    max = assigns.rows |> Enum.map(&number(&1["count"])) |> Enum.max(fn -> 0 end)
    max = if max == 0, do: 1, else: max
    pad_left = gutter(Metric.delimit(max))
    plot_w = canvas.width - pad_left - canvas.pad_right
    plot_h = canvas.height - canvas.pad_top - canvas.pad_bottom
    slot = plot_w / max(assigns.bins, 1)

    columns =
      for bin <- 1..max(assigns.bins, 1)//1 do
        row = by_bin[bin]
        count = number(row && row["count"])
        height = count / max * plot_h

        %{
          bin: bin,
          x: fmt(pad_left + (bin - 1) * slot + slot * 0.1),
          y: fmt(canvas.pad_top + plot_h - height),
          width: fmt(slot * 0.8),
          height: fmt(height),
          count: count,
          from: row && row["from"],
          to: row && row["to"],
          drill: row && row["drill"]
        }
      end

    first = List.first(assigns.rows)
    last = List.last(assigns.rows)

    assigns =
      assign(assigns,
        columns: columns,
        width: canvas.width,
        height: canvas.height,
        pad_left: pad_left,
        pad_top: canvas.pad_top,
        plot_h: plot_h,
        plot_w: plot_w,
        max: max,
        low: first && first["from"],
        high: last && last["to"]
      )

    ~H"""
    <figure id={@id} class="w-full ix-chart-scroll" phx-hook="FlameTip">
      <svg
        viewBox={"0 0 #{@width} #{@height}"}
        class="ix-chart w-full h-auto"
        role="group"
        aria-label={@label || "histogram"}
        preserveAspectRatio="none"
      >
        <line
          x1={@pad_left}
          y1={@pad_top + @plot_h}
          x2={@pad_left + @plot_w}
          y2={@pad_top + @plot_h}
          class="ix-baseline"
        />
        <text
          x={@pad_left - 6}
          y={@pad_top + 4}
          text-anchor="end"
        >
          {Metric.delimit(@max)}
        </text>
        <text x={@pad_left} y={@height - 8}>
          {format(@low, @unit)}
        </text>
        <text
          x={@pad_left + @plot_w}
          y={@height - 8}
          text-anchor="end"
        >
          {format(@high, @unit)}
        </text>
        <.mark
          :for={c <- @columns}
          href={c.drill}
          label={
            c.from && "#{format(c.from, @unit)} – #{format(c.to, @unit)} · #{Metric.delimit(c.count)}"
          }
        >
          <rect
            x={c.x}
            y={c.y}
            width={c.width}
            height={c.height}
            style="fill: var(--flame-turn-fill); stroke: var(--flame-turn-line); stroke-width: 0.5"
            data-bin={c.bin}
            data-mark
          >
            <desc :if={c.from}>
              {format(c.from, @unit)} – {format(c.to, @unit)} · {Metric.delimit(c.count)}
            </desc>
          </rect>
        </.mark>
      </svg>
      <.readout />
    </figure>
    """
  end

  attr :id, :string, required: true

  attr :columns, :list,
    required: true,
    doc:
      "the result's measure columns; a column's `label` (`IxwayWeb.QueryColumns.display/1`) names its tile, else its schema name"

  attr :row, :map, required: true

  @doc """
  A single-row result as the shared `IxwayWeb.DashboardMetrics.stat/1`
  tiles, one per measure, each value through the shared formatter for its
  unit: money as `<.money>`, tokens compact with the exact count on hover,
  counts as `<.metric_number>`. The unpriced count the planner puts beside a
  money measure is that tile's `+N` badge (or `UNPRICED`), not a tile of
  its own.
  """
  @spec stat(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def stat(assigns) do
    %{columns: columns, row: row} = assigns

    unpriced =
      for %{coverage: covered, name: name} <- columns, into: %{}, do: {covered, row[name]}

    tiles =
      for column <- columns, not Map.has_key?(column, :coverage) do
        %{
          label: Map.get(column, :label, column.name),
          unit: column.unit,
          value: row[column.name],
          unpriced: Map.get(unpriced, column.name)
        }
      end

    assigns = assign(assigns, :tiles, tiles)

    ~H"""
    <div id={@id} class="ix-stats">
      <IxwayWeb.DashboardMetrics.stat :for={tile <- @tiles} label={tile.label}>
        <.stat_value value={tile.value} unit={tile.unit} unpriced={tile.unpriced} />
      </IxwayWeb.DashboardMetrics.stat>
    </div>
    """
  end

  attr :value, :any, required: true
  attr :unit, :atom, required: true
  attr :unpriced, :any, default: nil

  defp stat_value(%{unit: unit} = assigns) when unit in [:usd, :unit_usd] do
    ~H"""
    <IxwayWeb.DashboardMetrics.money
      amount={@value}
      unit={@unit == :unit_usd}
      unpriced_count={@unpriced}
    />
    """
  end

  defp stat_value(%{unit: :tokens} = assigns) do
    ~H"""
    <IxwayWeb.DashboardMetrics.token_count count={@value} compact />
    """
  end

  defp stat_value(%{unit: :count, value: value} = assigns) when not is_nil(value) do
    ~H"""
    <IxwayWeb.DashboardMetrics.metric_number value={@value} />
    """
  end

  defp stat_value(assigns) do
    ~H"""
    {format(@value, @unit)}
    """
  end

  attr :id, :string, required: true
  attr :columns, :list, required: true
  attr :rows, :list, required: true
  attr :drill, :any, default: nil, doc: "row -> href | nil"

  @doc """
  A query result's tabular view, using the shared Masu table and its typed
  raw values. A column's `label` (`IxwayWeb.QueryColumns.display/1`) is its
  header; its schema `name` stays the sort field.
  """
  @spec table(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def table(assigns) do
    drill = assigns.drill

    assigns =
      assign(assigns,
        table_rows:
          Enum.map(Enum.with_index(assigns.rows), fn {row, index} -> %{row: row, index: index} end),
        row_drill: drill && fn item -> drill.(item.row) end
      )

    ~H"""
    <.live_component
      module={IxwayWeb.DataTable}
      id={@id}
      rows={@table_rows}
      row_id={& &1.index}
      row_drill={@row_drill}
      label="Query results"
    >
      <:col
        :let={item}
        :for={column <- @columns}
        field={column.name}
        sort={fn item -> IxwayWeb.DataTable.query_value(item.row[column.name], column.type) end}
        label={Map.get(column, :label, column.name)}
        align={if column.kind == :measure, do: "right"}
        class={cell_class(column)}
      >
        <span title={column.type == :prose && item.row[column.name]}>
          {cell(item.row[column.name], column)}
        </span>
      </:col>
    </.live_component>
    """
  end

  attr :id, :string, required: true

  attr :series, :list,
    required: true,
    doc:
      "[%{key, points: [{x, value} | {x, value, drill}], estimated}]; x is one of `x`. A nil value draws no mark. `drill` is a href. `estimated: true` draws the series as an estimate"

  attr :x, :list, required: true, doc: "the ordered bucket keys (iso times or labels)"
  attr :mode, :atom, default: :bars, values: [:bars, :area]

  attr :muted, :string,
    default: nil,
    doc: "the series drawn in the muted tone, still in the stack"

  attr :unit, :atom,
    required: true,
    doc:
      "how values read (`format/2`): `:usd`, `:unit_usd`, `:tokens`, `:count`, `:ratio`, `:ms`, `:minutes`, `:bytes`, or `:none` for a chart that is genuinely unitless; never nil"

  attr :label, :string, default: nil, doc: "the chart's accessible name: what it shows"

  attr :colors, :map,
    default: nil,
    doc:
      "the view's colours, `%{key => hue}` from `IxwayWeb.Breakdown.colors/2`: a key it names keeps that hue, any other key takes the \"other\" hue. Without it, hues follow rank"

  @doc """
  Stacked bars or a stacked area over time, for series that sum to a total.

  Raises for a `unit` that is a ratio or a latency: a stack of those has no
  total (R2 — never stack a ratio or a percentile).

  A series with `estimated: true` is drawn as an estimate: a faint tint with
  a dashed outline, never the solid fill of recorded spend, and its legend
  entry carries the `estimated` marker. Stack estimates above the recorded
  series, so the recorded total still reads from the axis.
  """
  @spec stacked(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def stacked(assigns), do: TimeSeries.stacked(assigns)

  attr :id, :string, required: true
  attr :points, :list, required: true, doc: "[number | nil]; a nil breaks the line"

  attr :unit, :atom,
    required: true,
    doc:
      "how values read (`format/2`): `:usd`, `:unit_usd`, `:tokens`, `:count`, `:ratio`, `:ms`, `:minutes`, `:bytes`, or `:none` for a chart that is genuinely unitless; never nil"

  attr :label, :string, default: nil, doc: "the sparkline's accessible name: what it shows"
  attr :last, :boolean, default: false, doc: "print the last value beside the line"
  attr :drill, :string, default: nil, doc: "a href"

  @doc "A small line for a table cell or a small multiple: no axes, one `<desc>`."
  @spec spark(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def spark(assigns) do
    known = for {v, i} <- Enum.with_index(assigns.points), v != nil, do: {i, number(v), v}
    values = Enum.map(known, &elem(&1, 1))
    {lo, hi} = {Enum.min(values, fn -> 0 end), Enum.max(values, fn -> 0 end)}
    range = if hi == lo, do: 1, else: hi - lo
    span = max(length(assigns.points) - 1, 1)

    place = fn {i, v, _raw} ->
      {2 + i * 76 / span, if(hi == lo, do: 10.0, else: 18 - (v - lo) / range * 16)}
    end

    paths =
      assigns.points
      |> Enum.with_index()
      |> Enum.chunk_by(fn {v, _} -> v == nil end)
      |> Enum.reject(fn run -> run |> hd() |> elem(0) |> is_nil() end)
      |> Enum.map(fn run ->
        Enum.map_join(run, " ", fn {v, i} ->
          {x, y} = place.({i, number(v), v})
          "#{fmt(x)},#{fmt(y)}"
        end)
      end)

    last = List.last(known)

    assigns =
      assign(assigns,
        paths: paths,
        dot: last && place.(last),
        last_value: last && format(elem(last, 2), assigns.unit)
      )

    ~H"""
    <span id={@id} class="ix-spark" phx-hook="FlameTip">
      <svg viewBox="0 0 80 20" class="ix-spark-svg" role="group" aria-label={@label || "trend"}>
        <.mark href={@drill} label={"#{@label || "trend"} · #{@last_value || "—"}"}>
          <polyline :for={p <- @paths} points={p} fill="none" stroke-width="1.5" data-mark>
            <desc>{@label || "trend"} · {@last_value || "—"}</desc>
          </polyline>
          <circle :if={@dot} cx={fmt(elem(@dot, 0))} cy={fmt(elem(@dot, 1))} r="2" data-last />
        </.mark>
      </svg>
      <span :if={@last} class="ix-spark-last">{@last_value || "—"}</span>
      <.readout />
    </span>
    """
  end

  attr :id, :string, required: true

  attr :value, :any,
    required: true,
    doc:
      "what is used so far, in `unit`: an integer, float or Decimal. nil is unknown and reads `—`, never 0. For `unit={:percent}` it is the percent used (82.4)"

  attr :limit, :any,
    default: nil,
    doc:
      "the limit in `unit`: nil means none is set (\"No limit\"), `:unknown` means one exists but its size is not known (`—`). Ignored for `unit={:percent}` (always 100)"

  attr :unit, :atom,
    required: true,
    values: [:none, :usd, :tokens, :count, :ms, :percent, :ratio],
    doc:
      "how `value` and `limit` read: money, tokens and counts grouped, `:ms` as duration text, `:none` as the bare number. `:percent` and `:ratio` are a quota known only as a share used: the text is `82.4% used` alone"

  attr :label, :string,
    default: nil,
    doc: "an optional name before the reading (\"Weekly budget\")"

  attr :soft, :boolean,
    default: false,
    doc: "the limit does not stop traffic: the text ends `· soft`"

  attr :size, :atom,
    default: :regular,
    values: [:regular, :compact],
    doc: "`:compact` for a table cell: no minimum width, tighter spacing"

  attr :target, :any, default: nil, doc: "an optional baseline marker, in the same unit"
  attr :drill, :string, default: nil, doc: "a href"

  attr :share, :boolean,
    default: false,
    doc:
      "a part of a whole, not a limit: `limit` is the whole, the text reads `3 of 4 · 75.0% priced` (the word from `of`) and it never warns"

  attr :of, :string, default: nil, doc: "with `share`, the word after the percent (\"priced\")"

  @doc """
  A limit drawn as used of limit, the one form for budgets, quotas, rate
  limits and capacity: `$412.00 of $500.00 · 82.4% used`, one decimal. It
  warns (`is-warn`) at 80% and reads over (`is-over`, with a limit tick) at
  100%; there are no other thresholds. A `soft` limit, one that does not
  stop traffic, ends `· soft`. The fill is capped at the track; the text
  stays true (`$560.00 of $500.00 · 112.0% used`).

    * unknown used: `— of $500.00 · —`, no fill
    * no limit set (`limit={nil}`): `$12.00 · No limit`, no fill
    * limit of unknown size (`limit={:unknown}`): `$12.00 of — · —`, no fill
    * zero limit: `$3.00 of $0.00 · —`, over when anything is used
    * a quota known only as a percent (`unit={:percent}` or `:ratio`):
      `82.4% used`

  With `share` the meter is a part of a whole: `3 of 4 · 75.0% priced`.
  A `target` makes it a bullet with a baseline tick.
  """
  @spec meter(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def meter(assigns) do
    value = known(assigns.value)
    {limit, limit_state} = meter_limit(assigns.limit, assigns.unit)
    tone = meter_tone(assigns.share, value, limit, limit_state)
    reading = meter_reading(assigns.value, assigns.limit, limit_state, assigns.unit)
    status = meter_status(assigns.share, value, limit, limit_state, assigns.of)
    soft = assigns.soft and limit_state != :none and not assigns.share

    assigns
    |> assign(
      reading: reading,
      status: status,
      tone: tone,
      soft: soft,
      over: tone == "is-over",
      aria_max: if(limit_state == :known, do: limit),
      aria_now: value,
      aria: meter_aria(assigns.label, [reading, status], soft, tone)
    )
    |> assign(meter_marks(value, limit, limit_state, known(assigns.target)))
    |> render_meter()
  end

  defp render_meter(assigns) do
    ~H"""
    <div
      id={@id}
      class={["ix-meter", @tone, @size == :compact && "is-compact", @soft && "is-soft"]}
      phx-hook="FlameTip"
    >
      <.mark href={@drill} label={@aria}>
        <div
          class="ix-meter-track ix-meter-bullet"
          role="meter"
          aria-label={@aria}
          aria-valuemin="0"
          aria-valuemax={@aria_max}
          aria-valuenow={@aria_now}
        >
          <i :if={@fill} style={"width: #{@fill}%"} data-fill></i>
          <b :if={@over} class="ix-meter-mark" style={"left: #{@limit_pos}%"} title="Limit"></b>
          <b
            :if={@target_pos}
            class="ix-meter-mark ix-meter-target"
            style={"left: #{@target_pos}%"}
            title={"Baseline #{format(@target, @unit)}"}
            data-target
          ></b>
        </div>
      </.mark>
      <div class="ix-meter-text">
        <span :if={@label} data-label>{@label}</span>
        <span data-reading>
          <span :if={@reading}>{@reading} · </span><b data-status>{@status}</b><span
            :if={@soft}
            class="ix-meter-soft"
            title="Soft limit: it does not stop traffic"
            data-soft
          > · soft</span>
        </span>
      </div>
      <.readout />
    </div>
    """
  end

  attr :id, :string, required: true
  attr :baseline, :map, required: true, doc: "%{label, value}: the opening total"

  attr :steps, :list,
    required: true,
    doc:
      "[%{label, value, drill}], signed: a negative value is a drop. A nil value draws no bar and is left out of the result"

  attr :result, :string, default: "Result", doc: "the closing bar's label"

  attr :unit, :atom,
    required: true,
    doc:
      "how values read (`format/2`): `:usd`, `:unit_usd`, `:tokens`, `:count`, `:ratio`, `:ms`, `:minutes`, `:bytes`, or `:none` for a chart that is genuinely unitless; never nil"

  attr :label, :string, default: nil, doc: "the chart's accessible name: what it shows"

  @doc """
  A baseline waterfall: a baseline, signed steps and the result they arrive
  at ("actual vs counterfactual" on Savings and Reconcile). Every bar carries
  its value; a drop hangs from the running total.

  Not `IxwayWeb.Waterfall`, which is one session's requests on the wall clock.
  """
  @spec baseline_waterfall(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def baseline_waterfall(assigns) do
    canvas = Drawing.dimensions()
    base = assigns.baseline.value

    {steps, close} =
      Enum.map_reduce(assigns.steps, number(base), fn s, running ->
        case s.value do
          nil ->
            {%{kind: :step, label: s.label, value: nil, from: running, to: running, drill: nil},
             running}

          v ->
            to = running + number(v)

            {%{
               kind: :step,
               label: s.label,
               value: v,
               from: running,
               to: to,
               drill: Map.get(s, :drill)
             }, to}
        end
      end)

    bars =
      [
        %{
          kind: :total,
          label: assigns.baseline.label,
          value: base,
          from: 0,
          to: number(base),
          drill: Map.get(assigns.baseline, :drill)
        }
      ] ++
        steps ++
        [%{kind: :total, label: assigns.result, value: close, from: 0, to: close, drill: nil}]

    levels = Enum.flat_map(bars, &[&1.from, &1.to])
    lo = Enum.min([0 | levels])
    hi = Enum.max([0 | levels])
    range = if hi == lo, do: 1, else: hi - lo
    top = 22
    plot_w = canvas.width - canvas.pad_left - canvas.pad_right
    plot_h = canvas.height - top - canvas.pad_bottom
    slot = plot_w / length(bars)
    y = fn v -> top + plot_h - (v - lo) / range * plot_h end
    chars = max(round(slot / 7.5), 4)

    bars =
      bars
      |> Enum.with_index()
      |> Enum.map(fn {b, i} ->
        Map.merge(b, %{
          kind: bar_kind(b),
          i: i,
          x: fmt(canvas.pad_left + i * slot + slot * 0.2),
          w: fmt(slot * 0.6),
          cx: fmt(canvas.pad_left + (i + 0.5) * slot),
          y: fmt(y.(max(b.from, b.to))),
          h: fmt(abs(y.(b.from) - y.(b.to))),
          level: fmt(y.(b.to)),
          short: short_label(b.label, chars),
          text: bar_text(b, assigns.unit)
        })
      end)

    assigns =
      assign(assigns,
        bars: bars,
        width: canvas.width,
        height: canvas.height,
        pad_left: canvas.pad_left,
        plot_w: plot_w,
        zero: fmt(y.(0)),
        slot: slot
      )

    ~H"""
    <figure id={@id} class="w-full ix-chart-scroll" phx-hook="FlameTip">
      <svg
        viewBox={"0 0 #{@width} #{@height}"}
        class="ix-chart w-full h-auto"
        role="group"
        aria-label={@label || "waterfall"}
        preserveAspectRatio="none"
      >
        <line
          x1={@pad_left}
          y1={@zero}
          x2={@pad_left + @plot_w}
          y2={@zero}
          class="ix-baseline"
        />
        <%= for b <- @bars do %>
          <.mark :if={b.value != nil} href={b.drill} label={"#{b.label} · #{b.text}"}>
            <rect
              x={b.x}
              y={b.y}
              width={b.w}
              height={b.h}
              style={waterfall_style(b.kind)}
              data-mark
              data-kind={b.kind}
            >
              <desc>{b.label} · {b.text}</desc>
            </rect>
          </.mark>
          <text x={b.cx} y={fmt(number(b.y) - 4)} text-anchor="middle" data-value>{b.text}</text>
          <text x={b.cx} y={@height - 8} text-anchor="middle">{b.short}</text>
        <% end %>
      </svg>
      <.readout />
    </figure>
    """
  end

  defp short_label(label, chars) do
    label = to_string(label || "—")

    if String.length(label) > chars,
      do: String.slice(label, 0, max(chars - 1, 1)) <> "…",
      else: label
  end

  defp bar_kind(%{kind: :total}), do: :total
  defp bar_kind(%{to: to, from: from}) when to < from, do: :drop
  defp bar_kind(_step), do: :rise

  defp known(nil), do: nil
  defp known(v), do: number(v)

  # The limit and whether it is set, unknown or known. A percent-only quota
  # is a share of 100; a ratio, of 1 unless the caller says otherwise.
  defp meter_limit(_limit, :percent), do: {100, :known}
  defp meter_limit(nil, :ratio), do: {1, :known}
  defp meter_limit(nil, _unit), do: {nil, :none}
  defp meter_limit(:unknown, _unit), do: {nil, :unknown}
  defp meter_limit(limit, _unit), do: {known(limit), :known}

  defp meter_tone(true, _value, _limit, _state), do: nil
  defp meter_tone(_share, nil, _limit, _state), do: nil
  defp meter_tone(_share, _value, _limit, state) when state != :known, do: nil
  defp meter_tone(_share, value, limit, _state) when limit <= 0 and value > 0, do: "is-over"
  defp meter_tone(_share, _value, limit, _state) when limit <= 0, do: nil

  defp meter_tone(_share, value, limit, _state) do
    cond do
      value >= limit -> "is-over"
      value * 100 >= limit * 80 -> "is-warn"
      true -> nil
    end
  end

  defp meter_status(_share, nil, _limit, _state, _of), do: "—"
  defp meter_status(false, _value, _limit, :none, _of), do: "No limit"
  defp meter_status(_share, _value, _limit, :unknown, _of), do: "—"

  defp meter_status(share, value, limit, :known, of) do
    case IxwayWeb.DashboardMetrics.percent_of(value, limit) do
      "—" -> "—"
      pct when share -> Enum.join(Enum.reject([pct, of], &is_nil/1), " ")
      pct -> pct <> " used"
    end
  end

  defp meter_status(true, _value, _limit, _state, _of), do: "—"

  # `used of limit`, each through the shared formatter; a percent-only quota
  # has no reading beside its percent.
  defp meter_reading(_value, _limit, _state, unit) when unit in [:percent, :ratio], do: nil
  defp meter_reading(value, _limit, :none, unit), do: format(value, unit)
  defp meter_reading(value, _limit, :unknown, unit), do: format(value, unit) <> " of —"

  defp meter_reading(value, limit, :known, unit),
    do: format(value, unit) <> " of " <> format(limit, unit)

  # The track: a fill only when there is a limit (or a baseline) to measure
  # it against, capped at the track; the scale grows to hold an overrun.
  defp meter_marks(value, limit, limit_state, target) do
    scale = Enum.max([limit || 0, value || 0, target || 0, 1.0e-9])
    fill? = value != nil and (limit_state == :known or target != nil)

    [
      fill: fill? && fmt(min(value / scale * 100, 100.0)),
      target_pos: target && fmt(target / scale * 100),
      limit_pos: limit && fmt(limit / scale * 100)
    ]
  end

  defp meter_aria(label, parts, soft, tone) do
    text = parts |> Enum.reject(&is_nil/1) |> Enum.join(" · ")
    "#{label || "Usage"}: #{text}#{if soft, do: " · soft"}#{tone_words(tone)}"
  end

  defp tone_words("is-over"), do: " · over limit"
  defp tone_words("is-warn"), do: " · near limit"
  defp tone_words(_tone), do: ""

  defp waterfall_style(:total),
    do: "fill: var(--flame-agent-fill); stroke: var(--flame-agent-line); stroke-width: 0.5"

  defp waterfall_style(:drop),
    do: "fill: var(--flame-turn-fill); stroke: var(--flame-turn-line); stroke-width: 0.5"

  defp waterfall_style(:rise),
    do: "fill: var(--flame-block-fill); stroke: var(--flame-block-line); stroke-width: 0.5"

  defp bar_text(%{value: nil}, _unit), do: "—"
  defp bar_text(%{kind: :total, value: v}, unit), do: format(v, unit)

  defp bar_text(%{value: v}, unit) do
    n = number(v)
    if n < 0, do: "−" <> format(abs(n), unit), else: "+" <> format(n, unit)
  end

  @doc """
  The sum of two token counts, as given: `input + output`, a missing side
  read as nothing, and both nil is nil, never 0. It does not know what
  `input` contains — the provider's raw `input_tokens` excludes cache reads
  and writes under Anthropic's accounting and includes them under OpenAI's,
  so pass Input (`total_input_tokens`) through `input_output_total/2`
  instead when the figure is meant to be every token.
  """
  @spec token_total(input :: term(), output :: term()) :: non_neg_integer() | nil
  def token_total(nil, nil), do: nil
  def token_total(input, output), do: token_int(input) + token_int(output)

  @doc """
  A row's tokens for a `tokens`-measured chart: **Input** (total input —
  uncached input plus cache reads plus cache writes) plus output. Nil while
  Input is unknown, because output alone is not the row's tokens.
  """
  @spec input_output_total(total_input :: term(), output :: term()) :: non_neg_integer() | nil
  def input_output_total(nil, _output), do: nil
  def input_output_total(total_input, output), do: token_total(total_input, output)

  defp token_int(nil), do: 0
  defp token_int(%Decimal{} = d), do: d |> Decimal.round() |> Decimal.to_integer()
  defp token_int(n) when is_integer(n), do: n
  defp token_int(n) when is_float(n), do: round(n)

  # A token or count total is eight digits wide inside a ring that holds six:
  # the centre reads compact (12.47M, 1.23k) with the exact figure on hover, as
  # a tile does. Every legend row and mark still carries its exact value.
  defp center_text(sum, unit) when unit in [:tokens, :count], do: Metric.display(sum, :count).text
  defp center_text(sum, unit), do: format(sum, unit)

  defp center_exact(sum, unit) when unit in [:tokens, :count],
    do: Metric.display(sum, :count).exact

  defp center_exact(_sum, _unit), do: nil

  @doc """
  The classes of a query result's cell, shared by every table of query rows
  (`table/1`, Ask's answer table): a measure is a right-aligned number
  (`is-num`), prose is truncated.
  """
  @spec cell_class(column :: map()) :: list()
  def cell_class(column),
    do: [column.kind == :measure && "is-num", column.type == :prose && "max-w-md truncate"]

  @doc """
  One value of a query result as its column reads: a timestamp in the
  reader's zone, a stored enum value by its `IxwayWeb.Terms` label (the
  column's `axis` when `IxwayWeb.QueryColumns.display/1` named one), a
  boolean as Yes / No, and everything else through `format/2`.
  """
  @spec cell(value :: term(), column :: map()) :: Phoenix.HTML.safe() | String.t()
  def cell(value, %{type: :timestamp} = column) when is_binary(value) do
    case IxwayWeb.DataTable.query_value(value, :timestamp) do
      %DateTime{} = at -> IxwayWeb.TimeText.display(at, :second)
      _other -> format(value, column.unit)
    end
  end

  def cell(value, %{type: :enum} = column) when is_binary(value),
    do: IxwayWeb.Terms.label(Map.get(column, :axis), value)

  def cell(true, %{type: :boolean}), do: "Yes"
  def cell(false, %{type: :boolean}), do: "No"
  def cell(value, column), do: format(value, column.unit)

  @doc """
  A value as its unit reads: money as `IxwayWeb.Metric.money/1` (`$1,234.50`,
  `<$0.01`, `−$12.30`), tokens and counts as `IxwayWeb.Metric.delimit/1`
  (grouped whole numbers from an integer, float or `Decimal`), a ratio as
  `IxwayWeb.DashboardMetrics.percent/1` (`63.4%`), a latency as
  `IxwayWeb.DurationText`, a size as `IxwayWeb.Metric.bytes/1`. `nil` is an
  em dash.
  """
  @spec format(value :: term(), unit :: atom() | nil) :: String.t()
  defdelegate format(value, unit), to: Drawing

  @doc """
  The categorical hues a chart assigns by position, in order. A view that
  wants one colour per entity across several panels assigns from this list
  once and passes each row's `hue`.
  """
  @spec palette() :: [String.t()]
  defdelegate palette(), to: Drawing

  @doc "The hue reserved for a remainder (\"other\")."
  @spec other_hue() :: String.t()
  defdelegate other_hue(), to: Drawing

  @doc "Converts a chart value to a number for plotting, returning zero for a missing or nonnumeric string."
  @spec number(value :: term()) :: number()
  defdelegate number(value), to: Drawing

  @doc "Computes a left margin wide enough for the given axis label."
  @spec gutter(label :: String.t()) :: pos_integer()
  defdelegate gutter(label), to: Drawing
end
