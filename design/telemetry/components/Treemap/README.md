Parts of a whole, nested: blocks sized by value, split into groups, filled with the items that make them up.

**In ixway:** `lib/ixway_web/components/treemap.ex#treemap`, drawn on People (`/workforce`) by `lib/ixway_web/components/spend_map_components.ex#spend_map`.

## Usage

- Up to three levels. A block (`is-depth-1`) has a header with its name and figure; a group (`is-depth-2`) has a smaller two-line header; an item is a cell.
- Areas are values, laid out squarified, largest first. Positions are percentages of the frame, so text keeps its CSS size at any width and the 12px floor holds. A narrow frame stretches the rectangles; areas stay proportional.
- A cell shows its name and figure only where they fit at the drawn size (container queries in `bundle.css`). The full lines are in the hover and focus readout (`FlameTip`), never only in the cell.
- Colour is the categorical `flame-*` scale for the five largest categories, `flame-overhead` for the rest, including project and person splits; residual groups (overhead, unplaced, unknown) remain neutral. The legend names every colour drawn.
- A hatched cell is a different *kind* of item, never a sibling hue: on the spend map, a session that shipped nothing. The legend says what hatching means.
- A block's header opens its level (a link); a group's header zooms the frame to that group (`zoom`, with `block` and `group` values); a cell links to its entity. Cells inside a block are not tab stops: the table behind the Chart | Table toggle carries the same figures.
- Always inside an `IxwayWeb.Viz`, so the figures are one click away as a table.

## LiveView

```heex
<Treemap.treemap id="spend" nodes={@nodes} label="Spend by unit and work" empty="No spend in this window" />
```
`nodes` is `[%{id, value, label, sub, tone, hatched, href, link, zoom, tip, children}]`; see the moduledoc.

The People spend map opens an overflow cell into its group and provides a paginated list of every session, including sessions too small to draw. Person grouping links to that person’s scoped overview.
