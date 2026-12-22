A share, rate or coverage figure, to one decimal everywhere.

**In ixway:** `lib/ixway_web/components/dashboard_metrics.ex#percent` (a 0-to-1 fraction) and `#percent_of` (a part of a whole), imported everywhere as `percent/1` and `percent_of/2`. A rate that is part of a whole and has a limit is the Meter.

## Usage

Measure table row: **Rate** (`docs/design-system.md`, "How each measure is shown"): share, hit rate, error rate, adoption.

- One decimal: `63.4%`, `0.0%`, `100.0%`. `percent(0.634)` takes a fraction; `percent_of(part, whole)` divides for you.
- A change against the previous period reads `+12.3% vs previous`, and only when both periods are fully measured (for money, fully priced). Otherwise there is no delta, not a zero one.
- Drawn as a tile, a line over time, or a Meter for part of a whole. A rate never stacks and is never a donut part.

| State | Renders |
|---|---|
| a share | `63.4%` |
| a measured zero | `0.0%` |
| not measured (`nil`) | `—` |
| a whole of zero or `nil` (`percent_of/2`) | `—`: there is no share of nothing |

- Never print a missing rate as `0.0%`, and never write a private `share` or `pct` helper.

## LiveView

```heex
<.stat label="Error rate">{percent(@summary.error_rate)}</.stat>
<td class="text-right tabular-nums">{percent_of(row.cache_read, row.input)}</td>
<Charts.meter id="priced" value={@priced} limit={@requests} of="priced" unit={:count} share />
```
