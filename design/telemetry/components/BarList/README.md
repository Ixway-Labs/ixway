Horizontal bars, longest first, label · bar · value.

**In ixway:** `lib/ixway_web/components/charts.ex#bar`.

## Usage

- A three-column grid: truncating label, bar, right-aligned mono value. The bar is an SVG rect, 28px high, in the `flame-agent` fill with a `-line` stroke.
- The entire track accepts hover and a supplied drill, including short bars; values appear immediately on hover or keyboard focus.
- At most 25 rows are drawn, longest first.
- Colour carries meaning only when it splits something (local vs cloud); otherwise one colour.
- A row with no label reads `—`.
- Every value prints through `Charts.format/2`, whichever renderer draws it. Money (`:usd`), durations, linked rows and estimated rows draw natively; other plain bars draw through Fude with the exact figures in an accessible table.
- An estimated bar (`estimated: true` on its row, or the chart's `estimated` attribute for every bar) is a dashed outline over a faint tint, never the solid fill, and its value carries the `estimated` BasisMarker; with the chart attribute, one marker sits under the bars. Hatching is not an estimate; it is reserved for gateway overhead.

## LiveView

```heex
<.bar id="spend-by-model" rows={@rows} unit={:usd} label="Spend by model" />
```
`rows` is `[%{label, value}]`, each optionally with `drill` and `estimated`.
