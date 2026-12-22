Inference and platform key inventory, plus the operator's inference-budget table.

**In ixway:** `lib/ixway_web/live/api_keys_live.ex#render` (`/me/keys`; `/keys` redirects there) lists the two key families, assignment/scope, project, status, expiry and lifecycle actions. Settings › Access › Credentials uses `lib/ixway_web/live/configure/access_credentials.ex#credentials` for budget burn and routing limits. Only that table computes spend.

## Usage

- Name in bold with the key id under a disclosure. Secrets never appear after minting.
- Budget burn is an `ix-meter` link to the Spend burn-down: spend in bold mono, then "<remaining> left" muted (or "over by …"), neutral bar under 70%, `is-warn` (amber) from 70%, `is-over` (red) from 100%. The card's "of $limit" wording is not used: the Budget column already says the limit and the tests assert on "left". "—" when there is no budget.
- Status is a ghost badge, "Active" or "Revoked".
- The Active / Archived / All filter is a select (`key_filter`), not an `ix-window` toggle.
- Revoke is a ghost error button in the row, with a `data-confirm`, not inside a dialog. New key is the one primary action.
- The API keys inventory has an Edit dialog and separate Rotate/Revoke actions; person/app ownership and project remain fixed. Its **Assigned to** column already identifies the responsible person or application. Platform scope is separate from inference routing restrictions.

## LiveView

```heex
<.link class={["ix-meter", @fraction >= 1 && "is-over", @fraction >= 0.7 && @fraction < 1 && "is-warn"]} navigate={…}>
  <span class="ix-meter-track"><i style={"width: #{min(@fraction, 1) * 100}%"}></i></span>
  <span class="ix-meter-text"><b>{money(@spent)}</b><span>{money(@remaining)} left</span></span>
</.link>
```
