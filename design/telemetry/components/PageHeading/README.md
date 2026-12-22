The page title row: optional live dot, title, (i), the saved-view control and a scope line.

**In ixway:** `lib/ixway_web/components/dashboard_components.ex#page_heading`.

## Usage

- The title is an `<h1>`; the skin sets it in the display face (Outfit 800). One per page.
- `live` shows `ix-live` only while the page is receiving PubSub updates; it stops pinging under reduced motion and when the socket disconnects (`.phx-disconnected`).
- The `aside` slot sits beside the title (a count, a badge). Page-level controls, including the one primary action, go in the row that wraps the heading, not inside it.
- `scope` is the small line under the title (`page-scope`), in the interface face with `tabular-nums` (it is a phrase, not a value). It replaces the description sentence. Build it with `IxwayWeb.ScopeLine`, which has two forms and no others:
  - a snapshot page: `window · population · read HH:MM` — `ScopeLine.read(@filter, {@count, "request"}, @read_at)` → `7d · 1,234 requests · read 14:03 UTC`;
  - a streaming page: `live · population · updated HH:MM:SS` — `ScopeLine.live({@count, "backend"}, @now)` → `live · 12 backends · updated 14:03:07 UTC`.
  The window is the one short label (`Filters.window_short/1`: `7d`, `this month`, `Nov 2026`); the population is a grouped count with its noun, plural unless one; the time is a `<time>` element the reader's browser shows in their zone (UTC is the fallback). Between window and population go only `extra:` words (`"mine"`, a backend name, `"paused"`) and `filtered: true`. A missing count or time drops its segment, so a loading page reads `7d`. A plain string still renders, for pages not yet moved.
- The `:info` slot renders an InfoTip beside the title: a definition or caveat, not a paragraph.
- `views` (the page's `@saved_views`, from `IxwayWeb.SavedViews.Hook`) draws the saved-view control (`#saved-view-control`) beside the title: see the SavedViews card. Every page that reads its filter through the codec passes it; it has no `full_dashboard?` gate, because it admits wherever the page does.
- `ask` supplies short display context to **Search / Ask**. Pass `current_scope` so the heading can expose the chip to viewers with full dashboard access.
- The inner-block description is deprecated; it still renders while pages move off it.

## LiveView

```heex
<.page_heading
  title="Live tail"
  live
  id="tail-live"
  scope={ScopeLine.live({@count, "request"}, @now)}
  ask={%{label: "Live tail · 15m", page: "tail"}}
  current_scope={@current_scope}
  views={@saved_views}
>
  <:info label="About live tail">Requests as they settle. Newest first.</:info>
  <:aside><span class="badge badge-neutral badge-sm">{@count}</span></:aside>
</.page_heading>
```
