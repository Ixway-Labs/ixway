The accretion tree drawn: one row per level (session › agent › turn › message › block), width = billed tokens.

**In ixway:** `lib/ixway_web/components/flame_graph.ex#flame_graph` and `#flame_range`, tooltip hook `FlameTip` (`assets/js/flame_tip.js`). On the session page's Flame graph tab (`lib/ixway_web/live/session_live/show.ex#render`).

## Usage

- Each frame is its own nested `<svg class="flame-frame">` so its label clips at its own edge; every frame carries its name and a mono count (`flame-count`).
- Identity is the 1.5px `-line` border from `flame-{kind}-line`; the `-fill` only carries area. Labels are `base-content` on fills (≥6.9:1 both themes).
- States: `is-selected` (3px `base-content` border), `is-estimated` (dashed, mostly non-exact attribution), `is-unattributed` (fixed sliver on `base-100`, dashed — exists but claims nothing).
- Overhead is never a sixth hue: hatched with `flame-overhead-line` over `flame-overhead-fill`.
- An in-flight request is the striped `flame-pending` marker in `info`, fixed width (it has no tokens to claim area with). Pass `in_flight`.
- `flame_range` above it: a thumbnail of the top two levels, shaded outside the window, lime handles (ink in light). Drag is local; only release is a LiveView event.
- Tooltip (`ix-tip`): headline, mono sub, an insight sentence, and the token claim in `primary-text`. Opens after the 900ms rest the app already uses.

## LiveView

```heex
<.flame_range id="flame-range" frames={@overview} from={elem(@window, 0)} to={elem(@window, 1)} />
<.flame_graph id="flame-graph" frames={@frames} in_flight={@in_flight} />
```
`frames` come from `layout/1` and `overview/1` in the same module. A frame can link out with `frame_href`.
