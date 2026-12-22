Add a provider in four steps: the kind, the credential, the models, the prices. A "Will write" list beside the steps says what Save writes.

**In ixway:** `lib/ixway_web/live/configure/providers_components.ex#wizard`, owned by `lib/ixway_web/live/provider_manager_component.ex` (Gateway › Providers & Models › Add a Provider).

## Usage

- The steps are the onboarding `ix-wizard-steps` strip: numbered, `is-done` with a check and the success rule, the current one `is-current` with the lime rule, later ones muted. One muted line under the strip summarizes the steps done ("Anthropic · connection ✓ · 14 models").
- Step 1 is a grid of kind buttons (`btn btn-outline`, name and one muted line). One choice sets format, engine and credential type. They are buttons, not `ix-option` cards: ADR-0248 keeps option cards for routing strategies. "All fields" opens the full provider form instead.
- Step 2: Name and Endpoint URL (mono), then the credential source as a `Segmented` control, then only the fields that source needs. A key is a password input that is never rendered back. "Check connection" reads the model list; its outcome is an `alert-soft` line, and a failure offers "Continue without the model list".
- Step 3: one row per discovered model with a `toggle`, the id in mono and a `Segmented` quality class (—, Light, Standard, Frontier). Older dated snapshots start off and hidden behind "Show all".
- Step 4: the catalogue's in/out rate per model. A model the seed refuses reads "unpriced · reason" in warning, never $0.
- A refusal names its field: the dialog's error line, the field in its error state, and the wizard back on the step that holds it.
- Footer: Back (ghost), then the step's primary action (Check connection, Continue to prices, Save provider).

## LiveView

```heex
<ProvidersComponents.wizard wizard={@wizard} secrets={@secrets} checking={@checking}
  can_price={@can_price} target={@myself}>
  <:save><.form for={%{}} id="provider-wizard-save-form" phx-submit="wizard_save" phx-target={@myself}>
    <button class="btn btn-primary btn-sm">Save provider</button></.form></:save>
</ProvidersComponents.wizard>
```
