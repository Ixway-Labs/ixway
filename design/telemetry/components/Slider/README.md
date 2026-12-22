A bounded ratio with its value read out beside it.

**In ixway:** `lib/ixway_web/components/controls.ex#slider`. daisyUI `range range-sm` with an `<output>` readout in `primary-text`; `assets/js/controls.js` updates the readout while dragging.

## Usage

- Use a slider only where the page shows the effect of the value while the reader drags it (ADR-0248 decision 3). A threshold with no live preview is a `NumberInput` with bounds 0–1.
- Never for money, bytes, tokens or anything open-ended.
- The readout is the value, in mono `tabular-nums`; `format="percent"` reads 0.95 as 95%.

## LiveView

```heex
<Controls.slider id="threshold" name="profile[threshold]" value={@threshold} min="0" max="1" step="0.01" />
```
