The organization’s traffic and spend over the selected window.

**In ixway:** `lib/ixway_web/live/overview_live.ex#render`.

## Usage

- The filter bar sets the scope for the figures, charts and drill-down links. The summary figures come first, with Spend as the hero figure.
- Spend share and Spend over time stack on narrow screens. At the `xl` breakpoint, the share panel takes one third of the row and the trend takes two thirds.
- Spend share uses a donut for up to six chart entries and ranked bars for longer lists. Both offer a table.
- An unpriced window shows the coverage message and omits empty spend charts. The business-unit disclosure, adoption, request volume and model table follow.
- A reader without organization reporting sees links to their permitted project reports.
