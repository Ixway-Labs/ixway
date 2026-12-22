A small (i) that reveals a short definition or caveat in a popover, instead of a sentence on the page.

**In ixway:** `lib/ixway_web/components/dashboard_components.ex#info`.

## Usage

- Explanations live behind (i), never inline (display rule R3). `page_heading`, `panel` and `stat` each take an `:info` slot that renders this beside the thing it explains; use `<.info>` directly for a table header or a field.
- The button is a real `<button>` named by the required `label` ("About unpriced requests"), so a screen reader never meets an unlabeled icon.
- It opens on hover, on keyboard focus and on tap, and closes on Escape, on blur and on a tap elsewhere. The popover is `popover="manual"`, so it renders in the top layer: no table's `overflow-x-auto`, panel's corners, setting row or dialog clips it. `assets/js/popovers.js` opens it and places it against the button (the same placement as RowMenu); there is no hook.
- `align={:start}` hangs the popover rightwards from the button (a title); `align={:end}` leftwards (a right-hand header or tile corner). It opens below the button, flips above near the bottom of the viewport, and is kept inside the viewport sideways.
- Being in the top layer, an open popover sits above everything, the sidebar and its drawer included.
- Keep the text to a sentence or two, 13px, in the same voice as the page. It is for definitions, methodology and caveats, one concept per (i).
- No shadow: a `line-strong` border on `base-100`, the same as `ix-tip`.

## LiveView

```heex
<.panel title="Spend" subtitle="By model · 7d">
  <:info label="About unpriced requests">
    Requests whose model has no price are counted, never costed.
  </:info>
  …
</.panel>

<.info label="About cache reads" align={:end}>Tokens served from the provider's prompt cache.</.info>
```
