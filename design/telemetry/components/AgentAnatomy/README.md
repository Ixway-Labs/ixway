One agent up close: how its time split between states and tool families, what it is doing now, and a tape of recent events.

**In ixway:** `lib/ixway_web/components/session_replay.ex#anatomy` renders the empty frame inside the replay; `assets/js/session_anatomy.js` fills it under the `SessionReplay` hook.

## Usage

- The bar splits time by state (`anatomy-wait`, `-reason`, `-write`, `-compose`, `-you`) then tool family (`-look`, `-change`, `-run`, …), with 2px gaps on `base-200`. Never red — red means an error.
- Every segment has a key below with its share (`anatomy-key`, interface face, `tabular-nums`).
- "Now" line names the current state and the last tool in bold.
- Tape: newest first, mono time and who, bold tool; error rows set the tool in `error`.
- The canvas heartbeat reads `--anatomy-*` as literals (hex), which is why those tokens stay plain hex.

## LiveView

```heex
<section data-replay-anatomy class="grid gap-3" hidden>
  <div data-anatomy-bar class="anatomy-bar"></div>
  <div data-anatomy-keys class="flex flex-wrap gap-x-4 gap-y-1"></div>
</section>
```
The server renders the structure only; the hook owns everything inside it (`phx-update="ignore"` on the replay frame).
