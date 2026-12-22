A diagram in the configuration guide: a small SVG that shows how something works, drawn in the theme's own colours so it reads in light and dark.

**In ixway:** `lib/ixway_web/components/markdown.ex#block` (`figure.ix-diagram`), read by `Ixway.Docs.Diagram` from `docs/configure/diagrams/<name>.svg`.

## Usage

- A page draws one with a line of its own: `{: diagram="stage-flow" alt="…"}`. The alt text is required; it is the figure's accessible name, and it is what Ask and search read in the section's place. ExDoc reads the line as an attribute list and shows nothing.
- The file is compiled in. A missing file, missing alt text, or anything outside the grammar fails the build at the page line that draws it.
- Grammar: `svg g rect circle line path polyline polygon text tspan title`; geometry, `class`, `transform`, `text-anchor`, `dominant-baseline`, `stroke-width`, `stroke-dasharray`; `fill` and `stroke` only as `none` or `currentColor`. No colours, font sizes, styles, ids, links or scripts.
- Colour and type come from classes, so the file carries no theme of its own:
  - `d-box` — a step or input: `base-150` fill, `base-300` border.
  - `d-key` — the decision: a lime wash with a lime border (ink in light).
  - `d-quiet` — a dashed outline for something optional or absent.
  - `d-edge` — a connector; `d-arrow` its arrowhead, a small polygon.
  - `d-fallback` — the fallback path: a dashed `warning` connector. Label it in words; the colour never stands alone.
  - `d-text` — 13px text; `d-strong` for a box's title; `d-muted` 12px secondary text; `d-mono` 12px codes.
- Drawn at natural size, never scaled, so text stays at 12–13px. The `viewBox` is at most 360 units wide, so it fits a phone; a flow reads top to bottom. The guide lets a diagram use the article's padding, so a 340-unit one fits a 390px phone without scrolling. Wider than its card, it scrolls inside the card.
- Text with no class still takes `base-content`, so `d-mono` alone reads in both themes.
- No text in a colour of its own: lime is a fill or a line, never text.

## LiveView

```heex
<Markdown.content blocks={@blocks} managed={@managed} diagrams={@page.diagrams} />
```
