A distribution: one column per bin the planner cut, empty bins drawn empty.

**In ixway:** `lib/ixway_web/components/charts.ex#histogram`. Overview's request-volume chart is a separate per-hour histogram, `lib/ixway_web/live/overview_live.ex#histogram`.

## Usage

- Columns in the `flame-turn` fill with a `-line` stroke, 80% of the slot wide.
- Every bin gets a column; an empty bin has zero height, so absence is the gap.
- Axis ticks in mono: the peak count on the left, the range ends below. Units come from `unit`.
- Each column has a `<title>` with its range and count.

## LiveView

```heex
<.histogram id="ttft" rows={@rows} bins={@bins} unit={:ms} label="TTFT" />
```
`rows` is `[%{"bin", "from", "to", "count"}]`.
