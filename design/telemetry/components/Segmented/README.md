One of two to four fixed options, all visible at once.

**In ixway:** `lib/ixway_web/components/controls.ex#segmented`. A daisyUI `join` of `btn btn-sm` radios; the checked one is filled `base-content`, not lime.

## Usage

- Use it for a closed choice of 2–4 options: a quality class, Shadow/Enforced, a re-authentication window. Five to seven options are a select; more, or a list that grows, is a `SearchablePicker`.
- Each option is a radio with its label in `aria-label`, so the group submits like any radio group and the arrow keys move between options.
- The group is named by the row label's id (`aria-labelledby`); it has no `<label for>`.
- Lime is not used for the checked option: a page can hold a dozen of these, and lime means "the thing to do".

## LiveView

```heex
<Controls.segmented id="value-routing-stage-picker" name="setting[value]" value={@value}
  options={[{"Efficient first", "efficient_first"}, {"Capable first", "capable_first"}]} />
```
