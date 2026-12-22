A session page: identity, a stat row, a view switch, then the flame graph or waterfall.

**In ixway:** `lib/ixway_web/live/session_live/show.ex#render`.

## Usage

- The heading reads "Session" with the live dot; beside it the asserted key and the harness. Under it, one line gives the request count, start time and cost.
- Above the views: filters, the session summary, and the `ix-stats` rows (billed tokens, cost with the counterfactual, requests, failovers).
- The view switch is a daisy `tabs tabs-border` strip with `role="tablist"`, below the summary on purpose (a code comment explains: the summary is the frame all views are read in). Its views are Flame graph, Timeline, Replay and Billed. They are `patch` links with `aria-selected`, because they are real ARIA tabs of one page. This is not `PageTabs`.
- The Flame graph tab shows `flame_range` and `flame_graph`; the Timeline tab shows the waterfall. They share one range-selector window.
