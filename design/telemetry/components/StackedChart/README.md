Stacked bars or a stacked area over time, for series that sum to a total.

**In ixway:** `lib/ixway_web/components/charts.ex#stacked`.

## Usage

- Use it only when the series add up to the total (spend by model, requests by unit). Never stack a ratio or a percentile: `unit: :ratio | :ms | :minutes` raises.
- Axes, ticks and number formatting are `line`'s: rounded divisions, horizontal gridlines and up to four date or time labels, mono 12px. Bucket labels align with column centers.
- Series colours are the categorical `flame-*` fills with `-line` edges. The `muted` series (for example "files written") stays in the stack in `base-300` with a `line-strong` edge, and is skipped when hues are assigned. A view that shows the same entities in several coloured charts passes `colors`, the mapping `IxwayWeb.Breakdown.colors/2` builds once per view: a key it names keeps its hue wherever it ranks, and any other key is the neutral "other" (`flame-overhead`). Colour is per view, not an identity across views, so the label is always shown. Pass the same mapping the view's donuts get, so a model is one colour in its share and its trend.
- `mode: :bars` draws one rect per series per bucket. `mode: :area` draws one polygon per series and keeps a transparent rect per known value, so every mark still has a immediate hover/focus readout and an optional drill.
- A nil value is absence, not zero: no mark, and the point is left out of the legend's total. Bar heights per bucket sum to that bucket's total.
- A point may carry a drill href as a third element; that mark becomes an `<a class="ix-mark-link">`, focusable.
- The legend sits under the chart as a `figcaption`.
- A series with `estimated: true` is an estimate: each mark (or the area) is a faint tint with a dashed outline, never the solid fill of recorded spend, and its legend entry has a dashed swatch and the `estimated` BasisMarker. Put estimated series last, above the recorded ones.

## LiveView

```heex
<.stacked id="spend" x={@days} series={@series} muted="cached" unit={:usd} label="Spend by model" colors={@model_colors} />
```
`series` is `[%{key, points: [{x, value} | {x, value, href}]}]`; `x` is the ordered bucket list.

Charts retain a readable canvas with local horizontal scrolling on narrow screens. Unknown values have no marks. Readouts use the existing theme-aware, top-layer FlameTip and never a delayed browser tooltip.
