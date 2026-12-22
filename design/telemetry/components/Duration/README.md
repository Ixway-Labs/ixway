How long something took, spelled one way on every page.

**In ixway:** `lib/ixway_web/components/dashboard_components.ex#duration`, imported everywhere as `<.duration>`. The reading is `IxwayWeb.DurationText.format/1` (milliseconds) and `from_us/1` (a trace's microseconds); throughput is `IxwayWeb.Metric.throughput/1,2`.

## Usage

Measure table row: **Latency** (`docs/design-system.md`, "How each measure is shown").

- Names: **TTFT** (qualified Added or Upstream), **Duration** and **Wait**, each with its statistic: "TTFT p50", "Duration p95". A mean appears only on a live readout, and is named.
- The reading, chosen after rounding: under 1 ms `350µs`; under 1 s whole milliseconds `412ms`; under a minute one decimal `1.5s`; then `1m 30s` and `1h 01m`. No space between a number and its unit.
- Throughput reads `12.3 tok/s`; a real rate that rounds to zero reads `<0.1 tok/s`.
- A tile shows p50 with p95 in the hint; over time a line; a distribution a histogram. A live readout states its span.

| State | Renders |
|---|---|
| a duration | `412ms`, `1.5s`, `1m 30s` |
| a measured zero | `0ms` |
| a negative delta against a baseline | `−250ms` |
| never measured (`nil`) | `—` |
| throughput with no duration | `—` |

- Never write `ms` after a value by hand, and never append a unit to `—`.

## LiveView

```heex
<td class="text-right"><.duration ms={row.ttft_ms} /></td>
<.stat label="Added TTFT p50" hint={"p95 " <> DurationText.format(@p95)}>{DurationText.format(@p50)}</.stat>
{IxwayWeb.DurationText.from_us(@run.elapsed_us)}
{Metric.throughput(@tokens, @ms)}
```

Attributes: `ms`, `class`.
