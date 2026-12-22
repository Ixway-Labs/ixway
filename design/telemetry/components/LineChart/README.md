A time series: one line per series over a shared time axis.

**In ixway:** `lib/ixway_web/components/charts.ex#line`.

## Usage

- Series colours are the categorical `flame-*-line` sequence, cycled by series order. A view that shows the same entities in several coloured charts passes `colors`, the mapping `IxwayWeb.Breakdown.colors/2` builds once per view: a key it names keeps its hue wherever it ranks, and any other key is the neutral "other" (`flame-overhead`). Colour is per view, not an identity across views, so the label is always shown.
- 1.5px polylines with a dot at every point; each point has an immediate `ix-tip` readout with the series, time and exact value on hover or keyboard focus. Transparent hit areas surround the dots; moving anywhere across the plot reads the nearest point. The same plot-wide target is a real anchor to that point’s drill, preserving modifier clicks, middle clicks and link context menus. Points without a drill expose values without acquiring a destination.
- Baseline `line-strong`, rounded y-axis divisions with horizontal `base-300` gridlines, and up to four date or time ticks in mono `base-content-muted`. Whole-dollar axes omit cents; marks retain exact amounts. Chart text is 12px.
- The SVG is a named group so assistive technologies can reach each named, focusable point.
- The legend sits under the chart as a `figcaption`.

- A point may be `{time, value, href}`: that dot becomes an `<a class="ix-mark-link">`, focusable. Point anchors remain the keyboard targets; the plot overlay does not join the tab order. A nil value ends the line and draws no dot.
- For series that sum to a total, use `stacked` (StackedChart); for a small line in a cell, `spark` (Spark).

## LiveView

```heex
<.line id="rpm" series={@series} unit={:count} label="Requests per minute" />
```
`series` is `[%{key, points: [{iso_time, value}]}]`.

Charts retain a readable canvas with local horizontal scrolling on narrow screens. Unknown values have no marks. Readouts use the existing theme-aware, top-layer FlameTip and never a delayed browser tooltip.
