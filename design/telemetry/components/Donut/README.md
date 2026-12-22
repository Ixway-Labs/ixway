Shares of a whole: one arc per value, largest first, legend carrying the share.

**In ixway:** `lib/ixway_web/components/charts.ex#donut`.

## Usage

- A ring (radius 40, stroke 16) on a `base-300` track. Up to six values get arcs by default; larger sets show five values plus "other".
- Arc colours are the categorical `flame-*-line` scale, by rank. A view that shows the same entities in several coloured charts passes `colors`, the mapping `IxwayWeb.Breakdown.colors/2` builds once per view: a key it names keeps its hue wherever it ranks, and any other key is the neutral "other" (`flame-overhead`). Colour is per view, not an identity across views, so the label is always shown. A row names itself in the mapping by `key` (its label when absent).
- The legend lists every arc with its value and share (one decimal) in mono. Arcs and truncated legend labels expose exact values immediately on hover or keyboard focus using the shared `ix-tip`, without delayed browser titles.
- The chart has an `aria-label`; pass `label`.

- `center` prints the total in the ring as a figure (`--font-display`, Outfit 800, `tabular-nums`) and `caption` a small mono caption under it. The center exposes its exact total immediately on hover or keyboard focus. Use it only for additive rows (R2: never a donut of a non-additive measure).
- With `center` and no `caption`, the caption is the unit's: `total` for `:usd` and `:count`, `tokens` for `:tokens`. Without `center` no total is drawn. A token or count total reads compact in the ring (`9.09M`, `1.23k`), as a tile does, with the exact figure on hover and focus; money reads in full.
- A row with `estimated: true` is an estimated part: a faint tint with dashed inner and outer edges, never a solid arc, and its legend entry has a dashed swatch and the `estimated` BasisMarker. When any part is estimated, the centre total is outlined dashed. Parts folded into "other" make it estimated only when all of them are.
- A row may carry a `drill` href: its arc becomes an `<a class="ix-mark-link">`. A nil value draws no arc and reads `—` in the legend.

## LiveView

```heex
<.donut id="intent" rows={@rows} center caption="tokens" unit={:tokens} label="Work by intent" />
```
`rows` is `[%{label, value}]`.

The `max_parts` option defaults to six arcs. Overview’s explicit top-ten people view opts into eleven: ten named people plus a remainder that retains other and unattributed spend. The legend and exact table preserve values for every part.

`ordered` keeps the caller's order instead of ranking by value, and a row may name its own `hue` (one of `Charts.palette/0`), which wins over `colors`. The breakdown panel pins "other" and unknown rows last and passes the view's `colors`; call the Breakdown card's component for a breakdown rather than setting them by hand.
