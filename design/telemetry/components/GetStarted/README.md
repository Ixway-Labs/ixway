The three steps from a fresh install to a first routed request: add a backend, get a key, configure a harness.

**In ixway:** `lib/ixway_web/components/onboarding_components.ex#get_started`, shown on Overview and Live tail when there is no traffic, and (compact) in the Ask panel.

## Usage

- `ix-steps` numbers itself with a CSS counter; `is-compact` stacks into one column for the Ask panel.
- One step is `is-current` (lime border and number). Finished steps are `is-done`: the number becomes ✓ in `success` and the description is replaced by `ix-step-done-note`.
- Exactly one primary button, on the current step. With no `current`, the first step leads. Others are outlined.
- Step 3 carries the gateway URL in a `copy_block`.
- `ix-progress` in the header: "N of 3 done" and a lime meter. It appears only when `done` is not empty.
- It renders from the endpoint URL alone — no query on mount. Done-state needs only counts the page already has; if a page has none, render all three as plain steps.
- Keep the stable ids (`<id>-backend`, `<id>-key`, `<id>-key-settings`, `<id>-harness`).

## LiveView

```heex
<.get_started id="overview-get-started" title="Not connected yet? Three steps to a first request" />
<.get_started id="demo" current={:key} done={[:backend]} />
```
