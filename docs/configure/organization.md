# Organization

The organization tree says who spent what. It holds principals (people,
agents and services), units (the reporting tree), memberships that place a
principal in a unit over time, and identity claims that link what a client
sends to a principal. ixway owns this model. Keys seed it, and it is resolved
when a report is read, never on the request path.

## The model {: #model}
<!-- doc: summary="Principals, units, memberships and identity claims: the reporting model that turns a request into a person and a unit." keys="" keywords="principal unit team department membership identity person agent service tree reporting org chart" access="configure_organization" -->

Settings › Organization has one tab for each job: **Units** (the tree),
**People** (who spend belongs to, and where they sit) and **Unassigned
activity** (traffic that belongs to no one yet). Changing them needs
`configure_organization`, which owners and operators hold (see
[access](access.md)). A reader who has yet to verify a required factor sees every table and
can open any row, with every change disabled.

The tree is attribution only. Placing someone in a unit, or linking an
identity to them, grants no access to anything. Access to a unit's data is a
separate unit grant on the account (see [access](access.md)).

On the dashboard, Organization › People shows spend and activity. Returning
to the same organization-wide time window in one browser session can reuse
the report for up to 30 seconds. An open report refreshes when that interval
ends. Choose **Refresh** to read new figures immediately. The page keeps
your place in the spend map during a refresh.

Each project has its own tree. A project is an isolation boundary, not the
top of the tree.

### Principals {: #principals}

A principal is whoever the spend belongs to. Configure lists every principal
on People and names its kind:

| Kind (code name) | Is |
|---|---|
| Person (`human`) | A person |
| Agent (`agent`) | A harness or orchestrator with its own key. It may name an owning person |
| Service (`service`) | An application, or an ixway-owned identity |

A principal has a display name, an optional email or handle
(`external_ref`) and a status, `active` or `retired`. A retired principal
keeps its history and stops supplying routing defaults.

Every key gets a principal automatically, named for the key, at boot and when
the key is minted. Every application name the ledger has seen gets a
`service` principal. So on the first day the tree is flat and complete, and
nothing that carried a key is unattributed.

A subagent is never a principal. It is its parent's work inside a session.

### Units {: #units}

A unit is a node of a tree of any depth; the interface calls every node a
unit. Its kind (Organization, Department, Team or Other; `org`, `department`,
`team`, `custom`) is a label, not a
schema, so a three-level company and a nine-level one use the same tree. A
unit has a status, `active` or `retired`.

**Show AI adoption** (`roster_complete`) turns on a unit's adoption figure:
"N of M", the people in the unit and its sub-units who used AI in the window,
of everyone listed in them. ixway learns about people from the requests they
send, so it cannot count the people who send none: the M is only right once
everyone in the unit is listed under People, including those who don't use
AI yet, and only you know when that is. So the setting is off for every new
unit, and it is turned on from the unit's row once its people are listed,
never while the unit is being added. Until then adoption reads Off here and
is withheld on Workforce, because the total would be too low.

A unit can also carry a default routing profile, inherited down the tree. That
belongs to [routing policy](routing-policy.md).

### Memberships {: #memberships}

A membership places a principal in a unit from one time to another. A
principal has one primary membership at a time; the database refuses
overlapping primaries. Secondary memberships can be recorded, but no report
reads them yet, so they cannot double-count spend.

Ending a membership keeps its record. A person who moves unit keeps their old
spend in the old unit.

## Managing units {: #managing-units}
<!-- doc: summary="The Units tab is the tree as one table: members, 30 days of spend and requests and adoption, with an Edit unit dialog for name, kind and parent." keys="" keywords="units tab tree expand sub-unit add unit edit unit parent move unit retire adoption show ai adoption roster members spend requests" access="configure_organization" -->

The Units tab shows the tree as one table. Top-level units come first; the
arrow beside a unit shows or hides its sub-units, indented beneath it. A
small tree opens whole, a large one at its top level.

| Column | Shows |
|---|---|
| Members | People, agents and services placed directly in the unit now. When sub-units hold more, a second line counts them too |
| Spend · 30 days | What the unit spent in the last 30 days, its sub-units included |
| Requests · 30 days | The same window's request count, sub-units included |
| Adoption | "N of M" when Show AI adoption is on, Off when it is not, `—` when no one is listed (see [units](#units)) |

Spend is placed by the unit a person was in at each hour, so a unit's figure
is its share of the organization's, the same number Workforce shows.
`unpriced` means the unit had requests but none of them had a price.

Clicking a unit opens **Edit unit**: its name, kind and parent. **Add unit**
opens the same dialog empty.

- **Renaming** a unit renames its address, and every sub-unit's with it.
- **Changing the parent** moves the unit and its sub-units in one step.
  Members and history follow the unit. The unit itself, or one of its own
  sub-units, is refused as a parent, so the tree never loops.
- **Retire unit** keeps the unit's history. Its members stay placed until
  you move them. A retired unit can be reactivated.

Each row's menu also has **Add sub-unit…**, **View members** (People
filtered to the unit) and **Open on Workforce**.

**Show AI adoption…** in the menu asks one question with the real count in
front of you: the unit lists M people; is that everyone, including people who
don't use AI yet? If someone is missing, add them under People first. The
item is disabled while the unit lists no one. **Hide AI adoption** turns it
off again.

Placing people is done on the People tab, never here.

## People {: #people}
<!-- doc: summary="The People tab lists every principal with unit, account, identities and spend; Edit person places them and links their account and identities." keys="" keywords="people tab person add person edit person change unit move place unit sign-in account link unlink identity retire reactivate filter search" access="configure_organization" -->

The People tab lists every principal: its kind, its unit as a path
("Engineering › Platform"), the sign-in account linked to it, how many
identities are linked to it, its spend over the last 30 days and its status.
Filter by name, email or identity, by unit (or "No unit"), and by kind.
Retired principals are hidden until **Show retired** is on.

Clicking a person opens **Edit person**. **Add person** opens the same
dialog empty, with an optional sign-in account.

- **Unit.** Choosing another unit moves them from today: the membership in
  force ends now and a new one starts, so history stays with the old unit
  (see [moves and corrections](#history)). "No unit" ends the membership.
  The row menu's **Change unit…** opens just this field.
- **Retire** keeps their history resolving to them. **Reactivate** undoes it.
- **Open on Workforce** is in the row menu.

### Sign-in accounts {: #sign-in-accounts}

A person (`human`) can be linked to the account they sign in with, so My
usage shows them their own spend. One account links to at most
one person, and agents and services cannot be linked. The picker lists only
accounts not linked to anyone; **Unlink** ends the link and keeps the person
and their history. Linking is checked against the caller's authority like
every other write here, and grants nothing.

### Linked identities {: #linked-identities}

Edit person lists the identities linked to the person: each one's kind, its
value and who linked it (added manually, automatic from a key or from an
application). **Unlink** ends the link and keeps its record; the identity's
traffic from then on falls through to the next rule (see
[how identity resolves](#identity-resolution)).

**Link an identity** takes a kind and a value, for the rare case where the
identity has not been seen yet. An identity that has been seen is easier to
assign from [unassigned activity](#unassigned-activity).

## Unassigned activity {: #unassigned-activity}
<!-- doc: summary="Identities seen in the last 30 days that belong to no person, by spend; assigning one to a person makes its past and future spend theirs." keys="" keywords="unassigned activity unattributed unclaimed identity assign to person attribute claim spend last seen" access="configure_organization" -->

The Unassigned Activity tab lists identities the ledger has seen in the last
30 days that are linked to no one, by spend (unpriced last), with their
request count and when they were last seen. The Workforce page counts the
same traffic on its **Unattributed** row.

**Assign to person…** links the identity to a person you choose, or to a new
person you name. Because attribution is resolved when a report is read, the
identity's spend, past and future, counts as theirs from the next read. No
rollup row is rewritten.

A shared key's own principal does not count as owning the person behind an
asserted user. So an asserted user nobody has been assigned is listed even
when its key has a principal. Until someone assigns it, that person's traffic
lands on the key's principal. One person can therefore sit under two
principals for a while, visibly.

When the list is empty it says **All activity is attributed**.

## Identity claims {: #identity-claims}
<!-- doc: summary="A claim links one wire-level identity (key, account, asserted user, application or device) to a principal; claims attribute and never authorize." keys="" keywords="identity claim bind link release unclaimed asserted user x-ixway-user account uuid virtual key application device scim naming rule" access="configure_organization" -->

Linking an identity to a person writes a claim. A claim binds one identity a
request carries to a principal:

| Kind (code name) | Value |
|---|---|
| Inference key (`virtual_key`) | A key's id |
| Claude account (`account_uuid`) | Claude Code's account id |
| Client user id (`asserted_user`) | The client's own user claim: the `x-ixway-user` header, or OpenAI's `user` body field |
| Application (`application`) | An application name |
| Device (`device`) | A device id |

The `x-ixway-user` header wins over the body's `user` field, because it is
addressed to the gateway on purpose. Both are recorded with their source, cut
to 255 bytes. An asserted user is an attribution only. Authentication, budget
and rate limits are all settled from the key before it is read.

A claim can apply across the project, or only to traffic on one key. The
per-key form keeps two clients that assert the same user string apart.

Each claim records who made it:

- `manual`: an operator, in Settings or the admin API;
- `key_default`: the automatic principal for a key;
- `application_default`: the automatic principal for an application name;
- `scim` and `naming_rule`: reserved for importers, which are not built.

One identity is bound to one principal at a time. Unlinking a claim ends it
and keeps the record. Correcting a claim re-attributes past reports, which is
intended (see [corrections](#history)).

### Unclaimed identities {: #unclaimed-identities}

Unclaimed identities are the ones [unassigned activity](#unassigned-activity)
lists: identities the ledger has seen that no principal claims, ordered by
spend, unpriced last.

## How identity resolves {: #identity-resolution}
<!-- doc: summary="At read time each request resolves asserted user, then account, then key, then application, else Unattributed; units are taken as of each hour." keys="" keywords="resolution attribution precedence unattributed read time conservation audit history reattribute moved team" access="" -->

Nothing is attributed when a request is served. The ledger and the spend
rollups record the raw identities (key, account, asserted user, application).
A report resolves them when it is read, against the claims valid now.

For each request the first match wins:

1. the asserted user's principal;
2. the Claude Code account's principal;
3. the key's principal;
4. the application's principal;
5. otherwise **Unattributed**.

Asserted identity comes before the key, so a shared team key still
attributes to the person who used it. The key comes before the application
because a key authenticated and an application name did not. To attribute an
application ahead of its key, release the key's claim or claim both to the
same principal.

The unit is the one the principal's primary membership named **at that
hour**. Every level of the tree carries an Unattributed node and is never
dropped, so the principals plus Unattributed sum to the ledger's total.
`mix ixway.audit` checks that sum against real rows.

### Moves and corrections {: #history}

Reports are "as of the mapping now":

- **Adding or correcting a claim** re-attributes history. No rollup row is
  rewritten; the next read resolves differently.
- **Moving a person** closes one membership and opens another. Past spend
  stays in the unit they were in at the time, and new spend lands in the new
  one.
- **Moving a unit** to another parent carries its members and history with
  it, because memberships name the unit, not its place in the tree.
- **Releasing a claim** removes it from current resolution. Its traffic falls
  through to the next rule.

This is why the model sits off the request path: a correction is a row
change, not a backfill.

## Shared keys {: #shared-keys}
<!-- doc: summary="A shared key routes, rate-limits and budgets by the key and its principal, whoever used it; only attribution follows the asserted user." keys="" keywords="shared key harness routing default principal attribution divergence one key per harness budget" access="" -->

A key used by several people does three things on the key's terms, whoever
sent the request:

- **Routing defaults** follow the principal the key is claimed to, never the
  asserted user. Unless an enforced default applies, the key's own
  default comes first, then that principal's, then its unit's. See
  [routing policy](routing-policy.md).
- **Rate limits and budgets** are the key's (see [access](access.md)).
- **Authentication** is the key's.

Only **attribution** follows the asserted user, when the client sends one and
it is claimed. So a shared key can route by one person's policy while its
spend attributes to another. The routing-policy check in `mix ixway.audit`
counts how often attribution and routing name different principals.

The fix is one key per person or per harness, not a header. A header cannot
change routing: routing defaults are projected per key, off the request path.

## Importing an organization {: #importing}
<!-- doc: summary="Import… on Units previews, then applies, units, people and placements from a CSV or JSON file; it never deletes or grants access." keys="" keywords="import csv json roster file org chart bulk people units upload preview apply mix task external ref full list ai adoption retire missing" access="configure_organization" -->

On the **Units** tab, **Import…** reads units, people and their placements
from a `.csv` or `.json` file of up to 2 MB:

1. **Choose a file.** If you configure more than one project, pick one. Set
   the date the placements take effect (default today, never later). Tick **Retire people missing from full-list units**
   only if the file is the whole list. The dialog links an example CSV.
2. **Review the changes.** The counts come first, then one row per change:
   units and people to add, people to place or move, sign-in accounts to
   link. Unchanged rows are behind **Show unchanged**. Row errors are listed
   with their row number, and **Apply import** stays off until the file is
   fixed and uploaded again.
3. **Apply import.** Everything is written in one transaction, or nothing
   is. If the organization changed since the preview, the dialog shows the
   new plan to review instead.

The file stays in memory and is never saved.

The CSV header is:

```
unit_path,unit_kind,person_name,person_kind,email_or_handle,external_ref,full_list
```

- `unit_path` is unit names joined by `/`, such as `Engineering/Platform`. It
  is the only required column. A unit with no row of its own is created as
  `custom`.
- A row without `person_name` describes only a unit.
- `person_kind` is `human` (the default), `agent` or `service`.
- `email_or_handle` is an email if it contains `@`, otherwise a handle.
- `full_list` set to `true` says the file lists everyone in that unit, and
  turns on **Show AI adoption** for it.

A JSON file has `"format": "ixway.organization"`, `"version": 1`, a `units`
list (`path`, `kind`, `full_list`) and a `people` list (`name`, `kind`,
`unit`, `email`, `handle`, `external_ref`). It may carry `effective_from`.

A person is matched by `external_ref`, then by the email of their linked
account, then by an `asserted_user` claim equal to the email or handle.
Names never match. A new person needs an `external_ref`, or an email that
links an account, so the next import finds them again. Import the same file
twice and the second plan is all unchanged.

An import creates units and people, and places or moves people from the
effective date. A move closes the old placement, so earlier spend stays in
the old unit (see [moves and corrections](#history)). A new human is linked
to the one active account whose email the row names, if neither is linked
yet.

An import never deletes, renames, changes a kind, claims identities or grants
access. People in a full-list unit who are missing from the file are counted
in the preview. They are retired only when you tick the retire box.

Importing needs `configure_organization`. The access audit records each
import as `org_import`, with a `directory_write` entry for each change.

### From the command line {: #importing-cli}

`mix ixway.org.import FILE` prints the same plan and changes nothing. Run it
again with `--apply` to apply it. `--effective-from TIME` sets the effective
time, `--retire-missing` is the retire box, and `--project` takes a project
id or slug (default: the default project). The task acts as the deployment
operator.

## Remaining integrations {: #not-built}
<!-- doc: summary="SCIM and naming-rule importers remain unbuilt; account links have an editor, and routing defaults have a policy-tree editor, including project defaults." keys="" keywords="scim import naming rule csv org structure link account routing default editor policy tree admin api" access="" -->

- **Importers.** Importing an org structure, by SCIM or by a naming rule,
  would write ordinary units, people and claims with their own source. No
  importer is built.

Account links are edited on [People](#sign-in-accounts). Organization,
project, unit and person defaults have an editor on
[Routing › Routing Policy](routing-policy.md#policy-tree). Project admins can
also set their project's default under [Access › Projects](access.md#project-envelope).
