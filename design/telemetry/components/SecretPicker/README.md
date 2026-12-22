A secret reference: a name chosen from the vault, never a value.

**In ixway:** `lib/ixway_web/components/controls.ex#secret_picker`. A `SearchablePicker` over the stored secrets, with None first and "Store a new secret…" under the list.

## Usage

- The seven `*_secret` settings use it instead of a text box, so a typo cannot reference nothing.
- A stored name the vault no longer holds stays listed, noted "not in the vault", so a broken reference reads as broken.
- "Store a new secret…" opens the vault form; it does not store anything itself.

## LiveView

```heex
<Controls.secret_picker id="value-metrics-otlp_bearer_secret" name="setting[value]"
  value={@setting.form_value} secrets={@secret_names} store_href={@vault_path} />
```
