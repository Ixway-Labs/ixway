Ask: a question box that answers from ixway’s own data and its configuration guide, showing activity while the question runs and publishing the selected answer with citations when it finishes. Raw model deltas can be tool-phase narration and never appear in Answer. Terminal partial answers remain visible with their failure status.

**In ixway:** `lib/ixway_web/components/ask_panel.ex#render` (a LiveComponent), hosted by `lib/ixway_web/live/ask_live.ex#render` (`/ask`) and the sticky `lib/ixway_web/live/ask_drawer_live.ex#render`. The drawer follows current full-dashboard or Configure-only admission; it is not available to every signed-in reader on every page.

## Usage

- Ask uses the Notifications panel dimensions and floats over the page. Escape, a click outside, or the close button dismisses it.
- Inside Ask Details, context chips show what the question will carry (page, window); each can be removed. They are `badge badge-soft badge-primary` today.
- The question is `textarea ix-textarea`; Ask is the primary button and shows a daisy `loading loading-spinner` while running; status is a compact live region describing actual tool or response activity, then the terminal outcome.
- Entity ids the queries returned become mono links; invented ids stay plain text. Citations are numbered.
- Cited queries are an `ol.ix-cites`; a running query shows loading dots.
- A `docs:<section-id>` in the answer links, as the section’s title, only when a docs read returned that section; an unread one stays text. In the citations list each docs read carries a `badge badge-info` reading “doc”, with the section’s title linked in-app beside its mono id, or the words it searched for.
- Ask Details starts collapsed for each question and holds charts, result rows, specs, sources, scope and the configured ceiling. Actual model, token and cost metadata stays in accounting and audit records.
- An ungrounded answer is wrapped in a `warning` alert. Successful configuration/docs reads can ground an answer without a traffic query; grounding does not establish that the model interpreted its evidence correctly.

## LiveView

```heex
<.live_component module={IxwayWeb.AskPanel} id={@ask_panel_id} dom_id="ask-drawer-panel"
  prefix="ask-drawer" mode={:drawer} user={@user} location={@location} />
```
