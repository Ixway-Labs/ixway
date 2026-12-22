Live inference destinations: local deployments left, cloud providers right, ixway as the hub, with flow along each active wire.

**In ixway:** `lib/ixway_web/live/traffic_live.ex#render`, the `traffic-*` classes in `assets/css/app.css`.

## Usage

- Canvas: `traffic-canvas` dot grid at 20px on `base-200`, scrolling sideways inside `ix-scroll-x`.
- Hub: solid `primary` block (`traffic-hub`) holding the flowing mark (see FlowingMark), never the typed name, with the waiting count in the interface face with `tabular-nums` below it — the one lime object on the page. The mark moves at the settled request rate across every destination over the last 10s, so it is still when nothing settles and frozen by Pause.
- Wires are `base-300`; an active destination adds `traffic-flow-line` in `route-local` (cyan) or `route-cloud` (blue). Motion only for observed activity; paused by `data-paused="true"` (the Pause button), on socket disconnect, and under reduced motion.
- Nodes: `base-100` cards, a lit dot (`traffic-node-lit`) when serving, idle dot `base-300`. Hover/focus/selected draws the node's route colour as its border.
- The overview stays at 544 SVG units high, with six compact destinations per page. Search matches pool/connection names, routing profile, provider/product and ownership scope; it preserves normal page order as live counts change. Returning from a pool keeps the search and overview page. Full labels remain in each node's accessible name and tooltip.
- When a page has only local or only cloud destinations, the gateway uses the empty side and destination cards widen to show more of each name.
- Select a stacked pool to shift the gateway left and break out its individual connections. The focused map keeps six connections per page, with live in-flight, waiting, recent settlements and quota. Selecting a member keeps the pool open; All destinations or Escape returns to the overview. Map/list and Pause retain the focused pool.
- Connection activity covers all routes through that connection, including other pools. Membership does not establish per-pool attribution. Only observed in-flight or recent activity animates a branch; unknown quota stays unknown. Expanding a pool is a brief spatial transition, disabled under reduced motion.
- Captions are mono uppercase at +0.08em (`traffic-caption`); the batch queue wire is dashed.
- Node and hub meta lines (`traffic-muted`) are phrases, so they are in the interface face with `tabular-nums`. An engine id inside one stays mono (`traffic-id`).
- Filters above the canvas (destination type, display) are `ix-window` groups of `aria-pressed` buttons. They are not in a form, which is why they can be.
- First load shows `ix-skel` placeholders.

## LiveView

```heex
<div id="traffic-flow" data-paused={to_string(@paused)}>
  <div class="ix-window" role="group" aria-label="Destination type">
    <button id="traffic-filter-local" aria-pressed={to_string(@filter == "local")}>Local</button>
  </div>
  <div class="traffic-canvas ix-scroll-x overflow-x-auto"><svg class="traffic-map">…</svg></div>
</div>
```
