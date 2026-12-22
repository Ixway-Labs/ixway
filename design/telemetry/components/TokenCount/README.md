A token count in one of its two forms: compact in a tile, full grouped digits in a table or detail.

**In ixway:** `lib/ixway_web/components/dashboard_metrics.ex#token_count`, imported everywhere as `<.token_count>`. Its digits come from `IxwayWeb.Metric.delimit/1` and its compact form from `<.metric_number>`.

## Usage

Measure table row: **Tokens** (`docs/design-system.md`, "How each measure is shown").

- Names come from `IxwayWeb.Terms.measure/1`: **Input** includes cache reads and writes, **Uncached input** excludes both, then **Cache read**, **Cache write** and **Output**. A total without the input/output split carries its qualifier ("Attributed tokens", "Billed tokens"), never a bare "Tokens".
- In a table cell or a detail: `<.token_count count={n} />` reads `1,234,567`.
- In a tile or a chart centre: `<.token_count count={n} compact />` reads `1.23M`, with the exact count on hover and keyboard focus. Input and output together are the TokenTile, not two tiles; token types side by side are the TierBar.

| State | Renders |
|---|---|
| a count | `1,234,567`, or `1.23M` with `compact` |
| a measured zero | `0` |
| not reported (`nil`) | `—`, "Not reported" on hover |
| still running (`pending`) | loading dots |

- Never turn a missing count into `0`, and never append "tokens" to `—`.
- A count that is not tokens (requests, sessions, people) is a MetricNumber in a tile and `delimit/1` in a cell, not this component.

## LiveView

```heex
<td class="text-right"><.token_count count={row.output_tokens} /></td>
<.stat label={Terms.measure(:attributed_tokens)}><.token_count count={@tokens} compact /></.stat>
<.token_count count={@request.output_tokens} pending={@running?} />
```

Attributes: `count`, `compact`, `pending`, `class`.
