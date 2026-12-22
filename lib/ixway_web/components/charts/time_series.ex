defmodule IxwayWeb.Charts.TimeSeries do
  @moduledoc "Line and stacked charts sharing time buckets, ticks and axis layout."

  use Phoenix.Component

  import IxwayWeb.Charts.Drawing,
    only: [
      mark: 1,
      readout: 1,
      view_hue: 3,
      estimated_style: 1,
      fmt: 1,
      format: 2,
      number: 1,
      gutter: 1
    ]

  alias IxwayWeb.Charts.Drawing
  alias IxwayWeb.Metric

  @doc "Plots a time series with gaps, drillable points and date-aware labels."
  @spec line(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def line(assigns) do
    canvas = Drawing.dimensions()
    # Published Fude 0.8's time axis labels midnight buckets only as a time
    # of day, and isolated points around gaps are not visible. Preserve
    # Ixway's date labels and explicit missing-bucket marks for time series.

    points = Enum.flat_map(assigns.series, & &1.points)
    times = points |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort()
    max = points |> Enum.map(&number(elem(&1, 1))) |> Enum.max(fn -> 0 end)
    max = axis_ceiling(max, assigns.unit)
    pad_left = axis_gutter(max, assigns.unit)

    index = times |> Enum.with_index() |> Map.new()
    span = max(map_size(index) - 1, 1)
    plot_h = canvas.height - canvas.pad_top - canvas.pad_bottom

    x = fn time -> Map.fetch!(index, time) / span end
    y = fn value -> canvas.pad_top + plot_h - number(value) / max * plot_h end

    series =
      assigns.series
      |> Enum.with_index()
      |> Enum.map(fn {s, i} ->
        sorted = Enum.sort_by(s.points, &elem(&1, 0))

        # A nil value is absence, not zero: it ends the line and draws no mark.
        paths = line_paths(sorted, &(canvas.width * x.(&1)), y)

        %{
          key: s.key || "—",
          hue: view_hue(assigns.colors, s.key, i),
          paths: paths,
          points: Enum.reject(s.points, &(elem(&1, 1) == nil)),
          x: x,
          y: y
        }
      end)

    assigns =
      assign(assigns,
        plotted: series,
        pad_left: pad_left,
        pad_top: canvas.pad_top,
        plot_h: plot_h,
        ticks: axis_ticks(max, assigns.unit, plot_h),
        time_ticks: time_ticks(times, :line)
      )

    ~H"""
    <figure id={@id} class="ix-time-chart w-full min-w-0" phx-hook="FlameTip">
      <.time_plot
        label={@label || "timeseries"}
        ticks={@ticks}
        time_ticks={@time_ticks}
        pad_left={@pad_left}
        nearest
      >
        <:paths>
          <%= for s <- @plotted do %>
            <polyline
              :for={path <- s.paths}
              points={path}
              fill="none"
              stroke-width="1.5"
              vector-effect="non-scaling-stroke"
              style={"stroke: var(--flame-#{s.hue}-line)"}
              data-series={s.key}
            />
          <% end %>
        </:paths>
        <%= for s <- @plotted do %>
          <%= for p <- s.points do %>
            <.mark
              href={drill_of(p)}
              label={"#{s.key} · #{elem(p, 0)} · #{format(elem(p, 1), @unit)}"}
            >
              <circle
                cx={svg_position(s.x.(elem(p, 0)))}
                cy={fmt(s.y.(elem(p, 1)))}
                r="8"
                class="ix-chart-point-hit"
                aria-hidden="true"
              />
              <circle
                cx={svg_position(s.x.(elem(p, 0)))}
                cy={fmt(s.y.(elem(p, 1)))}
                r="2"
                style={"fill: var(--flame-#{s.hue}-line)"}
                data-mark
              >
                <desc>{s.key} · {elem(p, 0)} · {format(elem(p, 1), @unit)}</desc>
              </circle>
            </.mark>
          <% end %>
        <% end %>
        <a data-chart-nearest-link tabindex="-1">
          <rect
            x="0"
            y={@pad_top}
            width="100%"
            height={@plot_h}
            fill="transparent"
            pointer-events="all"
          />
        </a>
      </.time_plot>
      <figcaption class="mt-1 flex flex-wrap gap-x-4 gap-y-1 text-xs text-base-content/70">
        <span :for={s <- @plotted} class="inline-flex max-w-full items-center gap-1.5 wrap-anywhere">
          <span
            class="inline-block h-2 w-2 shrink-0 rounded-full"
            style={"background: var(--flame-#{s.hue}-line)"}
          />
          {s.key}
        </span>
      </figcaption>
      <.readout />
    </figure>
    """
  end

  @doc "Stacks additive series over the same time axis and rejects non-additive units."
  @spec stacked(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def stacked(%{unit: unit}) when unit in [:ratio, :ms, :minutes],
    do: raise(ArgumentError, "a #{inspect(unit)} series does not sum; do not stack it")

  def stacked(assigns) do
    canvas = Drawing.dimensions()
    xs = assigns.x
    n = max(length(xs), 1)
    plot_h = canvas.height - canvas.pad_top - canvas.pad_bottom

    {listed, _} =
      Enum.map_reduce(assigns.series, 0, fn s, hue_i ->
        muted? = s.key == assigns.muted

        lookup =
          Map.new(s.points, fn
            {x, v} -> {x, {v, nil}}
            {x, v, href} -> {x, {v, href}}
          end)

        {%{
           key: s.key || "—",
           muted: muted?,
           hue: view_hue(assigns.colors, s.key, hue_i),
           lookup: lookup,
           estimated: Map.get(s, :estimated) == true
         }, if(muted?, do: hue_i, else: hue_i + 1)}
      end)

    buckets =
      for {x, i} <- Enum.with_index(xs) do
        {segments, _} =
          Enum.map_reduce(listed, 0, fn s, lo ->
            {v, href} = Map.get(s.lookup, x, {nil, nil})
            hi = lo + number(v)

            {%{series: s, x: x, i: i, value: v, drill: href, lo: lo, hi: hi}, hi}
          end)

        segments
      end

    max = buckets |> Enum.map(&(List.last(&1) || %{hi: 0}).hi) |> Enum.max(fn -> 0 end)
    max = axis_ceiling(max, assigns.unit)
    pad_left = axis_gutter(max, assigns.unit)
    slot = 1 / n

    y = fn v -> canvas.pad_top + plot_h - v / max * plot_h end

    marks =
      for segments <- buckets, seg <- segments, seg.value != nil do
        Map.merge(seg, %{
          bx: svg_position((seg.i + 0.15) * slot),
          bw: svg_position(slot * 0.7),
          by: fmt(y.(seg.hi)),
          bh: fmt((seg.hi - seg.lo) / max * plot_h)
        })
      end

    areas =
      for {s, si} <- Enum.with_index(listed) do
        seg_at = fn bucket -> Enum.at(bucket, si) end
        cx = fn seg -> (seg.i + 0.5) * slot * canvas.width end

        upper = Enum.map(buckets, &seg_at.(&1))

        points =
          Enum.map(upper, &"#{fmt(cx.(&1))},#{fmt(y.(&1.hi))}") ++
            (upper |> Enum.reverse() |> Enum.map(&"#{fmt(cx.(&1))},#{fmt(y.(&1.lo))}"))

        %{series: s, points: Enum.join(points, " ")}
      end

    assigns =
      assign(assigns,
        listed: listed,
        marks: marks,
        areas: areas,
        pad_left: pad_left,
        ticks: axis_ticks(max, assigns.unit, plot_h),
        time_ticks: time_ticks(xs, :bars)
      )

    ~H"""
    <figure id={@id} class="ix-time-chart w-full min-w-0" phx-hook="FlameTip">
      <.time_plot
        label={@label || "stacked #{@mode}"}
        ticks={@ticks}
        time_ticks={@time_ticks}
        pad_left={@pad_left}
        mode={@mode}
      >
        <:paths>
          <polygon
            :for={a <- if(@mode == :area, do: @areas, else: [])}
            points={a.points}
            fill-opacity="0.85"
            style={stack_style(a.series)}
            data-area={a.series.key}
          />
        </:paths>
        <%= for m <- @marks do %>
          <.mark
            href={m.drill}
            label={
              "#{m.series.key} · #{m.x} · #{format(m.value, @unit)}#{if m.series.estimated, do: " · estimated"}"
            }
          >
            <rect
              x={m.bx}
              y={m.by}
              width={m.bw}
              height={m.bh}
              fill={if @mode == :area, do: "transparent"}
              style={if @mode == :bars, do: stack_style(m.series)}
              data-mark
              data-estimated={m.series.estimated}
              data-series={m.series.key}
              data-bucket={m.x}
            >
              <desc>
                {m.series.key} · {m.x} · {format(m.value, @unit)}{if m.series.estimated,
                  do: " · estimated"}
              </desc>
            </rect>
          </.mark>
        <% end %>
      </.time_plot>
      <figcaption class="mt-1 flex flex-wrap gap-x-4 gap-y-1 text-xs text-base-content/70">
        <span :for={s <- @listed} class="inline-flex max-w-full items-center gap-1.5 wrap-anywhere">
          <span
            :if={!s.estimated}
            class="inline-block h-2 w-2 shrink-0 rounded-full"
            style={
              if s.muted,
                do: "background: var(--base-300)",
                else: "background: var(--flame-#{s.hue}-line)"
            }
          />
          <span
            :if={s.estimated}
            class="ix-swatch-est inline-block h-2 w-2 shrink-0 rounded-full"
            style={"--c: var(--flame-#{s.hue}-line)"}
          />
          {s.key}
          <IxwayWeb.DashboardMetrics.basis_marker
            :if={s.estimated}
            kind={:estimated}
            class="badge-xs"
          />
        </span>
      </figcaption>
      <.readout />
    </figure>
    """
  end

  attr :ticks, :list, required: true
  attr :time_ticks, :list, required: true
  attr :pad_left, :integer, required: true
  attr :label, :string, required: true
  attr :nearest, :boolean, default: false
  attr :mode, :atom, default: nil
  slot :paths, required: true
  slot :inner_block, required: true

  # Polylines and polygons need a viewBox for their numeric point lists.
  # Position labels and interactive marks by percentage to keep text and dots full size.
  defp time_plot(assigns) do
    canvas = Drawing.dimensions()

    assigns =
      assign(assigns,
        width: canvas.width,
        height: canvas.height,
        top: canvas.pad_top,
        right: canvas.pad_right,
        bottom: canvas.height - canvas.pad_bottom,
        plot_width: "calc(100% - #{assigns.pad_left + canvas.pad_right}px)"
      )

    ~H"""
    <svg
      class="ix-chart block w-full"
      height={@bottom + 6}
      role="group"
      aria-label={@label}
      data-chart-nearest={@nearest}
      data-mode={@mode}
    >
      <g aria-hidden="true">
        <line x1={@pad_left} x2={@pad_left} y1={@top} y2={@bottom} class="ix-gridline" />
        <text :for={tick <- @ticks} x={@pad_left - 6} y={tick.y + 4} text-anchor="end" data-axis-value>
          {tick.label}
        </text>
      </g>
      <svg x={@pad_left} width={@plot_width} height="100%" overflow="visible">
        <g aria-hidden="true">
          <line x1="0" x2="100%" y1={@bottom} y2={@bottom} class="ix-baseline" />
          <line
            :for={tick <- @ticks}
            :if={tick.value > 0}
            x1="0"
            x2="100%"
            y1={tick.y}
            y2={tick.y}
            class="ix-gridline"
            data-axis-grid
          />
        </g>
        <svg
          width="100%"
          height={@height}
          viewBox={"0 0 #{@width} #{@height}"}
          preserveAspectRatio="none"
          overflow="visible"
        >
          {render_slot(@paths)}
        </svg>
        {render_slot(@inner_block)}
      </svg>
    </svg>
    <div
      class="ix-time-axis font-mono text-xs tabular-nums"
      style={"--plot-left: #{@pad_left}px; --plot-right: #{@right}px"}
      data-long-labels={Enum.any?(@time_ticks, &(String.length(&1.label) > 8))}
      aria-hidden="true"
    >
      <span
        :for={tick <- @time_ticks}
        data-axis-time
        data-anchor={tick.anchor}
        style={"--tick-x: #{tick.x}"}
      >{tick.label}</span>
    </div>
    """
  end

  # Rounded divisions make neighboring charts readable without rounding the
  # evidence: exact values remain on each mark and in the accessible table.
  defp axis_ceiling(value, unit) do
    value = if value <= 0, do: 1, else: value
    raw = value / 4
    magnitude = :math.pow(10, Float.floor(:math.log10(raw)))
    step = Enum.find([1, 2, 2.5, 5, 10], &(&1 * magnitude >= raw)) * magnitude
    step = if unit in [:count, :tokens], do: max(ceil(step), 1), else: step
    if unit in [:count, :tokens] and value < 4, do: ceil(value), else: 4 * step
  end

  defp axis_ticks(maximum, unit, height) do
    canvas = Drawing.dimensions()
    divisions = if unit in [:count, :tokens], do: min(4, trunc(maximum)), else: 4

    for i <- 0..divisions do
      value = maximum * i / divisions
      value = if unit in [:count, :tokens], do: round(value), else: value

      %{
        value: value,
        y: canvas.pad_top + height - value / maximum * height,
        label: axis_label(value, unit)
      }
    end
  end

  defp axis_gutter(maximum, unit),
    do: maximum |> axis_ticks(unit, 0) |> Enum.map(&gutter(&1.label)) |> Enum.max()

  defp axis_label(value, :usd) when value == trunc(value) and value < 0,
    do: "−$" <> Metric.delimit(round(-value))

  defp axis_label(value, :usd) when value == trunc(value),
    do: "$" <> Metric.delimit(round(value))

  # Sub-cent tick divisions must stay distinct; the ordinary money formatter
  # intentionally uses "<$0.01" for tiny individual amounts.
  defp axis_label(value, :usd) when value > 0 and value < 1 do
    rounded = value |> Decimal.from_float() |> Decimal.round(10) |> Decimal.normalize()

    label =
      if Decimal.equal?(rounded, 0),
        do: to_string(value),
        else: Decimal.to_string(rounded, :normal)

    "$" <> label
  end

  defp axis_label(value, :usd), do: format(value, :usd)
  defp axis_label(value, :unit_usd), do: format(value, :unit_usd)
  defp axis_label(value, unit) when unit in [:count, :tokens], do: Metric.delimit(round(value))
  defp axis_label(value, unit), do: format(value, unit)

  defp time_ticks([], _mode), do: []

  defp time_ticks(times, mode) do
    last = length(times) - 1

    indexes =
      if last == 0,
        do: [0],
        else: Enum.uniq(for i <- 0..min(last, 3), do: round(i * last / min(last, 3)))

    same_day =
      String.slice(to_string(hd(times)), 0, 10) ==
        String.slice(to_string(List.last(times)), 0, 10)

    dates = Enum.map(indexes, &String.slice(to_string(Enum.at(times, &1)), 0, 10))
    show_clock = length(Enum.uniq(dates)) < length(dates)
    show_year = String.slice(hd(dates), 0, 4) != String.slice(List.last(dates), 0, 4)

    for i <- indexes do
      time = to_string(Enum.at(times, i))

      x =
        if mode == :bars,
          do: (i + 0.5) / length(times),
          else: i / max(last, 1)

      %{
        x: svg_position(x),
        label: time_label(time, same_day, show_clock, show_year),
        anchor: time_anchor(i, last, mode)
      }
    end
  end

  defp time_label(time, same_day, show_clock, show_year) do
    case Date.from_iso8601(String.slice(time, 0, 10)) do
      {:ok, date} ->
        date_label = Calendar.strftime(date, if(show_year, do: "%b %-d %Y", else: "%b %-d"))

        cond do
          same_day and String.length(time) > 10 ->
            String.slice(time, 11, 5)

          show_clock and String.length(time) > 10 ->
            date_label <> " " <> String.slice(time, 11, 5)

          true ->
            date_label
        end

      _ ->
        String.slice(time, 0, 16)
    end
  end

  defp time_anchor(0, 0, :bars), do: "middle"
  defp time_anchor(0, _last, _mode), do: "start"
  defp time_anchor(last, last, _mode), do: "end"
  defp time_anchor(_index, _last, _mode), do: "middle"

  defp line_paths(sorted, x, y) do
    sorted
    |> Enum.chunk_by(&(elem(&1, 1) == nil))
    |> Enum.reject(&(elem(hd(&1), 1) == nil))
    |> Enum.map(fn run -> Enum.map_join(run, " ", &point_xy(&1, x, y)) end)
  end

  defp point_xy(p, x, y), do: "#{fmt(x.(elem(p, 0)))},#{fmt(y.(elem(p, 1)))}"

  defp drill_of(point) when tuple_size(point) == 3, do: elem(point, 2)
  defp drill_of(_point), do: nil

  defp stack_style(%{estimated: true, hue: hue}), do: estimated_style(hue)

  defp stack_style(%{muted: true}),
    do: "fill: var(--base-300); stroke: var(--line-strong); stroke-width: 0.5"

  defp stack_style(%{hue: hue}),
    do: "fill: var(--flame-#{hue}-fill); stroke: var(--flame-#{hue}-line); stroke-width: 0.5"

  # SVG coordinates keep subpixel precision independent of the displayed unit.
  defp svg_position(fraction), do: "#{fraction * 100}%"
end
