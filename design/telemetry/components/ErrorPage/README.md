The 404 and 500 pages.

**In ixway:** `lib/ixway_web/controllers/error_html.ex#error_page`, rendered by `lib/ixway_web/controllers/error_html/404.html.heex` and `500.html.heex`.

## Usage

- On the `ix-canvas` ground, centred:
  - the stacked lockup (`IxwayWeb.Logo.lockup_stacked/1`), linking home, 24px clear above the code;
  - the code in the wide figure face (`ix-errcode`, Outfit 800), middle digit in lime;
  - a one-line title: "Page not found" (404), "Something failed on the gateway" (500);
  - one sentence on the likely cause;
  - one action, "Back to the dashboard" (primary).
- Keep this copy. Tests pin it, and "Nothing routes here" from the card's first draft is not used.
- Never show a stack trace.
- These render a full HTML document with no app layout and no LiveView, so they need only `app.css` and `theme.js`.

## LiveView

```heex
<.error_page status="404" title="Page not found" message="Nothing lives at this address. …" />
```
