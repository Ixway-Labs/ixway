A limit as used of limit: budgets, quotas, rate limits and capacity. A bullet when a baseline is given.

**In ixway:** `lib/ixway_web/components/charts.ex#meter` (built on the `ix-meter` classes).

## Usage

- The text is `used of limit · N.N% used`, one decimal: "$412.00 of $500.00 · 82.4% used". Never remaining: a source that reports remaining is converted to used before it reaches the meter.
- Warn at 80% (`is-warn`), over at 100% (`is-over`, with a limit tick). No other thresholds. Over the limit the fill is capped at the track and the text stays true: "112.0% used".
- `soft` ends the text `· soft` for a limit that does not stop traffic.
- Absence: unknown used is `— of $500.00 · —` with no fill; `limit={nil}` is "No limit" with no fill; `limit={:unknown}` is `$12.00 of — · —`; a zero limit has no percent (`—`) and is over once anything is used.
- `unit`: `:usd`, `:tokens`, `:count`, `:ms` through the shared formatters; `:percent` (value is the percent used) or `:ratio` (a fraction of `limit`, default 1) for a quota known only as a share: "82.4% used".
- `size={:compact}` for a table cell. `label` names the meter on the left.
- `share` reads a part of a whole, not a limit: "3 of 4 · 75.0% priced" (the word from `of`); it never warns.
- The track is `role="meter"` with `aria-valuemin`, `aria-valuemax` (the limit, when known), `aria-valuenow` (when known) and an `aria-label` holding the whole text plus "near limit" / "over limit".
- `target` draws a baseline tick in `primary-text`. A `drill` href wraps the track in an `<a class="ix-mark-link">`.

## LiveView

```heex
<Charts.meter id="unit-budget" label="Engineering" value={@spend} limit={@budget} unit={:usd} soft />
<Charts.meter id={"inflight-#{id}"} value={row.depth} limit={row.limit} unit={:count} size={:compact} />
<Charts.meter id="weekly" label="Weekly quota" value={@used_percent} unit={:percent} />
<Charts.meter id="route-priced" value={@priced} limit={@requests} of="priced" unit={:count} share />
```
