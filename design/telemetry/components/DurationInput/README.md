A duration: a number and a unit, stored in the setting's base unit.

**In ixway:** `lib/ixway_web/components/controls.ex#duration`. A daisyUI `join` of `input` and `select`; an optional switch for the value with no number ("Off", "Keep indefinitely").

## Usage

- The stored unit is the setting's (`_ms`, `_seconds`, minutes, hours, days). The control opens on the largest unit that states the value exactly: 120000 ms reads "2 minutes".
- The unit posts as `name_unit`; `submitted_value/3` converts to the base unit and refuses an amount that is not a whole number of it ("enter a whole number of minutes").
- Changing the unit rescales the input's `min`/`max` (`assets/js/controls.js`), so the browser never refuses a value the server would take.
- A bounded duration shows its bounds in the base unit under the control ("1–1440 minutes").

## LiveView

```heex
<Controls.duration id="value-retention-sweep_time_budget_ms" name="setting[value]"
  value={@setting.value} control={@setting.control} />
```
