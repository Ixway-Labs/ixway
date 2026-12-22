What the page shows when the LiveView socket drops or the process restarts.

**In ixway:** `lib/ixway_web/components/layouts.ex#flash_group` (`#client-error` and `#server-error`).

## Usage

- An `ix-conn` toast in the bottom-right corner with a spinner and one sentence on what it means for the reader. The copy is pinned by tests:
  - client error: "Lost connection. Reconnecting…" (red warning edge);
  - server error: "Your last change may not have been saved" then "This page hit an error and reloaded. Check your last change before you continue." (error edge, `is-server`). The server toast does not hide on reconnect, because that is when the reader needs it.
- The card's older line, "nothing you saved is lost", is not used. It contradicts what happens to unsaved input.
- While disconnected, `#main-content` dims (`ix-stale` values on `.phx-disconnected`) and the live dot stops pinging. The spinner in the toast holds still too: all motion stops when the socket is down.
- No modal and no blocking overlay: the last data stays readable.

## LiveView

```heex
<div id="client-error" role="alert" class="toast toast-top toast-end z-50" hidden
  phx-disconnected={…} phx-connected={…}>
  <div class="ix-conn"><span class="ix-spinner" aria-hidden="true"></span>
    <b>Lost connection. Reconnecting…</b></div>
</div>
```
