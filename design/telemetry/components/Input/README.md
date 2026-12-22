A labelled text field with an error line.

**In ixway:** `lib/ixway_web/components/core_components.ex#input`. Inputs stay daisyUI `input`, `select` and `textarea`; the skin fills them `base-150` with a `line-strong` edge.

## Usage

- `<.input>` is for plain text: a name, a URL, an email address, a pattern-checked id. A value with a unit or a kind uses the control kit instead (`IxwayWeb.Controls`, ADR-0248 decision 3): `NumberInput`, `DurationInput`, `SizeInput`, `MoneyInput`, `SecretPicker`, `SearchablePicker`, `ChipSelect`. A number with a unit is never a bare text box, and "no limit" is never typed.
- `<.input>` wraps the control in `fieldset ix-field` with an `ix-label`, then an `ix-error` per message. Fields show errors after `used_input?/1` and mark the control with `aria-invalid`.
- Anything a machine reads (model ids, base URLs, keys) is mono. `type="url"` is mono by default; for others pass `class`, which replaces the defaults: `class="w-full input font-mono"`.
- Dark inputs are filled `base-150` with a `line-strong` edge; light inputs are white with an ink underline.
- Help text goes in a `<p>` under the field in muted text.

## LiveView

```heex
<.input field={@form[:name]} label="Alias name" />
<.input field={@form[:base_url]} type="url" label="Base URL" />
```
