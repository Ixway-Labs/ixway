A baseline, signed steps and the result they arrive at: "actual vs counterfactual".

**In ixway:** `lib/ixway_web/components/charts.ex#baseline_waterfall`, called as `<Charts.baseline_waterfall>`.

## Usage

- Not the session Timeline's `Waterfall` card (`IxwayWeb.Waterfall`, a session's requests on the wall clock); this is the chart for a total moving through steps, so its name says baseline.
- The opening and closing bars are totals (`flame-agent`). A drop hangs from the running total (`flame-turn`); a rise stands on it (`flame-block`).
- Every bar has a value label above it; steps carry a sign ("−$38.00", "+$6.00"), so a drop never reads by colour alone.
- A nil step draws no bar, reads `—`, and is left out of the result.
- A step may carry a `drill` href and becomes an `<a class="ix-mark-link">`.

## LiveView

```heex
<Charts.baseline_waterfall id="savings" baseline={%{label: "Counterfactual", value: @without}} steps={@steps} result="Actual" unit={:usd} />
```
