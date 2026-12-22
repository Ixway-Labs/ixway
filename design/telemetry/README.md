ixway is an LLM router where the traffic is the product. Its operator UI is a Phoenix LiveView dashboard of live tails, spend, routing decisions, flame graphs and session replays. **Telemetry** is its visual system: dark first, loud signal, built to be read from across the room. When traffic is flowing, the screen should make that obvious.

## Content fundamentals

- Write like an instrument, not a marketer. Labels are nouns ("Spend", "Live tail", "Routing"); explanations are one plain sentence in the subtitle or hint.
- Always lowercase `ixway`.
- Absence is an em dash `—`, never `0` or `0.0%`: "nothing was measured" and "measured zero" are different facts.
- One precision per quantity: shares to one decimal (`63.4%`), tokens digit-grouped in tables (`18,940`) and compact in tiles (`1.23M`, exact on hover), money `$4,812.40`, the cost of one request or turn to four places (`$0.0474`), latency as `412ms` or `1.5s`. The full table is "How each measure is shown" in `docs/design-system.md`.
- Model and provider ids verbatim in mono: `anthropic:claude-haiku`, `ollama:qwen3`. A route reads `requested → served`.
- No emoji. Status glyphs are mono text and always sit beside a word: `✓` ok, `↷` fallback, `✕` failure, `◌` in flight.

## Visual foundations

**Grounds.** Three steps: `base-200` page ground → `base-100` panels, tiles, tables → `base-150` header rows, hover, input fills. `base-300` is hairlines only. Dark uses neutral charcoal for the page, panels and inset surfaces. Light uses cool greys.

**Text.** `base-content` for everything that matters; `base-content-muted` for labels, units, hints and timestamps. Both meet 4.5:1 on all three grounds in both themes. In Tailwind markup that is `text-muted` (an alias of `--base-content-muted` in `assets/css/app.css`; there is no `text-base-content-muted`). The other aliases are `bg-base-150`, `border-line-strong`, `text-primary-text`, `bg-route-local` and `bg-route-cloud`. New code uses `text-muted`. The existing opacity ladder still holds under Telemetry: `/60` and above pass (≥4.78:1 everywhere); `/30`–`/50` are decoration only.

**The accent.** `primary` is electric lime `#c8f031`, the same in both themes, with `primary-content` ink on it. It means "the thing to do" or "it's live": the primary button, active nav, the live dot, the hero stat, the selected row's bar, focus rings in dark. Use it once or twice per screen. When lime has to be *text*, use `primary-text` (lime in dark, olive `#4a6600` in light). Never set lime text on white. In light, every lime fill gets a `base-content` edge.

**Status.** `success` is cyan, not green, so it never competes with lime and stays off the red–green axis. `warning` red is for consequences (fallback, failover, budget). `error` is for failures. `info` blue is for in-flight work. Every status carries its glyph and a word. Fills use the matching `*-content` text.

**Charts.** `route-local` (cyan) and `route-cloud` (blue) split traffic. The categorical `flame-*`, `replay-model-*` and `anatomy-*` scales carry over unchanged from the shipped app (validated for colour-vision deficiency). In flame graphs the `-line` border is the identity channel and `-fill` only carries area. `flame-overhead` is always hatched. Replay never uses red for a model. Every `-line` value meets 3:1 on `base-100` in both themes; five light values were darkened slightly from the shipped palette to get there (noted on each token).

**Visualizations.** Canvases (traffic, replay stage) sit on a `base-200` dot grid (`ix-canvas`). Chart chrome is quiet: `base-300` grid lines, a `line-strong` baseline, ticks in 12px mono `base-content-muted`. Hover shows an `ix-tip` with a bold headline, a mono subline, and the measured claim in `primary-text`. Lime is reserved for the playhead, range handles and the traffic hub, never a data series, so "live" and "data" never get confused. A histogram leaves an empty bin at zero height. An unattributed frame is a dashed sliver, and an unfinished request is a dashed stub. The component cards describe the behavior available in the application.

**Type.** Three faces, one job each, all self-hosted in `priv/static/fonts` and built by `design/telemetry/fonts/build.py`. Outfit (`--font-display`) for headings and figures: `title` 800, `heading` 700, panel and dialog titles, the brand line, and `figure` and `figure-xl` 800 (stat values, the donut centre, error codes, step numbers). It shares the drawn wordmark's single-storey a and straight y. Its default digits are not equal width, so every figure sets `tabular-nums`. Figtree (`--font-sans`) for the interface and for every phrase, meta lines included. JetBrains Mono (`--font-mono`) for values a reader could copy (ids, models, timestamps, table numbers, code), for `label` eyebrows (uppercase, +0.08em), table headers and status glyphs. A count inside a sentence is Figtree with `tabular-nums`, not mono. Numbers are always `tabular-nums`. `body` 15px is the workhorse; nothing below 12px. ixway's Tailwind scale is shifted up one pixel, so `text-xs` is 13px.

**Shape.** One corner everywhere: `radius-field` = `radius-box` = 6px; `radius-selector` 4px for badges and chips. Every edge is `border-width` 1.5px. No shadows except the floating flash toast and dialogs. Panels separate by border on ground.

**Density.** `row-height` 36px (32px compact for the live tail), `control-height` 36px (30px small), tiles pad `space-tile-y` × `space-tile-x`, grids gap `space-grid`, page pads `space-page`.

**Motion.** Motion marks observed activity only: the live dot's ping, traffic flow, replay edges. Every animation stops under `prefers-reduced-motion` and when the LiveView socket disconnects.

**Focus.** `focus-width` 2px solid `primary`, offset 2px, in dark; `base-content` in light, where lime is 1.3:1 on white.


## Settings and onboarding

- **Forms.** The control follows the value's type, declared beside the setting rather than chosen per screen (ADR-0248): a toggle for on/off, never a select; a segmented control for two to four fixed options; a select for five to seven; a searchable picker for more, or for any list that grows with the deployment; a chip select for several of a set. A count carries its unit and a "No limit" switch where it has no ceiling, a duration or a size a unit select, money an exact amount and period, and a secret is picked from the vault. A slider only where the page shows the effect while dragging. Every change saves through one review, toggles included: nothing takes effect on its own. Editing stages a draft for the page; the `ReviewBar` at the bottom of the page counts it and offers Discard, Review and Save, and the review dialog lists each change as before → after. A row has no Save of its own. Put the consequence of a choice in help text under the control; a destructive or wide-reaching one (retention, raw capture, re-authentication, anything that applies after restart) is also said again in the review dialog, declared beside the setting rather than in a template. A lapsed sign-in is verified inside the review dialog, and the draft is saved after it, never lost. History's Restore is the one immediate write a row keeps: a deliberate one-click undo. Every control has a visible label; a control the reader may not change is disabled and says why on its own row, not in a flash after the click. These controls use the Telemetry skin and `IxwayWeb.Controls`. All select sizes share the Erabi bridge; multiple choices and free strings use its chips. Date inputs use Koyomi. The native form values and Review/Save workflow remain authoritative. `ix-option` cards replace a select in one place: choosing a routing strategy.
- **Setting states are tags, not colours alone.** "changed", "applies after restart" (warning), "managed by environment" and "managed by your host" (neutral, control disabled), "overrides profile option" (`primary-text`). Unsaved edits get a warning bar and "● unsaved".
- **Say what exists, not what's possible.** Done steps and readiness strips state the concrete thing ("ollama-mac · 4 models", "Requested · awaiting accepted evidence").
- **Secrets are shown once** and framed as such (`ix-copy-secret` with a "shown once" badge). Never re-display a secret.
- **One primary per screen**, on the step the reader is on.
- **Sensitive changes** show `ix-reauth` before the reader edits, not after a failed save.


## Layout and responsive

- **Desktop shell:** a 14rem sidebar beside the page column, which has a 52px header (menu button below 64rem, Ask, user menu) and 24px page padding. Content runs full width. Page grids are `ix-stats` (auto-fit, 200px minimum) and, where a page has the panels for it, a `minmax(0,2fr) minmax(0,1fr)` two-column grid whose columns stack independently.
- **Ask:** the panel floats over the page and uses the Notifications panel’s desktop frame and mobile bottom sheet.
- **Below 64rem:** the same header with a menu button, drawer navigation, one column at 16px padding, the hero tile full width and other tiles two-up. Tables and canvases keep their widths and scroll sideways with an edge fade.
- **States:**
  - loading uses skeletons the size of what's coming;
  - refreshes keep the old data under a sweep bar;
  - a dropped socket dims live regions and says so in a toast;
  - errors get the full error page.

  See the cards under **States** and **Pages**.

## Iconography

Heroicons via the existing `hero-*` Tailwind plugin, outline, `size-4` in nav and buttons and `size-5` in flashes, always `currentColor`. Status uses the mono glyphs above, not icons. **The logo** is the Shortest x mark in a lime chip beside the drawn wordmark in the sidebar and top bar (`IxwayWeb.Logo.brand_mark/1` and `IxwayWeb.Logo.wordmark/1`), and the stacked lockup where there is room around it, the sign-in and error pages (`IxwayWeb.Logo.lockup_stacked/1`). All are inline SVG in `currentColor`, always one colour. Keep half the mark's height clear around it; the floors are 16px for the mark, 96px wide for the horizontal lockup and 64px for the stacked one. The wordmark is drawn, not typeset; never retype `ixway` in a font where it belongs. The artwork, icons and usage rules are in the logo kit, `design/telemetry/brand/` (its README).

## Working with the system

- `docs/design-system.md`: how to work with the system.
- `mix ixway.design.build`: regenerates `assets/css/telemetry.css` and the two theme blocks in `assets/css/app.css` from `tokens.json`, `skin.css` and `components/bundle.css`. `mix ixway.design.build --check` fails on drift.
- `/dev/design`: the live catalog of every card, in both themes (dev only).

In short: daisyUI classes and the visualization classes (`flame-*`, `traffic-*`, `replay-*`, `anatomy-*`) stay and are restyled by the theme and `telemetry.css`; `ix-*` classes are added only where daisyUI has no equivalent. Fonts are self-hosted from `priv/static/fonts`, because the CSP allows only `'self'`. Each card links to its implementation under **In ixway**.
