A chart panel's Chart | Table switch: the chart by default, the same figures as a table one click away (display rule R1).

**In ixway:** `lib/ixway_web/components/viz.ex#viz`, imported everywhere as `<.viz>`; the choice is remembered by `assets/js/chart_toggle.js`.

## Usage

- The switch is the traffic map/list `ix-window` group: two `aria-pressed` buttons, "Chart" and "Table", in a `role="group"` named after the title. The pressed one is filled `neutral`.
- Optional `title` on the left (a plain `h3`) and an `info` slot beside it for the panel's scope line. The slot is rendered plainly; the InfoTip component wraps it later.
- The head and the chart inset themselves by the panel's horizontal padding (`--space-tile-x`), so a viz dropped flush into a `<.panel>` aligns with the panel's own header; the table stays full-bleed. A caller that pads the whole viz (`class="px-4 …"`) supplies the inset itself and neither adds any.
- Both views are always in the DOM. CSS hides the unselected one by `data-view` on the wrapper, so screen readers and tests reach the exact values in the table.
- Toggling is a client-side `JS.set_attribute` and never reaches the server. The hook stores the choice per viewer and per viz id in `localStorage`, inside try/catch, and restores it on mount and after a patch. With storage or JS unavailable the server's `default` (`chart`) stands.
- **Cost | Tokens.** A viz drawn from spend may also give a `tokens` slot: the same chart measured in tokens (`unit: :tokens`, input plus output), for a deployment whose requests carry no price. The head then shows a second `ix-window` group, "Cost" and "Tokens", before Chart | Table, and `data-measure` on the wrapper (`cost` by default) chooses which chart rendering shows. Like Chart | Table it is a client-side `JS.set_attribute`.
  - The measure is one remembered value for the viewer (`ixway:measure` in `localStorage`, inside try/catch), not one per chart: pick Tokens once and every viz with the slot follows, on mount, after a patch and at once on the page. With storage unavailable the server's `cost` stands.
  - It chooses between the chart renderings only. The table shows both measures as columns, so the exact token figures are always there. An unknown figure reads `—` in the table and draws no mark in the chart; it is never 0.
  - Only for figures that have a token reading. Budgets, reconciliation and savings are dollars by definition and do not offer it.
- There is no animation, so nothing to stop under reduced motion.
- Indexes (sessions, requests, keys) stay tables and do not use it.

## LiveView

```heex
<.viz id="spend-trend" title="Spend by day">
  <:info>Priced requests only.</:info>
  <:chart><Charts.line … /></:chart>
  <:table><.live_component module={IxwayWeb.DataTable} id="spend-trend-rows" … /></:table>
</.viz>
```

With a measure switch:

```heex
<.viz id="spend-by-model" title="Spend by model">
  <:chart><Charts.donut id="model-cost" rows={@cost_rows} unit={:usd} … /></:chart>
  <:tokens><Charts.donut id="model-tokens" rows={@token_rows} unit={:tokens} … /></:tokens>
  <:table>… cost and tokens columns …</:table>
</.viz>
```
