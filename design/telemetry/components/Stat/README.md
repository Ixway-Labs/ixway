A tile with an uppercase label, an oversized figure and a note.

**In ixway:** `lib/ixway_web/components/dashboard_metrics.ex#stat`.

## Usage

- Grid with `ix-stats` (auto-fit, `space-grid` gap).
- One `tone={:hero}` per page at most — the number the page exists for (spend, live rate). It adds `ix-stat-hero`: lime in dark, ink with a lime figure in light. The other tones (`:positive`, `:warning`, `:danger`) colour the figure's text.
- A tile with `href` drills: the whole tile is the link, and a tile with a `:note` slot stretches its link over itself so the note's own links still work.
- `delta` (`%{value: "+12%", direction: :up, good: :up}`) is the change against the previous period, in `ix-stat-note` with `.is-good` / `.is-bad`. The glyph and the signed value are always drawn; colour only says whether the direction was the good one, and a flat delta is neither.
- The `:info` slot puts an InfoTip in the tile's corner, outside a drilling link.
- `hint` is the note under the figure (`ix-stat-note`), in the interface face with `tabular-nums`. Absence is `—` with a hint saying nothing was measured.
- A count in a tile is compact with the exact value on hover and keyboard focus: `<.token_count count={n} compact />` for tokens (it keeps `—` for unknown and the pending dots), `<.metric_number value={n} />` for any other count (`kind={:money}` for money, or `<.money amount={x} compact />`). In a table cell or a detail, a count is full grouped digits: `<.token_count count={n} />` for tokens, `delimit/1` for other counts. Input and output together are the TokenTile, not two tiles.
- A figure that is not paid spend names its basis: `basis={:measured}` puts the BasisMarker beside the label (Saved), and `basis={:estimated}` or `:mixed` (or the shorthand `estimated`) also draws the tile with a dashed border (`ix-stat-est`), so an estimate never looks like recorded spend. Pass `estimated` to the `<.money>` inside it too.
- **Lead unit.** On a dollar-led page (Organization Overview, People, the Money pages) `lead_unit(requests, priced: n)` (or `unpriced: n`) says which tile is the hero: `:spend` while at least half the requests in scope are priced (exactly half included), `:tokens` when fewer are. Then the TokenTile takes `tone={:hero}` and Spend stays a plain tile showing the priced subtotal with its `+N` badge and its coverage in the hint (`31.0% priced`). Unknown or zero counts keep Spend in the lead. The catalog shows both rows.
- Panels and tiles keep `rounded-box`, and a drilling tile keeps its `hover:bg-base-200/60`; tests assert both.

## LiveView

```heex
<.stat label="Spend" href={~p"/spend"} tone={:hero} hint={@hint} delta={%{value: "+12%", direction: :up, good: :down}}>
  <:info label="About spend">Priced requests only.</:info>
  {money(@spend)}
  <:note>vs Claude-only {money(@saved)}</:note>
</.stat>
```

The two lead-unit rows. Assign the lead where the summary is read (`assign(socket, :lead, lead_unit(summary.requests, unpriced: summary.unpriced))`), not in `render/1`:

```heex
<%= if @lead == :spend do %>
  <.stat label="Spend" tone={:hero} hint={"#{percent_of(@priced, @summary.requests)} priced"}>
    <.money amount={@summary.cost_usd} unpriced_count={@summary.unpriced} compact />
  </.stat>
  <.token_tile input={@input} output={@output} cache_read={@cache_read} />
<% else %>
  <.token_tile tone={:hero} input={@input} output={@output} cache_read={@cache_read} />
  <.stat label="Spend" hint={"#{percent_of(@priced, @summary.requests)} priced"}>
    <.money amount={@summary.cost_usd} unpriced_count={@summary.unpriced} compact />
  </.stat>
<% end %>
```
