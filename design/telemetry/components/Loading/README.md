How waiting looks: skeletons for first load, a sweep bar for a refresh, a spinner on the button that caused it.

**In ixway:** the pending-work rules in `assets/css/app.css` (`phx-click-loading`, `phx-change-loading`, `phx-submit-loading`), and `ix-skel` placeholders such as those in `lib/ixway_web/live/traffic_live.ex#render`.

## Usage

- First paint of an async read: `ix-skel` shapes the size of what's coming (label, figure, rows), with an `sr-only` "Loading…" for screen readers. Never a centred spinner on an empty page.
- A form that is changing or submitting keeps its data and runs the existing sweep along its top edge. A clicked `.btn` shows the rotating `hero-arrow-path` icon.
- Under reduced motion and `.phx-disconnected`, skeletons, spinners and bars hold still (one rule in `app.css` covers `.ix-skel`, `.loading`, `animate-*`).

## LiveView

```heex
<div class="ix-stat"><span class="ix-skel is-label"></span><span class="ix-skel"></span></div>
```
