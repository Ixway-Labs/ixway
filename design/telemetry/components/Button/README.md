Triggers an action; one primary per view.

**In ixway:** `lib/ixway_web/components/core_components.ex#button`. Buttons stay daisyUI `btn`; the skin restyles them.

## Usage

- `variant="primary"` is `btn btn-primary` (lime, the one main action on a screen). No variant is `btn btn-primary btn-soft`, which the skin draws as the neutral secondary. `"ghost"` is `btn-ghost` (cancel, tertiary). `"danger"` is `btn-error btn-outline` (destructive: revoke, delete; outlined, never filled).
- Sizes: default `control-height` 36px; `btn-sm` 30px for table rows and panel headers; `btn-square` for icon-only (give it `aria-label`).
- Labels are verbs in sentence case ("New alias", "Export CSV").
- In light, the primary keeps a `base-content` edge because lime is 1.3:1 on white.
- The preview draws `ix-btn`, `ix-btn-primary`, `ix-btn-ghost`, `ix-btn-danger`; those classes exist and look the same, but no template uses them. Write `btn …` in ixway.

## LiveView

```heex
<.button variant="primary" phx-click="new_alias">New alias</.button>
<.button>Filters</.button>
<.button variant="danger" phx-click="revoke">Revoke</.button>
```
