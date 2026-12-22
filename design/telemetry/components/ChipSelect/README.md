Several of a set, shown as chips; and several free strings, one chip each.

**In ixway:** `lib/ixway_web/components/controls.ex#chip_select` (the shared Erabi multiple picker) and `#chips` (Erabi free entry). Erabi owns the selected chips, removal, keyboard use and popup.

## Usage

- `chip_select` replaces a checkbox wall: allowed profiles, eligible models, trial keys, Codex models and keys. It posts `name[]` per chosen option, as the checkbox group did.
- `chips` is for a list of free strings (tool names, JSON paths). Add or remove a chip to post the current selection as `name[]`; Enter commits a new value. Review and Save retain the normal setting workflow.
- Never a comma-separated textarea.

## LiveView

```heex
<Controls.field_picker field={@form[:allowed_intents]} label="Allowed routing profiles"
  options={@profile_options} multiple />
<Controls.chips id="value-classify-spawn_tools" name="setting[value]" value={@setting.value} />
```
