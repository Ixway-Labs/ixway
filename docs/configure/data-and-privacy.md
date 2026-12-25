# Data and privacy

Data & Privacy decides three things: which request and response bytes ixway
keeps, how long it keeps them, and who may be named in what it derives from
them. Settlement extracts usage, prices it and walks block identities from the
bytes in hand. Background jobs later derive threads, attribution, cache truth
and findings; some measurements need retained content or provider enrichment.
Retention affects both what can be read later and what can still be derived.

Labeling and Ask, which send content to a model, are separate permissions on
the [intelligence](intelligence.md) page. Who may open and change this area is
on the [access](access.md) page.

## What ixway keeps {: #what-is-kept}
<!-- doc: summary="The three things ixway can keep about a request: identities, stored blocks and raw bodies, each governed separately." keys="" keywords="storage blocks bodies metadata identity what is stored" access="" -->

A settled request leaves up to three kinds of record, and each has its own
control.

| Record | What it holds | Governed by |
|---|---|---|
| Identities | Block hashes, lengths, positions, roles and sections; a tool block's name, call id, error flag and spawn-brief hashes; the ledger row with available usage and pricing, and what the provider's response said served it: model, response id, configuration fingerprint and service tier; the MCP servers a request declared to its provider, as label, URL origin, transport and whether credentials were sent | Independent of capture permission. Billing-history pruning removes request detail; unreferenced blocks can then be reclaimed |
| Stored blocks | The text of each content block, stored once however many requests repeat it | Written when capture is allowed for the request. Forgotten by the stored block window |
| Raw bodies | Protected copies of request and response bodies, with stream timings | Written when capture is allowed. Deleted by the raw body window |

A declared MCP server (Anthropic `mcp_servers`, a Responses `mcp` tool) keeps
only its URL's scheme, host and port, never its path, query or credentials.
Its token, headers, tunnel id and description are never kept.

A block is content-addressed: one system prompt sent on a thousand turns is one
stored block. That sharing is why forgetting a block blanks its text instead of
deleting it — the identity is referenced by every request that sent it.

**A block's identity does not depend on capture or retention.** It is computed
the same way whether capture is on or off, and whatever the retention windows
say. Turning capture on later, or forgetting content, does not change that
identity or rewrite recorded provider usage and money. Later enrichment or
re-derivation can refine attribution separately. Recognized credentials in a
body are redacted once, before anything is hashed or stored, in every configuration.
Pattern-based redaction is not a guarantee that arbitrary prompt content
contains no secrets.

The provider-reported serving fields are read from the response before
capture is decided, so they are kept with capture off. They name the model,
the provider's own response id and, for an OpenAI Responses answer, the
conversation it says it joined, never content, and leave with the ledger row
under billing-history retention. A session's client version comes only from
the release number in a recognized coding tool's user agent. The rest of the
user agent, which can name the operating system and machine, is kept only in
a raw capture's request headers and leaves with it.

These are retention controls, not delivery guarantees. The in-memory
observation pipeline can degrade or drop data under overload, and storage or
derivation can fail. See the [observation queue](instance.md#observation-queue).

## Body capture {: #capture}
<!-- doc: summary="Store request and response bodies: the global switch, the per-key opt-out, the size limit and compression." keys="gateway.raw_capture gateway.new_key_capture gateway.max_capture_bytes observe.capture_compression" keywords="raw capture bodies store per-key opt out new key default lock size limit compression zstandard" access="configure_privacy" -->

**Store request and response bodies** (`gateway.raw_capture`) is the global
permission to retain readable bodies. New installations enable it by default. Existing installations keep their capture policy. Retention is
time-boxed (see [retention windows](#retention)).

Capture happens for a request only when both of these allow it:

- the global switch is on;
- the request's key allows capture. Each key carries its own capture flag, set
  under the key's limits and capture controls.

**New key capture** (`gateway.new_key_capture`) decides that flag when a
client key is created, the same way on every path: Keys & connections,
Access › Credentials, Connect a harness, the workspace, the admin API,
`mix ixway.gen.key` and a control-MCP plan.

| Value | A new client key |
|---|---|
| Key creator chooses (`creator_choice`, the default) | Starts with capture ticked. Its creator can untick it, or pass `raw_capture: false`. |
| On (`on`) | Captures. The capture box is locked on. |
| Off (`off`) | Has capture off. The capture box is locked off. |

A locked value is never silently overridden: an admin API call, `mix
ixway.gen.key` option or plan that asks for the opposite is refused with the
reason. The setting applies only when a key is created. Existing keys keep
their flag, and an edit can still change it. Ixway's own role keys (routing,
Ask, labeling, escalation and the intelligence check) are not client keys:
they start with capture off whatever the setting says, as does
`mix ixway.gen.key --role ask`. A key or project in privacy mode stores no
bodies, even when this is On.


System One judge calls are never captured, whatever the switch says.

With capture allowed, ixway stores the request body, the body it forwarded
upstream (when compression rewrote it), the response body and the stream's
chunk timings. Headers are stored with credential values reduced to short
fingerprints. Credentials a request body carries for a remote MCP server
(Anthropic `mcp_servers[].authorization_token`; a Responses `mcp` tool's
`authorization` and credential-named `headers`; userinfo and credential-named
query values in either server URL) are stored as `[REDACTED:fp:…]` with the
same fingerprint. The bytes forwarded upstream are unchanged. Captures stored
by earlier versions can still hold those tokens until retention removes them,
so rotate any MCP server token sent through the gateway with capture on. The
text of each block is stored alongside, once per distinct block.

**Capture limit (bytes)** (`gateway.max_capture_bytes`) defaults to 4,194,304
(4 MiB). A body larger than the limit is not stored; the request keeps its
metadata, and a stored body is never truncated. The limit applies to each body
on its own, so a small request with a large response keeps the request. This
key is written under the gateway capability, not the privacy one.

**Compress captured bodies** (`observe.capture_compression`) defaults to on. It reduces the storage of bodies already permitted; it does not
enable capture, change what is retained or for how long, or change any hash.
Readers always see the decoded bytes. Compression runs after the response, off
the request path, and only where it saves space. Turning it off affects new
writes only. This key is an instance setting, written by whoever may operate
the instance.

:::standalone
In a cluster, every node must run a release that can read compressed bodies
before any node writes them. The deployment guide covers the rolling upgrade
and the restore path back to an older reader.
:::

## When capture is off {: #capture-off}
<!-- doc: summary="What still works and what goes dark when bodies are not stored, and how labeling continues from memory." keys="" keywords="capture off no capture metadata-only ephemeral consent what changes" access="" -->

Turning capture off stops new writes. It does not erase anything already
stored; the retention windows do that.

With capture off for a request:

- **Unchanged:** the ledger row, tokens, price, block identities, prefix and
  cache analysis, attribution and block-level tool names/counts.
- **Still built:** the conversation thread, its turns, the flame graph and the
  replay. They are read from block identities, which are stored either way.
  Tool calls are paired from each tool block's call id, error flag and
  spawn-brief hashes, which are kept beside its identity (ADR-0278).
- **Not stored:** the bodies and the block text. The request inspector, the
  replay's tape and the story show structure without content.
- **Labels from memory.** With **Analyze without stored bodies** on, which
  is the default, turn and tool-call labels come from the bytes in memory and
  attach to the stored turns and calls; session summaries are built from them
  (ADR-0278, ADR-0279). Only the labels are stored, with subagent titles
  and briefs and web calls' masked queries and URLs, which are forgotten on
  the content window.
- **Efficiency keeps its context.** A finding shows its calls' labels, and
  reviewers' notes stay, until the evidence's content window closes.
- **Routing judges read from memory.** System One, the deferred classifier,
  deferred escalation and the External advisory read each request as it
  settles, from the bytes in memory, and store only their verdicts
  (ADR-0283). A judgment still waiting after ten minutes or a restart falls
  back, and past requests cannot be judged again offline; each such
  profile's readiness says so.

A block first seen without capture and seen again on a capturing request has
its text stored then.

**Capture off does not turn labeling off.** Labeling from the bytes in
memory, without storing them, is controlled by **Analyze without stored
bodies** (`extract.ephemeral`), on the [intelligence](intelligence.md) page,
and is on by default. A summary of a prompt is a statement about the prompt,
so an operator who turned capture off for compliance and counts summaries as
content turns it off by name; the review dialog says what that costs
(ADR-0279).

## Your account export {: #account-export}
<!-- doc: summary="Download your account records and resume an export page from the same snapshot." keys="" keywords="personal account privacy download export data rights subject identity retention" access="" -->

Open **Account settings → Your account data** and choose **Prepare or resume export**.
After verifying your sign-in, download the numbered JSON pages. Each page includes a
relative link to the next page. The final page has a null link. To resume, sign
in to the same account and choose the next page. A snapshot stays fixed for
24 hours, even when the underlying account changes. Each download checks your
current account, session and protected-action requirements. An expired snapshot
requires a new export.

Version 1 includes the profile and preferences, explicitly bound external
identity issuer and subject, the recovery-owner designation and policy revision for
your own account, project and unit grants, metadata for individually
owned credentials, and the person's security-event timestamps, actions and outcomes.
The profile records whether you dismissed the optional Intelligence setup invitation.
This preference follows your account and its retention and deletion policy.
Product news records include when you last opened the news panel and the posts
you dismissed, reacted to or viewed, by post ID. Deleting your account deletes
them. A news post addressed to you is kept for the installation without your ID
in its audience; one addressed only to you is hidden from every reader instead.
A post you published keeps your user ID as its publisher.
Efficiency findings on your personal keys and the recommendations held for you
are included, with their type, review state and dates. The measurements behind
them and reviewers' notes are not. Both are deleted 30 days after the last
request behind them, or when efficiency detection is turned off.
Passkey records include the device name, registration time and most recent use.
An OAuth connection's MCP credential record includes the connector's published
client ID and the control endpoint it can use. Account offboarding revokes the
connection. Its metadata follows the personal MCP credential record's retention.
The WebAuthn credential identifier, public key and signature counter stay private.
Browser session activity timestamps, idle limits and policy revisions stay with
their session records and are excluded from the export. They are removed when
the session record is deleted, including during account offboarding.
The inventory in the download describes its fields and exclusions. Shared project
credentials, gateway prompts, provider assertions, credential values and hashes
are excluded. MCP servers declared in requests are excluded too. They are
organization configuration reached only through a request's key, and they are
deleted with billing history. A role or membership cannot establish who authored
shared content.

For shared inference, a personal or service key attributes its reservation and
usage receipt to the original native owner or custodian and, where applicable,
the application. The tenant retains those records with its financial and
dispatch history. They are outside the individual's export and account erasure.
Billing proposals, approvals and lifecycle events record the user ID of the
person who proposed or approved them. Database triggers make those records
immutable and no retention setting deletes them, so the ID stays with the
installation's financial history after offboarding. They are outside the
individual's export.
Other identifiable data in saved views, notifications, application records and
other services needs separate operator review. The installation's financial,
audit and backup retention policies still apply. Downloaded files are private.

## Privacy mode {: #privacy-mode}
<!-- doc: summary="Per-key and per-project privacy mode: no stored bodies and no labels for that traffic, and what it still records." keys="" keywords="privacy mode private key project no labels no capture compliance opt out insight quality" access="" -->

**Privacy mode** prevents new body storage, insight labeling and efficiency
detection. It is
set on one inference key, or on a project
for every key in it, and is off by default (ADR-0280). With it on:

- **No bodies are stored**, whatever the key's capture flag or the instance
  setting says.
- **Nothing is labeled.** No turn, call or session summaries, from memory or
  from storage, including text another key happened to store. There are no
  outputs either.
- **No efficiency findings.** Detection skips it, and findings stored earlier
  are hidden at once and deleted by the daily cleanup.
- **No routing judge or router service reads it.** Background judges
  receive no projection for private traffic (ADR-0283). On the request path,
  the Classifier, Task intent and External strategies skip their judge or
  router call and read no cached verdict. The Classifier and External then
  use declared order and record `privacy_mode`; Task intent records
  `private` and still honours an explicit task label.
- **Still recorded:** the ledger row, tokens, cost, routing, attribution,
  block identities, the conversation structure (thread, turns, flame
  graph, replay timing) and the MCP servers a request declared to its
  provider, by origin. None of these contain prompt text.

Choosing it shows what it costs before anything is saved. Turning it off
again labels new traffic only; work recorded while it was on stays
unlabeled. The key list and the project list mark such traffic
**private**. A project's switch is set by organization admins, like
[observe only](access.md).

## Platform usage measurements {: #platform-usage}
<!-- doc: summary="Optional platform usage counters, independent local and maintainer consent, and account exclusion." keys="analytics.local_enabled analytics.maintainer_enabled analytics.plausible_endpoint analytics.plausible_domain analytics.maintainer_endpoint analytics.maintainer_bearer_secret analytics.minimum_export_events analytics.retention_days audit.retention_days" keywords="analytics platform usage plausible telemetry audit security retention opt out" access="configure_privacy" -->

**Collect local platform usage** (`analytics.local_enabled`) defaults to on.
**Share aggregate platform usage** (`analytics.maintainer_enabled`) also defaults
to on. Each permission can be disabled independently. Explicit saved or environment
settings keep their precedence. Neither enables capture, extraction,
fingerprint contribution or sharing of security audit records.

The measurements count page views and terminal attempts for configuration saves,
Explore runs and Ask questions. Successful, failed and cancelled attempts supply
the completion denominator; pending work is absent. Durations use fixed buckets:
below 100 ms, 1 second, 5 seconds,
30 seconds, and 30 seconds or longer. Exact percentiles and returning-account
retention are not measured. Browser page views require JavaScript and may be
missed; workflow measurements describe server outcomes. Source failures and
bounded buffers can lose usage measurements without losing security history.

Only daily aggregate counters are stored. They contain feature, outcome,
duration bucket, destination and consent generation. They contain no account,
session, project, query, prompt or individual event history. Owners and security
administrators may read the local seven-day report here. It is organization-wide
and does not claim project-scoped coverage. Already collected aggregates remain
visible when collection is disabled, until retention removes them.

In Account settings, **Exclude my activity** stops future measurements for that
account in both destinations. Do Not Track and Global Privacy Control exclude
browser activity too. Existing aggregate counts cannot be attributed back to a
person or selectively deleted. Security audit recording continues independently.

**Plausible event endpoint** (`analytics.plausible_endpoint`) defaults to blank.
It is optional: local reporting works without Plausible. Set the complete event
endpoint of your chosen instance and configure **Plausible site**
(`analytics.plausible_domain`, default `ixway-ui`) to match its site name.
Forwarded events use canonical feature URLs under `ixway.invalid`; actual page
addresses, query strings and referrers are omitted. For visitor recognition,
Plausible receives the browser connection's IP address and User-Agent. These
transport fields stay in live connection memory and a bounded transient queue
in ixway, never in aggregate storage. Reverse proxies can make visitor counts inaccurate;
arbitrary client-supplied forwarding headers are not trusted. Plausible is a
separately operated application with its own storage and retention policies.

**Maintainer aggregate endpoint** (`analytics.maintainer_endpoint`) defaults to
blank; there is no automatic destination. Closed-day counters may be shared only
when the sharing permission and an endpoint are both configured. The receiver
gets absolute counts, coarse duration buckets and the release version, without
browser transport fields or a persistent installation identifier. Optional
**Maintainer receiver credential** (`analytics.maintainer_bearer_secret`) names
an `export`-purpose credential in the vault. Missing, malformed or differently
purposed credentials stop delivery. Standalone destinations cannot use
`deployment.` credentials. Managed destinations and their credential references
are fixed by the deployment, independently of the customer's sharing permission.

**Minimum events to share** (`analytics.minimum_export_events`) defaults to 20
and accepts 10–1,000,000. A daily cell below this floor stays local to the sharing
buffer. This counts events, not distinct people, and supplies no formal anonymity
guarantee. The destination can observe a sending deployment's network address.

Consent and destination changes fence pending delivery. Re-enabling a destination
does not replay earlier consent generations. An HTTP request already in flight
cannot be recalled. Delivery is bounded and best effort; receiver failures remain
separate from local collection and platform actions.

**Platform usage retention** (`analytics.retention_days`) defaults to 90 days and
accepts 1–365. Bounded cleanup removes aged local and unshared counters; a backlog
can take multiple sweeps. It does not remove copies already received elsewhere.
**Security audit retention** (`audit.retention_days`) defaults to blank, keeping
security history indefinitely. An explicit number of days (at least 30; a shorter value already stored is
treated as 30) enables separate bounded pruning. The initial-owner bootstrap marker is retained permanently to prevent
bootstrap from reopening. Export required records before shortening retention.

### Sample usage measurements {: #usage-examples}

These illustrative rows show the activity fields in daily counters.

| Feature | Outcome | Duration bucket | Count |
|---|---|---|---|
| `explore` | `view` | `none` | 34 |
| `ask_question` | `success` | `lt_5s` | 21 |

Each row combines activity for one day. The rollup contains no account IDs,
prompt text or query strings. Maintainer exports include only cells that meet
the configured minimum count. If the deployment enables Plausible, that
service also receives the browser IP address and User-Agent for visitor counting.

## Retention windows {: #retention}
<!-- doc: summary="The three retention windows (raw bodies, stored blocks, billing history), their defaults and the daily sweep that enforces them." keys="retention.raw_capture_days retention.forget_content_days retention.ledger_days retention.sweep_batch_size retention.sweep_time_budget_ms" keywords="retention days delete forget purge ledger sweep billing history window" access="configure_privacy" -->

Three windows, each independent. A blank window means "do not sweep", never
"sweep everything". A daily sweep enforces them, at 04:17 UTC.

### Raw body retention {: #raw-body-retention}

**Raw body retention (days)** (`retention.raw_capture_days`) defaults to 30.
Raw bodies older than the window are deleted, measured from when the capture
was written. It has a real default because unbounded capture fills a disk.
Deleting a raw body removes its exact request/response replay. Existing ledger
and derived values survive, and stored blocks are not deleted with it. A
pending derivation or later repair that needs those bytes may no longer be
possible; retained blocks support only the readers that can reconstruct from them.

### Stored block retention {: #stored-block-retention}

**Stored block retention (days)** (`retention.forget_content_days`) defaults
to blank: block text is kept. Set, it blanks the text of every block not sent
for that many days. Age is measured from the last request that sent the block,
by day, so a tool definition sent on every turn stays however old it is.

Forgetting keeps the identity. Attribution, the prefix graph and every chart
are unaffected; the inspector stops showing the text. Labels already written
survive, because a label is keyed by its digest, not by the bytes. Labels that
a newer label has superseded are collected on the same window.

This is a privacy policy, not a storage bound, which is why it has no default.

### Billing history retention {: #billing-history-retention}

**Billing history retention (days)** (`retention.ledger_days`) defaults to
blank: billing history is kept forever. The ledger is billing history, so the
default never deletes it.

Set, it deletes ledger rows older than the window together with what hangs
off them: their raw bodies, block positions, attribution and declared MCP
servers. The tamper-evident
chain stays verifiable: rows go only as an unbroken run from the start of each
chain, and the chain records where the retained part begins. Blocks no
remaining record refers to are reclaimed afterwards. Existing spend rollups
and accreted messages/turns survive this prune; request-grain detail and
re-derivation from deleted captures do not.


### The sweep {: #sweep}

The sweep works in keyed batches and stops at a time budget, so a large
backlog is cleared over several days instead of failing in one statement.

- **Deletion batch size** (`retention.sweep_batch_size`) defaults to 1,000
  records per transaction.
- **Cleanup time budget (ms)** (`retention.sweep_time_budget_ms`) defaults to
  600,000 (ten minutes) for one run across every window. Unfinished work
  continues on the next run.

Acknowledged usage receipts expire after 30 days. The sweep uses up to one tenth
of its remaining time budget to start receipt batches. Pending receipts stay
available for settlement.

On a managed install the host sets all five retention keys.

## Retention postures {: #postures}
<!-- doc: summary="The four named postures from persistent content to metadata-only, and what labeling can do on each." keys="" keywords="tier posture persistent time-boxed ephemeral metadata-only insight cost" access="" -->

Capture, the stored block window and the labeling consents together place a
deployment on one of four postures.

| Posture | Settings | What labeling can do |
|---|---|---|
| Persistent content | Capture on, stored block retention blank | Turn, call and session labels, re-runnable |
| Time-boxed content | Capture on, stored block retention set | The same, inside the window. Labels outlive the sweep |
| Ephemeral | Capture off, **Analyze without stored bodies** on (the default) | Turn and call labels from bytes in memory; session summaries from them |
| Metadata-only | Capture off, **Analyze without stored bodies** off | No labels. Threads, the flame graph, every counted number, recurrence and tool-call facts remain |

Time-boxed content with labeling inside the window is the way to keep insight
without keeping prompts indefinitely. A remote labeling backend receives real
prompt text on every posture, including ephemeral.

## Outputs {: #outputs}
<!-- doc: summary="Commits, pull requests, files and deployments derived from tool calls: what text is stored and whether locators link out." keys="outputs.free_text outputs.external_links" keywords="outputs commits pull requests titles locators links free text tier" access="configure_privacy" -->

Outputs are durable records of what work produced — commits, pull requests,
merges, files, deployments — read from tool calls and their results. They need stored content: without it ixway keeps counts by tool and
never guesses a locator.

What an output stores comes in tiers:

- **Locators:** the commit hash, the pull request URL, the repository, the
  branch and repository-relative paths. Stored wherever content is retained.
- **Descriptions:** commit subjects, pull request titles and the matched
  result line. Controlled by **Store output descriptions**
  (`outputs.free_text`), which defaults to on. Off, outputs keep locators
  only. The setting is read when an output is derived; outputs already stored
  keep their descriptions.

**Allow links to captured URLs** (`outputs.external_links`) defaults to off.
Off, an output's http(s) locator is shown as plain text; on, it is a link out
of the dashboard. A locator is captured content, so following it is a
decision you make, not a default. A path never links out. This applies when
a page renders, so it takes effect at once.

## Person-level visibility {: #person-visibility}
<!-- doc: summary="Whether people can be named, the minimum group size below which units fold into their parent, and narratives on person pages." keys="insights.individual_level insights.min_group_size insights.individual_narratives" keywords="people person individual privacy minimum group size floor narratives workforce aggregation" access="configure_privacy" -->

Three settings decide whether insight surfaces may name a person. One gate
applies them to the People pages, the person table on Spend, Explore, the
query API and Ask. Units and
people are explained on the [organization](organization.md) page.

**Show individual people** (`insights.individual_level`) defaults to on. Off,
there are no person rows and no person pages anywhere; each tree stops at its
leaf unit. A query that names a person is refused with the reason.

**Minimum visible group size** (`insights.min_group_size`) defaults to 1, which
folds nothing. Above 1:

- a unit with fewer active people than the floor in the window is shown only
  inside its parent's total, as one row stating how many units and members
  were folded;
- a person is a group of one, so person rows and person pages are withheld
  too, and a small unit cannot be read by subtraction.

**Show narratives on person pages** (`insights.individual_narratives`)
defaults to off. Off, prose is withheld beside a named person: session
purposes and narratives, turn summaries, and work-product and output titles.
Closed categories — activity, archetype, outcome — still show. The setting
applies to every viewer; no role, owner and admin included, sees the prose
while it is off. Where prose existed and was withheld, the People, Sessions
and Outputs pages mark the row and say once which setting withheld it, with
a link here for someone who can configure privacy. A session that was never
labeled has no purpose to withhold, so it is not marked.

None of the three hides your own work from you: Personal pages and your own
[efficiency findings](#efficiency-detection) ignore them.

Suppression hides rows, never money. A folded unit's spend stays in the total
above the table, and a withheld row is replaced by a line saying what was
withheld and why.

### Team aggregation preset {: #team-aggregation-preset}

The team aggregation preset makes two audited setting changes: the minimum
group size becomes 10 and narratives on person pages turn off. It leaves
**Show individual people** as it was, but a floor of 10 already withholds
person rows. It changes nothing about capture, retention or labeling.

It does not stop [efficiency detection](#efficiency-detection) either: ixway
keeps looking for findings, and each person still sees their own. To stop
detection, set **Efficiency detection** to **Off**.

### When a change applies {: #visibility-changes}

These settings, and **Include summaries in queries** below, are read from the
settings store each time a result is delivered. A change withdraws results
already on screen in Explore and Ask before anything more is shown.

## Efficiency detection {: #efficiency-detection}
<!-- doc: summary="Which projects ixway analyzes for efficiency findings, who sees each finding, and what turning detection off deletes." keys="efficiency.detection" keywords="efficiency findings detection scan off opt out project privacy delete purge roll-up shared patterns own findings" access="configure_privacy" -->

**Efficiency detection** (`efficiency.detection`) decides which projects ixway
analyzes for efficiency findings: large tool results
sent again and again, tool definitions, and repeated failed calls. It runs for
the organization, not for a person, and reads request structure, never stored
text.

| Value | Ixway analyzes |
|---|---|
| Every project (`all`, the default) | Every active project nobody turned off |
| Projects turned on (`selected`) | Only projects somebody turned on |
| Off (`off`) | Nothing, and deletes what it had found |

An installation that upgraded from a release without this setting starts on
**Projects turned on**, so nothing new is analyzed until you choose it. A project
whose recurring scans had already stopped stays off until somebody turns it on. Whoever
may configure a project turns it on or off on the Findings page. A key or
project in [privacy mode](#privacy-mode) is never analyzed, and findings stored
before it entered privacy mode are hidden at once and deleted by the daily
cleanup, with a private project's scan history.

**Off** hides every finding at once. A background job then deletes findings,
recommendations, their reviews and scan history. They cannot be recovered. New
scans wait until it finishes, even if you turn detection on again. If it has not
finished after an hour, a warning appears at the top of this settings page; job errors are stored in the
`errors` column of `oban_jobs`, under the worker `Ixway.Efficiency.Purge`. An
account export prepared earlier keeps its copy for its 24 hours. Turning off a
single project stops new scans there; its findings expire within 30 days.

Detection and visibility are separate. Who sees a finding is decided each time
it is read:

| Reader | Sees |
|---|---|
| Anyone signed in | Findings on their own personal keys, whatever the person-level settings say |
| Reader with aggregate and people access, while **Show individual people** is on and the minimum group size is 1 | Everyone's findings in those projects |
| Organization-wide reader: owner, operator, leader, finance or security admin, not limited to a unit | Findings on shared service keys in projects whose aggregates they read, and **Shared across people** |

**Shared across people** says how many people on one harness have the same type
of finding. A row needs at least five people, or the minimum group size rounded
up to a multiple of five if that is larger. They must be a quarter of those
active on the harness in 30 days, and at least three active people must be
without the finding. Only projects ixway analyzes count. The number is rounded down to a multiple of five and the
share is a range. New work changes rows once a day, at midnight UTC. Privacy
mode, switching a project and expiry can change them sooner. Nobody is named, and
a withheld group is left out without a mention.

With **Enable Explore and query API** off, nobody sees findings, but detection continues.

## Query prose {: #query-prose}
<!-- doc: summary="Include summaries in queries: whether summaries, purposes and narratives reach Data Explorer, the query API and Ask." keys="query.prose_visible" keywords="prose summaries purposes narratives explore query ask content policy" access="configure_privacy" -->

**Include summaries in queries** (`query.prose_visible`) defaults to on. It is
the content policy for the query surface: Data Explorer, the query API, and Ask,
which plans over the same model.

Off:

- prose fields — session summaries, purposes and narratives — are neither
  selectable nor filterable, and the published query model omits them;
- Ask cannot read stored prompts or tool-call content even when **Let Ask read
  stored content** is on, because a raw prompt is never more visible than its
  summary.

Labels are still written; this setting controls who reads them through
queries, not whether they exist. The other query limits — range, rows and
timeout — are [query bounds](intelligence.md).

## Who may change this area {: #authority}
<!-- doc: summary="Data & Privacy needs the privacy capability; two capture keys use other capabilities; a managed host owns the durations and limits." keys="" keywords="permission security admin owner capability managed host" access="configure_privacy" -->

Data & Privacy is the `configure_privacy` capability. The owner and the
security admin hold it; the operator preset does not, and no automation
identity can be given it. Role presets are on the [access](access.md) page.

The same capability also guards four settings on the
[intelligence](intelligence.md) page, because each sends or exposes content:
**Allow session summaries**, **Analyze without stored bodies**, **Let Ask read
stored content** and **Share private fingerprints**.

Two keys shown here are written under other capabilities: the capture limit
under the gateway capability, and compression under the instance capability.

On a managed install, the host owns the retention windows, the sweep bounds,
the capture limit and compression. You can turn capture on or off and set the
output, person-visibility and efficiency detection settings. Writes to host-owned values are
refused. Visible host-owned settings render locked as **managed by your host**;
host-hidden settings are omitted.
