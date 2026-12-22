Toggles, checkboxes, short selects and option cards.

**In ixway:** `lib/ixway_web/components/controls.ex#toggle` for on/off and `lib/ixway_web/components/core_components.ex#input` for checkboxes and short selects. Toggles and checkboxes retain the Telemetry skin. Selects use the shared Erabi bridge, including short lists; a small fixed choice may instead use `segmented/1`.

## Usage

The control follows the value's type (ADR-0248 decision 3):

- **On/off is a toggle, never a select.** `Controls.toggle` always posts a value: `"false"` from a hidden field, `"true"` when on. Lime when on, with an ink edge in light.
- **Two to four fixed options** are a `Segmented` control. **Five to seven** are a select. **More than seven, or a list that grows** with the deployment, is a `SearchablePicker`; several of such a list is a `ChipSelect`. A test walks every declared setting and every rendered Configure page and refuses a boolean select or a select over seven options.
- Configure controls stage changes for the page’s review bar, including toggles.
- Pair every control with a label; put the consequence in help text under it.
- A control the viewer may not change is disabled, with one line saying why ("Needs Pricing configuration", "Sign in again to edit", "Managed by your host"). Never a flash after the click.
- `ix-option` cards replace a select in one place only: choosing a routing strategy (ADR-0248 decision 5).

## LiveView

```heex
<Controls.toggle id="value-gateway-raw_capture" name="setting[value]" checked={@value} />
<.input field={@form[:ttl]} type="select" label="Retention" options={@ttl_options} />
```
