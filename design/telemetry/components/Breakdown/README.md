One measure by one dimension, as one panel: a donut for up to six additive parts, sorted bars beyond that, the table one switch away.

**In ixway:** `lib/ixway_web/components/breakdown.ex#breakdown`, called as `<IxwayWeb.Breakdown.breakdown>`.

## Usage

- It composes the Panel, ChartToggle, Donut, BarList, DataTable and EmptyState components and draws nothing of its own. Use it wherever a view breaks a total down by model, person, key, project or another dimension, so the same question is drawn the same way on every page.
- **Donut or bars.** Up to six parts of a unit that adds up (`:usd`, `:tokens`, `:count`) are a donut with the total in its centre (compact for tokens and counts, exact on hover). More parts are bars in one colour, longest first. A unit that cannot be summed (`:ratio`, `:ms`, `:minutes`) is never a donut and never gets a remainder.
- **Order.** Rows rank by value. What the rows leave of `total` is one part named "other", pinned after them; in bars, rows past `max_bars` (12) join it. Rows with no value come last and read `—`, never 0. A row flagged `unpriced` goes last in the cost chart whatever partial amount it carries, and still ranks by its tokens.
- **Switches.** Chart | Table is in the panel header. Rows that carry `tokens` add Cost | Tokens; both measures use the same encoding, so the switch never changes the chart type.
- **Table.** Without a `:table` slot the panel lists the rows in the chart's order in the shared DataTable: the `heading` column (linked by the row's `drill`), the `measure` column, the `token_measure` column when rows carry tokens, then any `columns` (`[%{label, field, unit}]`, so a page keeps its Requests, Input or Output). Money cells are the Money component: `$412.07 +3` for a row's `unpriced_count` (linked by `unpriced_href`), `UNPRICED` for a row with no priced value, a dashed outline for `estimated`. The remainder of `total` is pinned under the table as "other". A `:table` slot replaces all of this with the page's own table.
- **Estimates.** A row's `estimated: true`, or the panel's `estimated`, draws that part dashed in the chart and outlined in the table.
- **Empty.** No rows is the EmptyState, from `empty_reason` (`:window` by default) and `empty_title`; an `:empty` slot replaces it.
- **Colour.** Colour is per view, not global. A view calls `IxwayWeb.Breakdown.colors/2` once where it reads its rows, giving its entities as `{key, value}` pairs (or keys already ranked); the largest five take the palette's hues and every other key is the neutral `flame-overhead`. It passes the mapping as `colors` to every coloured panel on the view (this panel, `Charts.donut`, `Charts.stacked`, `Charts.line`), so a model wears one colour in its share and its trend. A row's `key` defaults to its label. Bars stay one colour, and the label is always shown. Nothing is ever lime or a route tint.
- **Ids.** Everything derives from `id`: the panel `<id>-panel` (or `panel_id`, to keep a page's existing id), `<id>-viz` with `<id>-viz-show-chart`, `-show-table`, `-measure-cost` and `-measure-tokens`, the chart `<id>-donut` or `<id>-bar` (`-tokens` for the token rendering), the default table `<id>-rows`, the pinned remainder `<id>-other`, the empty state `<id>-empty`.
- `:info`, `:actions`, `:controls` and `:footer` are the panel's (i), its header links, a control above the chart (a dimension choice) and a note under it, outside the switch.
- The panel takes named inputs and ranks inside itself, so an unrelated assign change on the page does not redraw it. Never pass it the whole assigns map.

## LiveView

```heex
<IxwayWeb.Breakdown.breakdown
  id="spend-people"
  title="Spend by person"
  subtitle="7d"
  rows={@people_rows}
  unit={:usd}
  total={@summary.cost_usd}
  caption="spend"
  colors={@person_colors}
  heading="Person"
  measure="Spend"
  token_measure="Input + output"
  columns={[%{label: "Requests", field: :requests, unit: :count}]}
  empty_reason={:window}
  empty_title="No people in this window"
>
  <:info label="About people">Each request is resolved to its person.</:info>
  <:actions><a href={@export_href} download>Export CSV</a></:actions>
</IxwayWeb.Breakdown.breakdown>
```
`rows` is `[%{label, value}]`, each optionally with `key`, `tokens`, `unpriced`, `unpriced_count`, `unpriced_href`, `estimated`, `drill` and the fields `columns` name. `@person_colors` is `Breakdown.colors(Enum.map(people, &{&1.id, &1.cost_usd}))`, assigned where the rows are read.
