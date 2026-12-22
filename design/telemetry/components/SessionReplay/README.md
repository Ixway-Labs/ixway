Replays a session: agent cards on a stage, the story of what happened beside it, and a scrubbable track below.

**In ixway:** `lib/ixway_web/components/session_replay.ex#replay` with `assets/js/session_replay.js` (hook `SessionReplay`). Shown on the session page's Replay tab.

## Usage

- Header strip `replay-now`: the clock in `primary-text` mono, then counts and cost in mono.
- Stage on the `ix-canvas` dot grid. Cards are 236px `base-100`; each agent sets `--agent` to a `replay-model-N` colour (by first use, never red). `is-active` draws the agent colour as border plus a soft ring; `is-done` fades content and shows ✓ in `success`; `is-fault` uses `error`.
- A "graph" / "cards" switch on the stage chooses between the agent graph and the cards.
- Tool line: `›` idle, `◐` running (agent colour), `✕` error (`error`).
- Story rows: mono time, sentence, mono meta. `is-current` gets a 3px agent-colour bar; failovers are `warning` with ↷; future rows are 45% opacity.
- Track: per-request bars in model colours, the playhead in `primary` (ink in light), tool errors as `error` ticks, failovers as `warning` dashes under the axis.
- Play is the primary button; speed is a secondary `join` group.
- An opened agent has a visible **Back to all agents** outline button in its
  panel header. It returns to the graph or cards at the current playhead. Hide
  it only for a session with one agent.

## LiveView

```heex
<SessionReplay.replay :if={@view == "replay"} />
```
The server renders the empty frame only. The hook owns everything inside (`phx-update="ignore"`); the data arrives as a `replay_data` event.

## Money, exits and the moment

- **Money.** Every agent card, the header strip and the single-agent heartbeat show a running cost in mono. An unpriced request is absence: the figure is `—` (muted, no colour) until something priced has run, and an unpriced request is never summed as $0. Its hover says how many are left out. The heartbeat gains a Cost lane under Context: each priced request as dark as it was dear, unpriced requests drawn as nothing.
- **Exits.** Story rows, routing and failover events, and tape entries end in a `↗` (`replay-exit`) to their turn, request or call. The href is built by `IxwayWeb.Drill` and carried in the payload; the browser never builds a link.
- **The moment.** The playhead second and the focused agent are written to the address as `?t=<seconds>&agent=<id>` with `replaceState` (debounced on seek, throttled during playback). Loading such a URL opens that agent at that instant, paused. Ask reads the location, so it is told the moment too.
- **Instructions.** The instrument carries no instructional prose; one (i) beside the cast header holds it.
