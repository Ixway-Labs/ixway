A count that is not tokens, compact in a tile with its exact value on hover: requests, sessions, turns, people.

**In ixway:** `lib/ixway_web/components/dashboard_metrics.ex#metric_number`, imported everywhere as `<.metric_number>`. It reads `IxwayWeb.Metric.display/2`; a table cell uses `delimit/1` (`IxwayWeb.Metric.delimit/1`) instead.

## Usage

Measure table row: **Volume** (`docs/design-system.md`, "How each measure is shown").

- In a tile: `<.metric_number value={n} />` reads `1.23k` (`k`, `M`, `B`, `T`, at most two decimals), with `1,234` on hover and keyboard focus.
- In a table cell or a detail: `delimit(n)` reads `1,234`. A tile never prints full digits, and a table never prints the compact form.
- `kind={:money}` and `kind={:unit_money}` are the compact money forms behind `<.money compact>`; prefer `<.money>`, which also carries the unpriced, withheld and estimated states.
- Drawn over time as stacked bars, and as sorted bars for a ranking.

| State | Renders |
|---|---|
| a count | `1.23k` (`1,234` on hover) |
| a small count | `3` |
| a measured zero | `0` |
| not measured (`nil`) | `—`, "Not reported" on hover |

- Never print a missing count as `0`, and never append a noun to `—`; the noun belongs to the tile's label or the scope line.
- Tokens are the TokenCount, not this component.

## LiveView

```heex
<.stat label="Requests" icon="hero-arrows-right-left"><.metric_number value={@summary.requests} /></.stat>
<td class="text-right tabular-nums">{delimit(row.requests)}</td>
```

Attributes: `value`, `kind` (`:count` default, `:money`, `:unit_money`), `class`.
