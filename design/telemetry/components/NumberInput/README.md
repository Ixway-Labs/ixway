A count or rate: the number, its unit, a stepper, and a "No limit" switch where the setting has no ceiling.

**In ixway:** `lib/ixway_web/components/controls.ex#number`. A daisyUI `join` of − / `input` / +; the unit in muted text; the switch is a daisyUI `checkbox`.

## Usage

- Bounds and step come from the setting's declaration (`Ixway.Operator.SettingControl`), which a test holds to the validator. The stepper respects them; the server still validates.
- "No limit" posts `name_none=true`; `IxwayWeb.Controls.submitted_value/3` turns it into the stored value (`infinity`). Nobody types the word.
- While No limit is ticked the number dims and is ignored.
- The stepper is `assets/js/controls.js`; without it the input still accepts typing.

## LiveView

```heex
<Controls.number id="value-gateway-admission-max_in_flight" name="setting[value]"
  value={@setting.value} control={@setting.control} />
```
