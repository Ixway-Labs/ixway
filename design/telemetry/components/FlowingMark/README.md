The mark carrying traffic: packets enter the left arms, cross the bridge and leave by the right arms, shrinking from dashes to dots on the way.

**In ixway:** `lib/ixway_web/components/logo.ex#flowing_mark`, animated by the `FlowMark` hook in `assets/js/flow_mark.js` (ADR-0219).

## Usage

- Only where the motion reports something measured. `rate` is an observed request rate in requests per second; 0 is a still mark. Never animate it for decoration or as a loading state: waiting has its own patterns (see Loading).
- Packets are cut out of the outline through a mask, so the mark keeps the kit's exact path and one colour. They follow the kit's construction lines and nothing moves outside the silhouette.
- 40px tall or larger, at the standard weight (stroke 5.4). Below that a packet is under 2px wide; use `brand_mark` or `wordmark`, which never animate.
- The packet rate is logarithmic in the request rate and capped at 6 a second, so a busy gateway reads as busy without the mark becoming a solid bar.
- It holds still under reduced motion (packets cleared), while the socket is down and while `paused` (packets frozen in place), and stops drawing off screen.
- Colour comes from `currentColor`; in the Traffic hub that is `primary-content` on `primary`.

## LiveView

```heex
<IxwayWeb.Logo.flowing_mark id="traffic-hub-mark" rate={@hub_rate} paused={@paused} width="44.8" height="40" />
```
