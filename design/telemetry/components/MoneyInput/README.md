An exact amount of money and its period.

**In ixway:** `lib/ixway_web/components/controls.ex#money`. A daisyUI `input` wrapper with the currency sign as its prefix, the amount in mono `tabular-nums`, and the period beside it.

## Usage

- Never a slider: a budget or a price is a number someone means exactly.
- `inputmode="decimal"`; `submitted_value/3` drops the sign and digit grouping, so "$1,250.50" stores 1250.50.
- The period is text (`period="per question"`) or a control in the `:periods` slot (per day, week, month).

## LiveView

```heex
<Controls.money id="value-ask-max_cost_usd_per_question" name="setting[value]"
  value={@setting.value} period="per question" />
```
