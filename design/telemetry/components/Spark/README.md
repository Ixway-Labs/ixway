A small line for a table cell or a small multiple.

**In ixway:** `lib/ixway_web/components/charts.ex#spark`.

## Usage

- 80 by 20, no axes, a 1.5px line in `flame-message-line` and a dot on the last known value.
- `last` prints the last value in mono beside the line; with none it reads `—`.
- A nil point breaks the line; it is never drawn as zero. All-nil draws nothing.
- One `<title>` with the label and the last value, and an `aria-label` from `label`.
- A `drill` href wraps the marks in an `<a class="ix-mark-link">`.
- Use it for many small series (per unit, per model) instead of one tangled line chart.

## LiveView

```heex
<.spark id={"spark-#{unit.id}"} points={unit.daily} last unit={:count} label={"#{unit.name} requests"} />
```
