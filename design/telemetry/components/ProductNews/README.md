The Notifications bell in the authenticated header shows product updates and pending MCP reviews.

**In ixway:** `IxwayWeb.NewsBell` and `Tayori.Components.news_panel` in `IxwayWeb.Layouts.app`; `IxwayWeb.NewsLive` at `/news`. Base styles inherit Telemetry through `assets/css/ui_engines.css`.

## Usage

- The bell’s accessible name includes unread updates and pending reviews. An empty panel reads “You're all caught up!”
- The panel opens beside the page, with a list of titles and summaries. Opening an entry shows its body. Escape goes back, then closes; the close control remains named.
- Use the same fonts, grounds, borders and action accent as other Telemetry surfaces, in both themes. Read on narrow screens without page overflow.
- Reader audiences come from current server authority. Opening the panel marks news seen; never describe that as acknowledgement of a billing or operational notice.
- `/news` holds the archive and the instance operator's publication form. Publication is a checked operation, independent of whether a form is visible.
