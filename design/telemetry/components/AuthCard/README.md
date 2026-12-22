The signed-out page: a centred card with one-time link and password sign-in, on the dot-grid ground.

**In ixway:** `lib/ixway_web/components/layouts.ex#app` (the signed-out clause draws the `ix-canvas`, the brand and the theme toggle) with `lib/ixway_web/live/user_live/login.ex#render`, `registration.ex#render` and `confirmation.ex#render`.

## Usage

- No sidebar when signed out. The page is the `ix-canvas` ground with `ix-auth` centred, max 24rem.
- Brand block: the stacked lockup (`IxwayWeb.Logo.lockup_stacked/1`, `ix-lockup-stacked`, 96px wide, one colour) above the card, linking home with the accessible name "ixway". Then the page's `<.header>` ("Log in") and one sentence of subtitle. The lime chip is the sidebar's; there is room here for the full lockup.
- The magic link is the primary action (`btn btn-primary w-full`); the password path is below an `ix-divider` "or". The authenticator field reads "Authenticator code (if enrolled)".
- Mail adapter notices use `ix-notice`, above the card, with the env var in `<code>`.
- The footer link (register, or back to sign-in) is `text-primary-text`.
- The theme toggle sits under the card.

## LiveView

```heex
<Layouts.app flash={@flash} current_scope={@current_scope}>
  <div class="ix-auth mx-auto">
    <div :if={log_mail_adapter?()} class="ix-notice">…</div>
    <div class="ix-auth-card">…<div class="ix-divider">or</div>…</div>
  </div>
</Layouts.app>
```
