# Overhaul directions

The interface uses direction C, Telemetry. A and B are kept here for reference.

Three candidate directions for replacing the baseline. Each is drawn as a working dashboard fragment in the **Directions** card (toggle the theme to see light and dark). Every direction maps cleanly onto daisyUI theme variables (`base-100/200/300`, `base-content`, `primary`, status colors, `--radius-*`, `--border`), so the existing LiveView components keep working and change only through tokens plus a handful of component class edits.

## A · Switchyard — sharp and technical

The router as rail yard: precise, dense, quiet until something moves.

- **Ground:** warm paper (`#f4f3ef`) in light, graphite (`#0e0f11`) in dark. Hairline rules, no shadows.
- **Accent:** signal amber, used only for live routing activity and selection. Primary buttons are solid ink, not colored.
- **Type:** IBM Plex Sans for the interface, IBM Plex Mono for every number, id and model name — numbers become the texture of the page.
- **Shape:** 2px corners, 1px borders, tight 4px grid; tables run 32px rows.
- **Status:** green / amber / vermilion / blue, each with a glyph.
- **Why it fits:** ixway already speaks in switchyards and lanes; this makes the data the decoration.

## B · Ledger — warm and editorial

The cost report as a printed statement: calm, premium, money-first.

- **Ground:** cream (`#f6f1e7`) and warm charcoal (`#171512`).
- **Accent:** deep spruce green for actions, terracotta for highlights (savings, counterfactuals).
- **Type:** Newsreader (serif) for page titles and headline figures, Instrument Sans for the interface, JetBrains Mono for ids.
- **Shape:** 4px controls, 8px panels, rules not shadows, generous 40px table rows.
- **Why it fits:** the counterfactual-cost report is the central artifact; this direction presents spend like a financial statement.

## C · Telemetry — bold and high-contrast

Mission control: dark-first, loud signal, built for a wall screen.

- **Ground:** near-black blue (`#07090d`), with a cool light theme for daytime.
- **Accent:** electric lime for actions and live state; success moves to cyan so it never competes with the accent and stays off the red–green axis.
- **Type:** Outfit for headings and big numbers, Figtree for the interface, JetBrains Mono for data.
- **Shape:** 6px corners, chunky 1.5px borders, oversized stat figures.
- **Why it fits:** live tail and traffic flow are the emotional center; this direction makes "it's working right now" visible from across the room.

All three kept the separate categorical chart palettes (flame, replay, anatomy), to be retuned to the chosen direction's grounds.

The **Directions** card shows the three as first drawn in the original study, in their study fonts; the interface ships Outfit, Figtree and JetBrains Mono.
