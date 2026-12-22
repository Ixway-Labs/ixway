A money figure in every state it can be in: an amount, a priced subtotal with its unpriced count, UNPRICED, a dash, pending, withheld, and an estimate.

**In ixway:** `lib/ixway_web/components/dashboard_metrics.ex#money`, imported everywhere as `<.money>`. The wording of the unpriced count is `unpriced_text/1`.

## Usage

Measure table rows: **Paid money** (Spend for a population, Cost for one session or run), **Unit money** (the cost of one request or turn, a per-request average; a per-million price is `IxwayWeb.Metric.rate/2`, `$0.075 / 1M`) and **Money not paid** (Saved, Avoidable, API-equivalent, with the BasisMarker) (`docs/design-system.md`, "How each measure is shown").

- The amount reads as `IxwayWeb.Metric.money/2`: `$1,234.50`, `<$0.01`, `−$12.30`, a measured zero `$0.00`. `unit` is four decimals for the cost of one request or one turn and for a per-request average (`$0.0474`); sessions, runs and aggregates read to the cent. `compact` (tiles) keeps the exact amount on hover.
- One form per state, decided in this order:

| Inputs | Renders |
|---|---|
| `pending` | loading dots |
| `withheld` | the word `withheld`, muted (scope or disclosure hides the figure) |
| `unpriced` | `UNPRICED` badge, whatever the amount |
| amount nil, `unpriced_count` 0 or nil | `—` |
| amount nil, `unpriced_count` > 0 | `UNPRICED` badge; the count is in its title |
| amount present, `unpriced_count` > 0 | priced subtotal, then a `+N` badge (`ix-money-more`), a link to the excluded rows when `unpriced_href` is given |
| amount present, `unpriced_count` 0 or nil | the amount |

- The `+N` badge's title is `unpriced_text(n)`: "3 unpriced requests are not in this amount". Prose that states the same fact calls the same function; do not word it again.
- An application, session or model with some priced requests shows its subtotal with the badge. It never collapses to UNPRICED or to a dash.
- `estimated` draws the amount inside a dashed outline (`ix-money-est`): money that was not recorded (Avoidable, API-equivalent). The outline takes no space, so a table cell does not shift. `—`, `UNPRICED` and `withheld` are never outlined. Put the BasisMarker beside the label or in the column header for the word.
- Never write `$` beside a value by hand, and never turn a missing amount into `0`.

## LiveView

```heex
<.money amount={@spend} />
<.money amount={@app.priced_usd} unpriced_count={@app.unpriced} unpriced_href={@unpriced_href} />
<.money amount={nil} unpriced_count={12} />
<.money amount={@avoidable} estimated />
<.money amount={nil} withheld />
<.money amount={@request.cost_usd} unit />
```

Attributes: `amount`, `compact`, `unit`, `unpriced`, `unpriced_count`, `unpriced_href`, `withheld`, `estimated`, `pending`, `class`.
