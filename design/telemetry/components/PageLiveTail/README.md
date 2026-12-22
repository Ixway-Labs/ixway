Live tail with the Ask drawer open: the drawer floats over the page.

**In ixway:** `lib/ixway_web/live/request_live/live_mode.ex`, with `lib/ixway_web/live/ask_drawer_live.ex#render`.

## Usage

- Heading with the live dot and a count badge, then one compact table (`is-compact`, 32px rows) in a panel. Requests that were served elsewhere show their route with `ix-route`.
- Opening Ask keeps the table width and scroll position. The panel floats at the right on desktop and opens as a bottom sheet on mobile.
- Live mode opens from Requests and can be paused. Resuming shows how many arrivals were missed. An empty tail shows an empty state and `GetStarted`.
