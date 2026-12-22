One choice from a list that grows with the deployment: models, keys, people, units, backends, routes.

**In ixway:** `lib/ixway_web/components/controls.ex#picker`, `#other_picker` for a list with an "Other…" entry, and `#field_picker` as the drop-in for an `<.input type="select">`. Erabi supplies search, keyboard navigation, selection and popup placement. The native select remains owned by LiveView so option updates and form events retain their existing behavior.

## Usage

- Use it for more than seven options, or any list that grows. Short selects use the same Erabi bridge; two to four fixed options may use a `Segmented` control.
- The list has a bounded height and scrolls in an anchored popup. Erabi places it within the viewport; check both themes and 390px layouts.
- Keep the option label and its note concise. The native option retains the whole label; Erabi owns its visible rendering.
- A note beside a label (the backends that serve a model) is muted and truncates first.
- Erabi owns matching and the filtered result list. The bridge refreshes options and selection without replacing an unchanged open control.
- It posts under the select's own name; with a `prompt` it posts `""` while nothing is chosen, as the select's prompt option did.

## With Other…

`#other_picker`, for a value the deployment usually knows but cannot close: a labeling model, an endpoint.

- The list opens with **Not set** (posts `""`, which clears) and ends with **Other…**, as a selectable entry that search can find.
- Choosing Other reveals a mono text box under the picker (`type=url` for an endpoint) and moves focus to it. The box is hidden by CSS (`:has`) while a listed value is chosen.
- A stored value that is not in the list shows as Other with the value in the box, so a list that changed never drops or blanks a saved value.
- It posts one string: the listed value, or the box's text (`setting[value_other]`, folded back by `submitted_value/3`). Other with nothing typed stages nothing.

## LiveView

```heex
<Controls.field_picker field={@form[:backend_id]} label="Backend"
  options={[{"all backends", ""} | Enum.map(@backends, &{&1.id, &1.id})]} />
```

```heex
<Controls.other_picker id="value-extract-model" name="setting[value]" value={@model}
  options={[{"qwen3-coder:30b", "qwen3-coder:30b", "gpu-box"}]} />
```
