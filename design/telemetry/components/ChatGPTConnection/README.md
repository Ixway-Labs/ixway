A guided ChatGPT connection with separate login and usage health.

**In ixway:** `lib/ixway_web/components/chatgpt_connection_components.ex#device_login` and `#account_health`, composed in Settings → Providers & Models; legacy Access destinations remain compatible.

## Usage

- Connect starts a private, bounded device sign-in. The next action is Open ChatGPT beside a copyable one-time code; authorization progress arrives from the helper, never from a browser claim.
- Current ixway write authority is required before starting and again before saving. A readable reconnect page with expired assurance explains how to sign in to ixway first.
- Reconnect names the same provider account and preserves routes and policy. A successful login saves automatically. A new account reviews exact keys/models before Connect account.
- Connection and Usage are distinct rows. A failed usage poll says retrying; it cannot claim the login was revoked. A configuration error calls for provider configuration attention. A genuinely unusable or ambiguously rotated login asks for sign-in.
- Advanced file import, account/usage metadata, client setup and policy are disclosures. Existing file consent remains explicit. No provider token occupies a rendered field.
- Use existing buttons, panels, copy blocks and typography. No custom skin, shadow, external font or new animation.
- The catalog uses a fake code and inert sign-in controls; use the linked Settings page for a real connection.

## Qualification

Protocol, cleanup, wrong-account, current-authority and recovery regressions are automated. Real browser consent, provider rotation over time and a rendered-browser check are independent evidence; the helper’s initialization alone does not establish them.
