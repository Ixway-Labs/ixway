# See who spent it

The **People** page answers "who spent it, and what for?" It starts at the
organization and drills into units, then people and agents. Every level sums
to the ledger. Open **Organization › Observe › People** (`/workforce`).

**Who can do this:** an account that reads aggregates and holds **Identify
people in reports** (`people_read`): an organization-wide role, or a Finance
or Leader account scoped to a unit. Of the presets, only Leader and Platform
operator hold it by default; grant it to an Owner, Finance or Security admin
who needs it. A unit-scoped account sees its own units only, never the
unattributed remainder.

**What you need first:** an organization tree with people placed in units,
and labeling for purposes and session shapes. Labels land minutes after
traffic. See [why is this page empty](why-is-this-page-empty.md) and
[organization](organization.md).

<figure class="ix-shot"><img class="ix-shot-light" src="images/people-org-level-who-light.webp" alt="Organization › Observe › People at the organization level: the Tokens, Spend, Requests, Sessions and Waste tiles, the Spend by work map split by person, and the Spend by person table listing units and the unattributed remainder with Active, Requests, Unpriced, Spend, Input, Output, Share and Saved vs baseline columns." width="1440" loading="lazy"><img class="ix-shot-dark" src="images/people-org-level-who-dark.webp" alt="Organization › Observe › People at the organization level: the Tokens, Spend, Requests, Sessions and Waste tiles, the Spend by work map split by person, and the Spend by person table listing units and the unattributed remainder with Active, Requests, Unpriced, Spend, Input, Output, Share and Saved vs baseline columns." width="1440" loading="lazy"></figure>

## Drill down {: #drill}

1. Open **People**. The organization level shows.
2. In **Spend by person**, choose a unit. Its page shows the same panels for that unit.
3. Choose a person or agent in that unit.
4. **Check:** the breadcrumb shows the path, and the URL carries
   `org_unit=` or `principal=`, so you can share the view.

Use the window and the **Person**, **Unit** and **Work repository** filters
as on any report page. **Work repository** needs captured-content access.

## Read a level {: #read}

| Tile | Meaning |
|---|---|
| **Spend** | Cost of this scope's requests, with the unpriced count beside it. Like Spend, it labels any estimated part and requests at $0.00 by pricing policy |
| **Requests** | Requests in the scope |
| **Sessions** | Conversational sessions only |
| **Waste** | The scope's priced waste; see [find waste](find-waste.md) |
| **Saved vs baseline** | The scope's saving against its baseline; see [measure savings](measure-savings.md) |

Each tile compares with the previous window of the same length. An unbounded
window, or a figure unknown on either side, shows no change. **Spend** and
**Saved vs baseline** show a change only when no request is unpriced in either
period, because two partial totals compare only the requests that happened to
have a price. **Saved vs baseline** shows its change like the others, and no
longer carries the unpriced count; that stays on **Spend**.

| Panel | Shows |
|---|---|
| **Spend by person** | Child units, the people and agents placed directly here and, at the organization, the unattributed remainder. They sum to the total |
| **Spend by work** | Organization and unit levels only: spend as nested blocks of units and people, their work, and the sessions that did it. A hatched session shipped nothing |
| Summary tiles | **Recurring** (tasks from [recurring work](find-work-to-automate.md#recurring-work)), **Top purpose**, **Shapes** and outputs |
| **Adoption** | Active members against the roster. Percentages wait until every unit here has a complete member list |

A person or agent level adds **Spend by model**, **Session composition**,
**Recent sessions**, **Recent outputs** and **Identity**, the claims that
placed requests on this person.

The coverage line says how many turns carry labels and how many sessions
have summaries. Purpose and shape figures cover labeled traffic only.

## The privacy gate {: #privacy}

Three settings on **Settings › Data & Privacy** decide whether People may
name a person. They apply to every viewer, Owner included.

| Setting | Default | Effect here |
|---|---|---|
| **Show individual people** (`insights.individual_level`) | On | Off: no person rows or person pages. A row reads "N people not shown — individual level is off" |
| **Minimum visible group size** (`insights.min_group_size`) | 1 | Above 1: a unit with fewer active people folds into its parent's total, with a row saying "… below the floor of N — shown in the total above, not as rows". Person rows and pages are withheld too, since a person is a group of one |
| **Show narratives on person pages** (`insights.individual_narratives`) | Off | Off: session purposes and output titles are withheld beside a named person. Activity, shape and outcome still show |

Suppression hides rows, never money: folded spend stays in the total above
the table. A link to a person the gate refuses shows the organization with a
note, such as "Person pages are off (insights.individual_level) — showing the
organization instead."

To change the gate you need the Data & Privacy capability
(`configure_privacy`): Owner or Security admin. See
[person-level visibility](data-and-privacy.md#person-visibility).

## If it's empty {: #empty}

- **Everything is in the unattributed row:** keys and identities are not
  linked to people. See [identity resolution](organization.md#identity-resolution).
- **"Live labeling is disabled":** purposes and shapes stop growing until a
  labeling backend is chosen. See
  [labeling backend](intelligence.md#labeling-backends).
- **Adoption shows no percentage:** turn on **Show AI adoption** for each
  unit with a complete member list, under **Settings › Organization**.
- **No person rows:** the privacy gate withholds them.
- **"Not in the tree":** the unit or person was retired or belongs to
  another project.

## Related {: #related}

- [People, projects and keys](people-projects-and-keys.md)
- [See what you spent](see-what-you-spent.md)
- [Find work to automate](find-work-to-automate.md)
- [Data and privacy](data-and-privacy.md)
