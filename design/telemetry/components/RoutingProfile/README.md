Edit a routing profile: what it did, how it chooses, and its models by quality class (ADR-0249 decisions 2 to 4).

**In ixway:** `lib/ixway_web/components/routing_setup_components.ex#profile_editor` (with `#profile_list`, `#pipeline_strip` and `#status_word`), hosted by `lib/ixway_web/live/configure/routing_area.ex#tab` and driven by `IxwayWeb.Configure.RoutingProfiles`.

## Usage

- **The pipeline strip** (`ix-pipeline`, one `ix-pipeline-step` per router step) reads seven days of recorded decisions: Named by, Candidates, Strategy, Floor, Session pin, Dispatched. Each step has a label, a mono count and up to three sub-lines. The Strategy step takes `is-warn` (a warning border) when an Enforced profile decided under half its requests, and an `alert-warning` sentence above the strip says so in words.
- **Strategy cards** are `ix-options is-row` of `ix-option` radios, one per shipped strategy. The **Compare strategies** disclosure opens for a new profile and shows the selected strategy and readiness when collapsed (ADR-0248 decision 5). Cards follow `Catalog.display_order/0` (Stage first, Declared order last). Each card carries a readiness `status_word` badge ("Available", "Available with limits", "Needs options", "Needs setup"), an "experimental" neutral badge where `Ixway.Gateway.Routing.Catalog` says so, the first reason it cannot decide, and a "Guide" link to its section of the configuration guide. A card that cannot decide is still selectable: Shadow is how it warms up.
- **The options form** under the cards is generated from the chosen strategy's `options/0`: a class is a segmented Light/Standard/Frontier, an enum of up to four is segmented, a longer one a select, a bound a `Controls.number`, a judge a searchable picker. An option a gateway-wide setting overrides shows the `ix-tag is-override` "overrides profile option" tag and a link to Routing › Advanced, where those gateway-wide settings live.
- **Quality-class bands** (`ix-bands`, `ix-band`): Light, Standard, Frontier, top to bottom, the order of every class control in the app, each with its role for a two-class strategy ("starts on", "escalates to") in `ix-band-role is-role`. Models are `ix-target` rows inside `ix-band-models`: grip, global rank (`data-rank`, rank 1 in lime), the model in mono, then local or cloud and "enabled / priced / healthy" facts as words (`ix-fact is-warn` for a problem). The minimum-quality line (`ix-floor`) sits above its band with the segmented control; the bands over it are below the minimum, dashed (`is-below`), and read "not used: below minimum".
- Drag reorders only within a band (Narabe pointer and keyboard engine); Earlier and Later buttons (↑ ↓) are the keyboard path. A drop from another band is refused: a class changes in Model specs.
- **Task lanes** (`task_lanes/1`, Task intent's `tasks` option, in place of a generated field): one bordered lane per task with its Name (mono) and one-line Definition inputs, a status badge in words ("Ready", or "Needs a fix" with the strategy's own refusal in `ix-readiness-needs` under it) and a Remove button; then a multiple model picker over the profile's primary models (fallback reserves are not offered) and the lane's models as `ix-target` rows in `ix-targets ix-band-models`, rank 1 in lime, with ↑ ↓ and ✕ (remove). A lane model the profile no longer has stays, marked "not a profile model" (`ix-fact is-warn`), until removed. The reserved `subagent` task is drawn last as **Sub-agent requests**, with no name or definition field. "Add task" and "Add sub-agent lane" are outline add buttons under the lanes. Drag reorders within one lane (Narabe with the task index, sending a versioned `profile_task` move); a row from another lane is refused. The component reads only its assigns and every edit is a `profile_task` op (`RoutingProfiles.edit_tasks/4`), so a different front end can drive the same edits.
- Every control stages into the page's draft; the review bar saves. There is no per-editor Save.
- **List | Flow** in the profile header opens the form or the flow with **All profile settings** on demand (`?view=flow`); see the RoutingFlow card. The list is the default. A profile row also has a direct Flow link.
- **Fallback models** are two searchable pickers after the model bands: Safety refusal and Provider unavailable, each Off by default. Pick from the profile's models and keep at least one primary. Model rows say "fallback only" and name the triggers; those reserves stay out of strategy readiness and ordinary ranking. The help and review explain cross-provider submission, behavior in Shadow, pre-content limits and potentially billed refusal usage with unallocated totals (ADR-0266).

## LiveView

```heex
<IxwayWeb.RoutingSetupComponents.profile_editor
  editor={@profile_editor}
  can_edit={@can_manage_configuration}
  staged={staged?}
  models={RoutingProfiles.model_options()}
  judges={RoutingProfiles.judge_names()}
/>
```
