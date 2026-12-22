One setting: label, effect, scope, state, the control, who changed it, and its history.

**In ixway:** `lib/ixway_web/live/configure/setting_row.ex` (`IxwayWeb.Configure.SettingRow`: `page/1`, `groups/1` and the private `setting_row/1` and `feature_readiness/1`). The control is the one the setting's declaration names (`Ixway.Operator.SettingControl`), drawn by `IxwayWeb.Controls`.

## Usage

Every row has the same anatomy (ADR-0248 decision 4):

- **Head:** the label, then the state tags that apply, then an (i) for help past one line.
- **Guide:** in the head, a quiet `link link-hover text-xs text-muted` "Guide" (`#setting-<key>-guide`) to the guide section that explains the key (`Ixway.Docs.for_key/1`). A key the guide does not explain has none. It stays on the row, never in the menu.
- **⋯ menu** (`#setting-<key>-menu`, RowMenu), last in the head: "Reset to default" (`#reset-<key>`, when a saved value is in force; it stages a reset), "History" (`#history-<key>-toggle`, when the setting has changes) and, for a document setting, "Show example" (`#example-<key>-toggle`). On the topology the reset reads "Discard saved topology and use config files", as a danger item. A row with none of these has no menu.
- **Effect:** one line in muted text (`ix-setting-help`).
- **State tags**, each a word, never colour alone:
  - `ix-tag is-changed` "changed": a saved value overrides the default.
  - `ix-tag is-restart` "applies after restart" (warning).
  - `ix-tag` "managed by environment" or "managed by your host" — the control is disabled.
  - `ix-tag is-override` "overrides profile option" in `primary-text`, on a gateway-wide routing override that is set.
- **Who changed it and when** (`ix-setting-meta`): "Changed Oct 26, 21:45 UTC by …", from the setting's newest `SettingChange`.
- **Control:** right column, with the declared bounds under it in mono ("1–1440 minutes"). Changes stage into the page's review draft; a row saves nothing itself. The staged value and an undo action remain visible until review/save or discard.
- **Disabled with a reason:** a row the viewer may not change renders its control disabled, with one line under it (`ix-setting-blocked`, lock icon): "Set by IXWAY_… in the environment", "Managed by your host", "Needs Gateway configuration", "Sign in again to edit". It is said before the click, not in a flash after it. The server still refuses a forged event.
- **History** (`ix-details ix-history`, `#history-<key>`, shown from the ⋯ menu): the setting's five most recent changes, newest first — when, who, before → after in the control's own terms (on/off, "2 minutes", "32 MiB", "No limit") — with Restore on each, and "current" on the change in force. Restore is a checked write through the same authority, assurance and revision checks as Save; restoring a reset entry resets.
- History Restore remains an immediate confirmed checked write, separate from the draft; Reset to default stages into it.
- The row shows no raw key, source label or environment variable name: the state tags say where the value comes from, and a pinned row's blocked line names its variable.
- Dirty: the `data-dirty` attribute `SettingsNavigation` sets gives a 3px `warning` bar and a faint warning wash, and shows `ix-setting-dirty`, "● unsaved".
- `ix-advanced` folds secondary settings under "Advanced …".
- Narrow: when its group is narrower than 600px the row stacks its control under its label (a container query on `ix-group`), so a row never overlaps itself at 390px or beside the Ask panel.

## LiveView

```heex
<SettingRow.page area={@area} tab={@tab} groups={@page_rows} scope={@current_scope} />
```
Keep the `settings-row` class and `data-setting-row`, which `SettingsNavigation` reads; `ix-setting` goes alongside. Each row carries `data-control` naming its control.

## A composed setting editor

Where one choice decides which other settings apply, an editor draws those settings as fields rather than rows, and shows only the fields of the chosen option. Settings › Intelligence › Labeling's "How labeling runs" is the one so far (`lib/ixway_web/live/configure/labeling_setup.ex`, `IxwayWeb.Configure.LabelingSetup.setup/1`).

- **Group:** `ix-group ix-labeling-setup`, headed by `ix-labeling-head` (a title and one line of what the feature does).
- **Field** (`ix-labeling-field`): a setting form with a row's head (`ix-setting-label`, state tags, Guide), its one-line effect (`ix-setting-help`) and the declared control, without scope, history or meta. It stages like a row (`stage_setting`), keeps `#setting-<key>` so search and deep links land on it, and marks `data-dirty` with a 3px `warning` border and an "unsaved" tag. Undo unstages it.
- **The choosing field** comes first, as a `Segmented` control. The fields below it follow the page's draft, so a change of choice shows its fields before Save.
- **Note** (`ix-labeling-note`): one muted line for a choice with no fields ("Nothing is labeled…") or a fact about one (the key it runs on, with `ix-tag is-ok` "active" or `ix-tag is-warn` "missing").
- **A cost warning** sits inside the field it is about: a daisyUI `alert alert-soft alert-warning`, or `alert-error` for the strongest, that starts with the word for the class ("Standard model:", "Frontier model:") and then says what it costs. It never disables Save; the review dialog repeats it as the setting's consequence.
- A field for a setting the choice does not use is not rendered at all, and its saved value stays. Say in the review dialog's consequence that it is kept and unused.

