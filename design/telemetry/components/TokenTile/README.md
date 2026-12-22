One tile for a token total: input → output, with the cache-read share of input under it.

**In ixway:** `lib/ixway_web/components/dashboard_metrics.ex#token_tile`, imported everywhere as `<.token_tile>`. It is a `stat/1` tile; everything the Stat card says about grids, tones, drilling and the (i) applies.

## Usage

- The label is "Tokens", because the figure carries its own input/output split. A total without that split is not this tile: it is a Stat labelled "Attributed tokens" or "Billed tokens" (`IxwayWeb.Terms.measure/1`).
- `input` is **total** input: uncached input plus cache reads and cache writes (`Ixway.Pricing.total_input/1`). Never pass a provider's raw `input_tokens`, which excludes cached tokens for some providers and includes them for others.
- The figure is `in → out`, each side compact (`48.7M → 1.31M`) with the exact count on hover and keyboard focus.
- The hint is the cache-read share of input to one decimal, `86.0% cache read`. It is left off when no share exists: cache read unknown, input unknown or input zero. A measured zero reads `0.0% cache read`.
- Unknown is never zero. An unknown side reads `—` and keeps its arrow (`— → 1.31M`); with both sides unknown the figure is a single `—`.
- One token tile per scope. Token types (uncached input, cache read, cache write, output) are drawn with the TierBar beside or under it, not as more tiles.
- Exact grouped digits (`1,234,567`) belong in tables and details, through `<.token_count>`; the compact form is for tiles and chart centres.

## LiveView

```heex
<div class="ix-stats">
  <.token_tile
    id="overview-tokens"
    icon="hero-hashtag"
    input={@summary.total_input}
    output={@summary.output}
    cache_read={@summary.cache_read}
  >
    <:info label="About tokens">Requests with no reported usage are not counted.</:info>
  </.token_tile>
</div>
```

Attributes: `input` and `output` (required; integer, `Decimal` or nil), `cache_read` (for the hint), `label` (default "Tokens"), `id`, `icon`, `tone`, `href`. Slot: `:info`.
