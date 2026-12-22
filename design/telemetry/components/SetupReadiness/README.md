What a gateway still needs to route, price and report: a readiness list, the path to a first priced request, and recent changes with Restore.

**In ixway:** `lib/ixway_web/live/configure/setup_area.ex` (`IxwayWeb.Configure.SetupArea`: `readiness/1`, `first_request_path/1`, and the private `progress/1` and `recent_changes/1`), on Settings › Setup. The rows come from `Ixway.Setup.Readiness`.

## Usage

- **One row per thing the gateway needs** (`ix-setup-row`), in three columns: the state, what is true now, and where it changes.
  - **State** (`ix-setup-state`) is a glyph and a word, never colour alone: `✓ Ready` in `success`, `↷ Needs attention` in `warning`, `◌ Not set` muted. The row carries `is-ready`, `is-warn` or `is-unset`.
  - **What is true now:** the title, then one sentence in muted text that says the fact, not the setting ("6 models unpriced, so their spend shows as —"). A "How this works" link to the docs section ends it.
  - **Where:** one link to the one place that changes it, named as the sidebar names it ("Routing › Profiles →"). At most one action button sits before it ("Load prices", "Open profile"), outlined, never primary.
- Rows needing attention come first, then rows not set, then ready ones. A row shows only when the viewer may open its place; a role sees its own part of the gateway, and the count reads against what it sees.
- An action the viewer may not take renders disabled with its reason under it (`ix-setting-blocked`, lock icon), as a setting row does.
- **Progress** (`ix-setup-progress`): a full-width green panel with the ready count and one segment per row, ready first, then attention, then not set.
- **The path** (`ix-setup-path`): the steps from a new installation to a first priced request. Each is `✓` done, `↷` next (one at a time) or `◌` to do, with a screen-reader word beside the glyph. A step that is not done may carry a short note ("— 6 models unpriced").
- **Recent changes** (`ix-setup-changes`): area and setting, before → after in the control's own terms, who and when. Restore undoes a change: it puts back the value the change replaced, through History's checked Restore. Only a key's newest change, while it is still in force, offers it.
- At phone width the columns stack: the state above the sentence, the action and the place below it.

## The compact checklist

Above an area's tabs, the same anatomy as a compact checklist: Settings › Intelligence's (`lib/ixway_web/live/configure/intelligence_readiness.ex`, `IxwayWeb.Configure.IntelligenceReadiness.checklist/1`), shown on every tab.

- `ix-setup ix-readiness-list`, a `<details>`. The head is its `<summary>`, keyboard-reachable, with a mono `+`/`−` marker: it names the list, gives the overall state as a glyph and a word, and counts it ("Readiness · ↷ Needs setup … 3 of 6 ready"). It stays at phone width.
- **Open while anything is not ready, collapsed once everything is.** All ready, the summary reads "✓ Ready · Intelligence fully configured" and the list renders closed. The template sets `open` only while something is not ready, and `data-open-key` names what is not ready, so a feature that breaks later reopens it. A patch never closes it on a reader who opened it (ADR-0174).
- One row per feature, in setup order rather than by state. The words are **Ready** (`✓`), **Needs setup** (`↷`, it was chosen and something it needs is missing) and **Off** (`◌`, by choice or default). Off says what the reader goes without ("Sessions show no summary or outcome").
- A row that is not ready ends with its fix: a link to the field on the tab that holds it ("Allow session summaries →"), or, when the fix is one of ixway's own role keys, an outlined "Create the … key" that stages it in the page's draft.
- **Where a link lands:** `SettingsNavigation` opens the disclosures around the field, scrolls to it and marks it `data-sought` for 2.4 s: a static `warning` outline, faded only where motion is allowed.

## LiveView

```heex
<IxwayWeb.Configure.SetupArea.readiness rows={@setup.rows} />
<IxwayWeb.Configure.SetupArea.first_request_path steps={@setup.path} />
<IxwayWeb.Configure.IntelligenceReadiness.checklist rows={@readiness} can_manage={@can_manage} />
```
