A session’s requests on the wall clock, one lane per agent, with the wait before first byte split from generation.

**In ixway:** `lib/ixway_web/components/waterfall.ex#waterfall`, on the session page's Timeline tab.

## Usage

- Lanes on `flame-lane` (`base-200`), grid lines `flame-grid` (`base-300`), time axis in mono below (`ix-axis`).
- A bar is two rects, never a gradient: wait at 38% opacity, generation solid, both in the kind's `flame-*-line`. The boundary is a measured instant.
- A request that never completed gets a fixed stub with a dashed `base-content` edge — started, duration unclaimed.
- On-bar labels (`flame-on-mark`) only when the bar is wider than 3% of the session; ink on the bar colour.
- Lane labels (12rem column): child agents are prefixed `↳` in mono; request count right-aligned in mono.
- The 6px turn band sits under the lanes; clicking it pages the ledger.
- Shares `flame_range/1` with the flame graph.

## LiveView

```heex
<.waterfall id="waterfall" bars={@bars} lanes={@lanes} ticks={@ticks} band={@band} />
```
`event` (default `inspect_request`) and `band_event` (default `focus_turn`) name the LiveView events a bar and the band send.
