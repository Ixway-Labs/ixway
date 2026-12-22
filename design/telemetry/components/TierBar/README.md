One token total split into its four billing tiers, in a fixed order and fixed colours.

**In ixway:** `lib/ixway_web/components/dashboard_metrics.ex#tier_bar`, imported everywhere as `<.tier_bar>`.

## Usage

- The tiers are always Uncached input, Cache read, Cache write, Output, left to right. Their colours are `flame-message`, `flame-block`, `flame-agent` and `flame-turn` (the `-line` values), checked for colour-vision separation in both themes. A tier never changes colour or position, so the bar reads the same in a tile and in a table row.
- Segments are separated by 2px of the surface beneath, and a tier with any tokens keeps at least 3px so it stays visible beside a much larger one.
- `size={:compact}` is the bar alone at 10px, for a table cell. The default is 16px with a legend that names all four tiers and gives each count compact, with the exact count on hover.
- In a table cell the bar fills the cell and never narrows below 90px; give the column a width (`w-36`, say) so rows line up. The row's own cells carry the counts in full grouped digits.
- `heading` adds a line above the bar: the name on the left (a backend, a model) and the reported tiers' sum on the right, compact with the exact count on hover. Use it for one bar per subject stacked in a panel. When a tier was not reported the sum's hover says it covers the reported tiers only. A table row names its subject already, so a table cell leaves `heading` off.
- The bar is one image for assistive technology. Its name states every tier with its count and share ("Token tiers: Uncached input 1,200 (12.0%), …"); `label` replaces "Token tiers". Each segment and legend entry has the same line as its `title`.
- Shares are of the reported tiers' sum, to one decimal.
- A tier that was not reported is not zero. It draws no segment, reads `—` in the legend and "not reported" in the accessible name. With no tier reported the component is a single `—`.
- A measured zero draws no segment and keeps its `0` in the legend. With every reported tier at zero the track is drawn empty.
- Use it for token types only. A breakdown by model, person or key is the breakdown panel.

## LiveView

```heex
<.tier_bar
  id="session-tiers-bar"
  uncached_input={@fresh_input}
  cache_read={@cache_read}
  cache_write={@cache_write}
  output={@output}
/>
<.tier_bar id={"tiers-#{row.id}"} size={:compact} uncached_input={row.fresh} cache_read={row.read} cache_write={row.write} output={row.output} />
```
```heex
<div class="grid gap-3">
  <.tier_bar
    :for={b <- @backends}
    id={"backend-tiers-#{b.id}"}
    heading={b.name}
    size={:compact}
    label={"#{b.name} token tiers"}
    uncached_input={b.uncached_input}
    cache_read={b.cache_read}
    cache_write={b.cache_write}
    output={b.output}
  />
</div>
```

Each tier is an integer, a float, a `Decimal` (a database sum) or nil; it is rounded to whole tokens. Pass Uncached input, never total Input, as the first tier: the four tiers add up to everything billed.
