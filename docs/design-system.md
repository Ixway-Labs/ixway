# Design system

ixway's operator UI uses **Telemetry**: dark first, one lime accent for
"live" and "the thing to do", status colours that always carry a word, and
dense mono data. This page tells you where it lives, how to build UI with it,
and how to change it. The decision is
[ADR-0208](adr/architecture-decisions.md#adr-0208).

## Where it lives

The repo is the source of truth. No design tool sits upstream of it.

| Path | What it is | Edited by hand? |
|---|---|---|
| `design/telemetry/README.md` | The brand book: voice, grounds, the accent, status, charts, type, shape and density. Read it before any UI work. | Yes |
| `design/telemetry/components/<Name>/` | One card per component: a `README.md` (usage, rules, the LiveView call, and the "In ixway:" line naming the real function component) and a `preview.html` (the drawn intent, as a static fragment). | Yes |
| `design/telemetry/tokens.json` | Colours per theme, spacing, borders and fonts. | Yes |
| `design/telemetry/skin.css` | Restyles daisyUI's own classes (`btn`, `badge`, `table`, `input`, `alert`, …). | Yes |
| `design/telemetry/components/bundle.css` | The `ix-*` component layer and the restyle of `flame-*`, `traffic-*`, `replay-*` and `anatomy-*`. | Yes |
| `design/telemetry/directions.md` | Why Telemetry was chosen over the other two directions. | Rarely |
| `assets/css/telemetry.css` | **Generated** from the three sources above. | **Never** |
| `assets/css/ui_engines.css` | Maps Erabi, Koyomi, Jumon, Masu, Narabe, Fude and Tayori's base styles to Telemetry tokens. No optional upstream theme is loaded. | Yes |
| `assets/css/app.css` | Hand-maintained Tailwind and daisyUI setup, `@theme` aliases and behavioural rules. Its two daisyUI theme blocks, between the `design:themes` markers, are **generated**. | Yes, outside the markers |
| `priv/static/fonts/` | Outfit, Figtree and JetBrains Mono, self-hosted (the CSP is `default-src 'self'`), with their OFL licences. Built by `design/telemetry/fonts/build.py`; never download replacements from the Google Fonts CSS API, whose subsets lack `→`. | Rarely |
| `design/telemetry/brand/` | The logo kit: outlined SVGs, PNGs, icons, usage rules and the scripts that generate them. `IxwayWeb.Logo` carries a copy of its path data, checked by `IxwayWeb.LogoTest`. | When the logo changes |
| `/dev/design` | The live catalog (dev only). It renders the real function components in both themes, beside each card's preview. | — |

ExDoc publishes the brand book and every card under **Design system**.

The component engines own keyboard interaction and rendering mechanics;
Ixway's adapters own data scope, forms, navigation and appearance:

| Surface | Component and boundary |
|---|---|
| Pickers | `Controls.picker`, `field_picker` and `CoreComponents.native_picker` use Erabi. Table and inventory filters use checkbox pickers by default. Choices within one field match any selected value. Shared filter bars wrap compact, fixed-track fields to the available width. Selected chips scroll within the field, and the Clear action keeps its space. Time windows and Cost each select one mode, and only Range shows the dollar bounds. The native select remains server-owned so dependent options, validation and existing form events keep working. `Controls.chips` uses Erabi tags. Option menus are content-sized (never narrower than the field, at most 28rem, inside the viewport) by `fitMenu` in `assets/js/picker_state.js`; labels show in full and definitions wrap to two lines under them. |
| Dates | `CoreComponents.calendar_input` and `.input` date types use Koyomi, with UTC wire values. Keep an explicit UTC label for timestamps. |
| Search and Ask | Jumon in the authenticated header. `IxwayWeb.Commands` checks current navigation and settings admission. Typing searches permitted data and prefills Ask; it does not invoke a model. Query history is disabled. |
| Product news | Notifications combines Tayori news with links to the signed-in holder’s pending MCP reviews. The `/news` page shows the same review requests alongside published updates. Only current instance operators publish through `Ixway.News`; audiences come from `NewsResolver`, never browser parameters. |
| Tables | `IxwayWeb.DataTable` adapts Masu over rows already admitted by the page. It never hands a schema or repository to the engine. Search, typed filters, sorting and column layout refine that admitted population. `Charts.table` uses the same adapter. Backend-paged LiveStreams use `DataTable.stream_table`; accounting subtotals, variable-height disclosures and live windows retain their native contracts. Temporary arrangements last for the LiveView; named views use the page's existing Saved views. |
| Reordering | Narabe in routing bands and task branches. Moves stage the existing review draft, validate the current membership and refuse cross-list copies. The Models palette retains its separate add operation. |
| Charts | Fude renders unlinked count, token and ratio bars with an exact server-formatted table for accessibility. Money, duration and estimated bars always draw natively, so a value reads the same with or without links. Linked marks, time series, flame graphs, replay/timelines, treemaps and flows keep Ixway's renderers. Published Fude 0.8 does not preserve the date labels and isolated gap points needed by our time series. |
| Canvas | Hakushi renders routing profiles and the traffic map. When the graph fits, the wheel scrolls the page. Overflowing graphs accept bounded wheel panning and empty-space drag; controls and deliberate pinch/modifier gestures zoom. The shared browser adapter delegates these gestures to Hakushi. Traffic is read-only; routing arrangement does not edit policy. Existing Inspect and Review/Save flows own those operations. |

News segments use **OR** semantics: an empty list means all readers. Use
`user:<id>` for one account, or a trusted cloud extension's current segments.
News being seen is not acknowledgement of a billing or operational notice;
delivery, durable acknowledgement and multi-organization tenancy belong to
the cloud application. This repository needs no cloud service to show news.

Browser review uses the actual authenticated pages in both themes and at narrow
widths, including Explore, Settings, tables and space navigation. The isolated
local server in `scripts/serve_ui_preview.exs` serves the normal router with
synthetic data; its loopback-only sign-in redirects to the home page.

## Building a screen

1. Read the brand book, then the card for each component you need. The card's
   "In ixway:" line names the function component to call. Call that component;
   don't copy its markup.
2. Check the component in `/dev/design` in both themes.
3. Reach for classes in this order:
   - **daisyUI** (`btn`, `badge`, `table`, `input`, `tabs`, `menu`, …). The theme and the skin restyle them, so they already look like Telemetry.
   - **The visualization classes** (`flame-*`, `traffic-*`, `replay-*`, `anatomy-*`) for those visualizations only.
   - **`ix-*`** only where daisyUI has no part: stat tiles, setting rows, steps, meters, the activity log, chips, routes, tooltips and eyebrow labels. Each one has a card.
   - **Raw Tailwind** for layout.
4. Use the theme's utilities for colour, never hex values or a new palette:
   - `text-muted` for labels, units, hints and timestamps;
   - `text-primary-text` when lime has to be text;
   - `bg-base-150` for header rows, hover and input fills;
   - `bg-route-local` and `bg-route-cloud` for the local and cloud traffic split.

   The `text-base-content/60` opacity ladder still passes contrast at `/60` and above.
5. A screen with no card is built from existing cards. If it needs a pattern
   no card covers, add the card first (see below).
6. Many tests assert on daisyUI class names. When a component gains an `ix-*`
   class, keep the daisyUI class beside it, as in
   `badge badge-warning ix-badge ix-badge-warn`.

## Where a page goes, and what it shows

The card system describes component appearance. These are the current placement
and display contracts. The historical O/R rule numbers remain useful in tests;
their original rationale is in ADR-0212 through ADR-0216.

- **Three spaces and Settings.** *Personal* shows only the viewer's own
  custody. *Organization* honours the viewer's role scope and disclosure.
  *Gateway* covers how the gateway runs. In One Space, the picker at the top of the sidebar selects the space and Home opens its overview. In All Spaces, clicking a space name opens its overview.
  In All Spaces, the adjacent chevron expands or collapses its links. The Gateway
  overview shows performance and live traffic to readers with gateway metadata access.
  Organization › Observe › Agents opens on Composition, with Skills, MCP servers,
  Network, Applications and Bill of materials as its tabs.
  Routing combines recorded decisions, route pricing, profiles and policy. Providers & Models
  includes Backends. Optimization contains Compression and Caching.
  The *Settings* link at the bottom of the sidebar opens Settings.
- **Settings opens on Setup.** Its task groups are People & Access, Data & Intelligence
  (including Model Pricing) and Instance (including Setup and MCP Changes)
  ([ADR-0248](adr/architecture-decisions.md#adr-0248)).
  Its areas, headings, tabs and paths are `IxwayWeb.Configure`; a template
  never names a group.
- **Navigation is data.** Entries, headings and icons are
  `IxwayWeb.Layouts.nav_spaces/0`, and the counts in O7 are tested there.
  Admission is by LiveView module in `IxwayWeb.AccessPolicy`; a new page gets
  an entry there, or it is refused.
- **One owning report per question, one detail page per entity.** A second
  copy of a report is a defect (O2). Every link to an entity goes through
  `IxwayWeb.Drill` (O8).
- **Drilldowns carry the scope of the clicked row.** Pass the source filter
  and the row's dimensions to the destination. The destination applies them
  to the figures and detail it shows. When it cannot answer within that
  scope, leave the drill unavailable or make the missing scope visible.
- **An entity page belongs to no space.** It opens in the space of the page
  the reader drilled from, with that entry lit, so every entity drill passes
  `via:`, and an entity page passes its own `@via` on. With no origin it
  opens under its index, or the reader's Personal list
  (`IxwayWeb.Drill.origin/3`, [ADR-0216](adr/architecture-decisions.md#adr-0216)).
- **Chart first, prose behind (i).** A heading carries a scope line, not a
  sentence. Explanations go in an `:info` slot. A panel subtitle is at most six
  words (R1, R3–R5). Longer methodology goes in `<.disclosure>`; several facts
  about one thing go in `<.fact_list>`, not a joined sentence.
- **Every table sorts and every row drills.** Use `IxwayWeb.DataTable`, or
  `sort_header` where a page keeps its own table (R9). A row is clickable as a
  whole when it holds an `a[data-row-link]`. `drill/1` and DataTable's
  `row_drill` set the marker, and `assets/js/row_links.js` turns a click
  anywhere on the row into that link. Never put `phx-click` on a `<tr>`;
  `IxwayWeb.DrillConventionTest` refuses it (R11).
- **A round trip loses nothing.** A list a reader drills out of keeps its
  sort and page in its own address (`IxwayWeb.ListState`), and a detail
  page's tabs are addressable, so Back, a reload and the `← Origin` link
  return to the same rows (`assets/js/return_links.js`).
- **Retire a page by redirecting it.** The old address redirects with its
  query kept, and stored references (saved views, analytics ids) resolve to
  the page that took it over.

What remains of the restructure is in the
[roadmap](roadmap.md#configuration-access-and-everyday-use).

### Live dashboard updates

Pass the session's `@dashboard_shell` to `Layouts.app`. During live navigation,
the header and sidebar keep their DOM nodes while Phoenix reconciles their
links, active states and permissions against the destination. The destination
owns its forms, hooks and LiveComponents. A browser hook that runs on every
patch should leave the DOM alone when its inputs already match.

Give each independently refreshed panel named inputs. For example, Overview
calls `<.adoption_panel units={@units} filter={@filter} />`. A change to an
unrelated chart can then skip the adoption panel entirely. Sort rows or build
series inside the component that consumes those inputs. Passing the whole
assigns map to a helper makes an unrelated update invalidate its result.

The dashboard render test discovers fixed paths from the authenticated router
and tabs from the Configure registry. It checks that each page mounts the
keyed shell landmarks and skips an unrelated assign change. For an entity route, call
`assert_no_page_diff(view)` in a test that has loaded a visible record. For a
polling page, exercise the unchanged-data case with the real bookkeeping assign,
as Gateway does with `assert_no_page_diff(view, timer: make_ref())`. Pair it
with a test that changes a displayed value and observes the update. When changing
the shell, navigate in a browser and check node identity as well as the active
link and controls at the destination.

### Placement and naming

Configuration has one editor per object. Workflow actions such as reviewing a
finding, saving a personal view or reconciling an invoice may stay beside that
work; they do not create a second system-settings editor. Place new settings by
the object they affect, using `SettingPresentation`'s catalogued area.

Keep paid spend, baseline savings and potentially avoidable exposure separate
by accounting basis. A work-context repository is not an access-control project.
Use one reader-facing name per concept across navigation, headings and tabs.
Data Explorer, Docs and Search / Ask are global tools. Personal account/security/theme
controls belong in the user menu. Home section remembers one of the account’s available spaces for the logo and root, defaulting to Personal.
Shared access and configuration belong in Settings.

Navigation depth is space → heading → entry → tab → detail. Keep 2–3 headings
per space with at least two entries per heading, at most eight entries per space
or Configure heading and six tabs per entry. Agents is the one entry at six;
Settings areas keep at most five. Detail pages are not nav entries.
One concept keeps one icon/name; icons describe subjects rather than chart types.
For a new page, state its owning question, persona, data scope/disclosure,
compatible measures, entity drills and any workflow/configuration writes.

Material configuration changes stage a draft and review scope/diff before Save.
Use the existing shared review path. An explicitly immediate reversible switch
needs a visible “saves immediately” label. Whole topology documents belong only
in Instance's import/export, not another editor.

### Information density and chart choice

Use a chart for a distribution, trend, hierarchy or flow, with an accessible
table available through `viz`. Indexes stay tables. The measure must support
the encoding: additive parts can stack; ratios and percentiles cannot. A donut
has at most six additive parts and a total; longer rankings use sorted bars.
Use lines for time, histograms for distributions, flame/icicle for conserved
hierarchies, a named-baseline waterfall/bullet for comparisons
and meters for limits. Keep exact values available.

**Subtract before adding.** A change that adds a visible element (a panel,
tile, line of copy or badge) should remove, merge or collapse another on the
same view, or say in review why the view needs more. Prefer making an
existing element answer the question — a delta inside a tile, a drill on a
row, a reason inside an empty state — over a new one beside it. This is a
general rule, not a counter; new pages and real gaps still get what they need.

One view/tab has one KPI row, at most five tiles and one hero. Hints use at most
four words or a period delta. Detail headers have at most three badges; put
other facts in counted Properties, and show long label sets as three plus a
remaining count. Readiness gaps are a count/status with detail on demand.
Never repeat the same fact in several panels.

Every number carries its population, time window and freshness, in the scope
line or explanation. Use `money/1`; absence is `—` with unpriced coverage,
never an invented zero. Estimates carry provenance. Unknown table values sort
last. Explain any table that cannot sort with the existing annotation.

Default analytical windows are seven days without changing the page's traffic
population. Use async reads and shaped skeletons for first paint; keep the old
answer under the pending indicator during refresh. Ask receives only context
the current reader could rerun; selected entities/filters must retain scope.
Empty states name why they are empty — `filtered`, `window`, `none_yet`,
`pending`, `withheld` or `none` — and give a title of at most eight words,
at most one short sentence and one next action in the `:action` slot. A
filtered empty offers Clear filters; one that merely found nothing in the
window does not send the reader to reconfigure anything. Animate observed
change only, and stop under disconnect/reduced motion.

### How each measure is shown

A measure's name, contents, precision and drawing follow the measure and the
shape of its data, never the page. New and changed views follow this section.
Views that predate it are brought into line by the
[roadmap](roadmap.md#configuration-access-and-everyday-use) row, which also
names the shared pieces still to build.

A view has one subject and one primary reader. Record both beside the page's
navigation entry (`subject:` and `reader:` in `IxwayWeb.Layouts`, or on the
area in `IxwayWeb.Configure`); do not write them on screen. The readers are
`:individual`, `:lead`, `:finance`, `:operator` and `:admin`, after
[who Ixway serves](architecture.md#purpose-and-audiences). Titles, tabs, column labels and
subtitles are nouns ("Spend by model"), never questions; an (i) label and a
confirmation dialog may ask. A subject that already has a view
gets a change of scope there, not a second view. One stated exception: the
Library tab under Findings is a reference of finding definitions, not a
measure view, so it keeps its own tab beside the page whose terms it defines.
Lead with the reader's unit:
dollars on Organization Overview, People and the Money pages; tokens on the
Agents tabs and entity pages, except Network and Applications, which have no
token measure and lead with volume; time and volume in Gateway. When fewer than half
the requests in scope are priced, the token tile takes the hero and Spend
stays as a labelled subtotal with its coverage.

| Measure | Name and contents | Format | Drawn as |
|---|---|---|---|
| Tokens | **Input** includes cache reads and writes. **Uncached input** excludes both. **Cache read**, **Cache write**, **Output** (reasoning is a stated subset). A total without the input/output split carries its qualifier ("Attributed tokens", "Billed tokens"), never a bare "Tokens". | `1,234,567` in tables and details; `1.23M` in tiles and chart centres with the exact value on hover | One tile, value `in → out`, hint: cache-read share. Token types as one tier bar in the order above. By dimension: the breakdown panel. |
| Paid money | **Spend** for a population; **Cost** for one session or run. Waste is a named part of Spend and is drawn solid. | `$1,234.50`, `<$0.01`, `−$12.30` | Hero tile with period delta; breakdown panel; stacked bars over time |
| Unit money | **Cost** of one request or turn, or a per-request average; price per million tokens | `$0.0474`, smallest shown `<$0.0001`; `$0.075 / 1M`, never rounded to cents | Detail header and table column |
| Money not paid | **Saved** (measured against the declared baseline), **Avoidable** (estimated exposure), **API-equivalent** | As money, with its basis word in the label and a measured / estimated / mixed marker | Saved: baseline waterfall. An estimate has a dashed outline in charts and around figures, never the solid fill of recorded spend. Dashed always means "not a recorded figure": estimated, unattributed or unfinished. |
| Volume | Requests, sessions, turns, people | `1,234` in tables; `1.23k` in tiles | Tile; stacked bars over time; sorted bars for a ranking |
| Latency | **TTFT** (qualified Added or Upstream), **Duration**, **Wait**, each with its statistic: "TTFT p50". A mean appears only on a live readout and is named. | `DurationText`: `412ms`, `1.5s`, `1m 30s`; throughput `12.3 tok/s` | p50 tile with p95 in the hint; line over time; histogram. A live readout states its span. |
| Rate | Share, hit rate, error rate, adoption | One decimal, `63.4%`; delta `+12.3% vs previous` only when both periods are fully measured (for money, fully priced) | Tile; line over time; meter for part of a whole |
| Limit | Budget, quota (subscription quota included), rate limit, capacity, always as used of limit, never as remaining (a source that reports remaining is shown as 100 − remaining) | `$412.00 of $500.00 · 82.4% used`; a quota known only as a percent, `82.4% used`; `· soft` where the limit does not stop traffic; unknown used `— of $500.00 · —`; no limit `$12.00 · No limit` | `Charts.meter` (`size={:compact}` in a table cell). Warn at 80%, over at 100%, no other thresholds; the fill is capped, the text is not. |
| Status | One vocabulary per entity type (`IxwayWeb.StatusVocabulary`): request outcome, backend **health** (healthy / degraded / failing, error rate only), run outcome (OK / Error / Not set), job and queue state, billing document state, provider connection state, routing attempt. Load is a limit and is drawn as a meter. Lifecycle (ready, draining, paused) and categories (engine, provider, kind) are a neutral chip. One request's outcome is stated as a fact ("Last request failed 14:03 UTC · 502"), not as a status. | Glyph and word; an unknown value is neutral and humanised | `<.status_badge kind={…}>`; `<.chip>` for lifecycle and categories; `<.last_failure>` for the fact. Colour marks outcome only: ✓ ok, ↷ consequence, ✕ failure, ◌ in flight. |
| Time | Reader's zone with a UTC fallback; relative only on live rows and freshness stamps. A session's own timeline defaults to elapsed time. | `TimeText` | Scope line and one identically named column per list |

A breakdown of one measure by a dimension is one panel everywhere: a donut
with a centre total for up to six additive parts, sorted single-colour bars
beyond that, the remainder pinned as "other", unpriced rows last, a table
behind the Chart/Table switch and a Cost/Tokens switch where both exist. Every
breakdown on a view follows this rule, so two of them differ in form only when
their part counts fall either side of six. A treemap is for a
real hierarchy such as unit → person, and the flame graph for one session.

Colour has a fixed meaning for token tiers, local versus cloud, status, flame
node kinds and recorded versus estimated. In a breakdown by model, provider or
project, the view assigns colours once to its largest entities and every panel
on that view that draws parts in colour (donuts and stacked trends) reuses
them; ranking bars stay one colour. Across views colour is not an identity, so
the label is always shown. Local versus cloud has one indicator, `<.route_chip
side={:local | :cloud}>` (a swatch and the word); a side that is not known is
its own neutral `—`, never folded into cloud. `route-local` and `route-cloud`
belong to that chip and the Gateway traffic map, and are never a generic fill.

A value has one of these states and one form for each: priced or measured;
a priced subtotal with a `+N` unpriced badge; `UNPRICED` when usage is known
and the price is not; a measured zero (`0`, `$0.00`); `—` when nothing was
measured or reported; pending dots while it is arriving; "withheld" when
scope or disclosure hides it; and "No limit". Do not append a unit to a
missing value. A total that leaves out unknowns says so beside the figure and
links the excluded rows.

The scope line reads `window · population · read HH:MM`; a streaming page
reads `live · population · updated HH:MM:SS`. Its time uses the same
`TimeText` form as the rest of the page, with the zone labelled. Every window
control is the shared picker: its presets plus a custom date-and-time range.
Presets belong to the space: 1h/24h/7d in Gateway, 24h/7d/30d in Organization
and Personal, and 7d/30d plus a month picker that opens on the current month
on the Money pages. The Requests, Sessions and Turns lists open under more
than one space, so they offer 1h/24h/7d/30d everywhere. Sibling tabs of one
entry share a skeleton, presets and freshness wording. The Personal and
Organization overviews keep their own tiles, because their readers differ; a
measure both show uses the same name and format. Each list shows a measure
under the same column name, in the same order and format.

Reviewers hold what a scan cannot: a fact said once, and the lead unit.

## The rules the tests enforce

`test/ixway_web/design_rules_test.exs` fails the build on each of these, and
names the file and line:

- **No requests off-origin.** CSS loads nothing from another host, resource
  tags in templates load nothing from another host, and every `@font-face`
  points at a file in `priv/static/fonts/`.
- **Lime is never text on a light surface.** Bare `text-primary` is refused in
  templates; use `text-primary-text` or `text-base-content`. The light-theme
  overrides for `link-primary` and `outline-primary` must stay in place.
- **Nothing below 12px**, in templates or in the source CSS.
- **No new shadows.** Only the flash toast and dialogs float. Existing uses are
  held to a per-file ceiling.
- **Every animation stops** under `prefers-reduced-motion: reduce` and under
  `.phx-disconnected`.
- **One KPI row, at most five tiles and one hero.** Every `ix-stats` row is
  counted as written (a tile under `:if` counts). Rows that swap a tile by
  lead unit are listed with their reason.
- **Every status shows a word.** A literal `ix-badge` carries text, and every
  request outcome has a label.

`test/ixway_web/display_rules_test.exs` holds the presentation rules as
ratchets: each file has a recorded count that may only fall, and a failure
names the file, the line and the shared function to use. It refuses, outside
the shared module that owns each: `Calendar.strftime` (use `TimeText`); a
literal `ms` after a value (`DurationText`); private digit grouping
(`delimit/1`, `Metric`); a hand-built `… ago` (`TimeText.ago/2`); stat-tile
markup or a private tile component (`<.stat>`); a hand-built meter
(`Charts.meter`); a formatter whose `nil` clause returns "Unknown",
"Unavailable", "not reported", "unmeasured" or "n/a" instead of `—`; a
per-million price spelled by hand (`Metric.rate/2`); a title, label, heading
or summary that is a question, except in a confirmation dialog, an (i)
popover, a disclosure or a form prompt; a title, tab, column label, subtitle
or heading that opens with Who, What, Where, Why, How, Which or When; and a
retired measure name ("Tokens in", "Known spend", "First byte" …) as a label
or column header. The scanners are narrow by design, so reviewers still hold
the forms they do not read.

Three more ratchets hold the money, formatter and absence rules. One flags a
dollar sign written beside a value (`"$" <>`, `"$#{…}"`, HEEx `${…}`) outside
`Metric`, `DashboardMetrics` and `Charts.TimeSeries`. Use `Metric.money/2`,
`Metric.signed_money/2`, `Metric.rate/2` or `<.money>`. One flags a private
`defp` formatter by name (share, percent, bytes, ago, timestamp, money_text and
similar) in live views and components; aliases of shared formatters, input
parsers and CSS widths are allowed. One flags `|| 0` on a token, cost or usd
field in a live view or component, because a missing value stays `nil` and
prints `—`.

Three more hold the number, colour and chart-fit rules. A stat tile's figure
goes through `<.money>`, `<.metric_number>`, `<.token_count>`, `<.duration>`,
`percent/1` or a `Metric`, `DurationText` or `TimeText` formatter; raw
interpolation and `delimit/1` (the table form) are counted. The flame palette
and `route-local` / `route-cloud` appear only in the components that own
them and the Gateway traffic map. A chart on a page sits inside `<.viz>` or a
breakdown panel; sparklines, meters, tier bars and the traffic map are exempt.
Every chart component also requires a `unit` (`:none` for a unitless chart).

`IxwayWeb.NavRegistryTest` holds the navigation registry: every entry, tab
and off-nav page names a subject and a reader, subjects are unique within a
space, labels are nouns, and Turns and Price approvals stay out of the
sidebar.

Reviewers still hold that lime is never a data series.

## Changing the system

- **A token** (a colour, spacing, radius, border or font file): edit
  `design/telemetry/tokens.json`, then run `MIX_ENV=test mix ixway.design.build`.
  Commit the source and both generated files together.
  `Ixway.Design.BuildTest` (part of `mix test`) fails when a generated file has
  drifted from its sources; `mix ixway.design.build --check` runs the same
  comparison.
  - `type.families` and `type.groups` (the type scale) are documentation only.
    The type scale itself lives in `app.css`'s `@theme` block and in `bundle.css`.
- **A component's look:** edit `design/telemetry/components/bundle.css`, or
  `design/telemetry/skin.css` for a daisyUI class. Then rebuild as above.
- **A new component:**
  - Add `design/telemetry/components/<Name>/README.md` and `preview.html`. Copy an existing card's shape, including the `<!-- @dsCard group="…" -->` first line of the preview, which the catalog groups by.
  - Add its `ix-*` rules to `bundle.css`, rebuild, and build the function component.
  - Fill in the card's "In ixway:" line and give the component a section in the catalog.
- **A behavioural rule** (a JS state, `.phx-disconnected`, a page-specific
  layout fix) goes in `assets/css/app.css` outside the generated markers.

Component cards document shipped behavior. The static previews illustrate the
visual treatment. Update a card alongside its component. The [roadmap](roadmap.md)
owns planned changes and their acceptance criteria.
