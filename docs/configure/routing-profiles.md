# Routing profiles

## What a routing profile is {: #what-a-profile-is}
<!-- doc: summary="A routing profile is a stable model name clients send, backed by models in order, a strategy, a mode and a session pin." keys="" keywords="intent ixway/ profile name auto pool topology" access="configure_gateway" -->

A routing profile is a model name ixway owns. A client sends it as the
`model` of an ordinary request, or a routing policy default applies it to a
plain model name. In code and in the topology document it is an **intent**,
named `ixway/<name>` or `claude-ixway-<name>`. The prefix keeps a profile's
name from ever being a model a provider serves; the editor shows it as a
fixed choice before the rest of the name. Use `claude-ixway-` for a harness
that needs a `claude-` model name. Names are literal: `ixway/auto` and
`claude-ixway-auto` are two profiles.

A profile declares its **Models (in order)** (code: targets), a **minimum
quality**, a **strategy** (default Declared), a **mode** (default Shadow), a
**session pin** (default on), a **requested tier** rule (default floor), and
optional hard limits: execution location, a first-token latency target and a
maximum rate per million tokens.

Profiles live in the `gateway.topology` document. Saving it validates every
profile, including each strategy's options, and reloads every node without a
restart, so an invalid profile is refused at save rather than on a request.
Every shipped strategy's options are edited as a form generated from the
strategy's own option schema, so no profile needs JSON. A profile edit is
fenced on the profile itself: it is refused if that profile changed since it
was opened, while an edit elsewhere in the document does not conflict.
Which profile a plain model name gets is set by the
[routing policy](routing-policy.md). On the Profiles tab, click a profile's
row to open it, or choose **Add routing profile**. In the dialog, name the
profile, choose its models, then choose **Review changes** and **Save**.

To delete a saved profile, choose **Delete** from its row's ⋯ menu, review
the consequences, then **Save**. Discard keeps the profile. Reassign or clear
any routing defaults first; deletion refuses while an organization, project,
unit, person or active key still names it as a default. Topology references must also
be removed first, and experiments using it must be stopped. Update clients that request the profile by name. Key and
project allowlists stay unchanged, and recorded decisions and usage remain.


### Reading a profile as a flow {: #flow-view}
<!-- doc: keywords="flow view canvas route builder start models decision branch task otherwise end fallback drag reorder add task rename settings bar activity seven days counts arrange move node reset layout zoom" -->

A profile can also be read as a flow: the route a request takes through it,
and nothing else. **Start** is the profile's name, which a request sends to
enter. **Models** is the profile's models in declared order, the pool every
branch draws from; a fallback-only model is marked there. The decision comes
next: for most strategies one node names the strategy and what it ranks by,
and the request goes on to **End**, sent to the first model that is
available. A Task intent profile shows **Classify task** instead, with the
task sources its options allow, then one branch per task holding its models
in order, the sub-agent branch when there is one, and **Otherwise**, where a
request with no known task keeps declared order. Every branch joins End on
its own line, level with the branch.
When fallback models are set, **Fallback** hangs below End as the branch
taken on failure.

The profile's settings are not steps of the route, so they sit in a bar
above the canvas, each in the list's own words: the mode, the session pin,
the requested tier, the minimum quality, and the location, latency and cost
limits, cooldowns and display name when they say something. The mode is
chosen in the bar; every other setting links to its control in the list.

The flow is drawn from the profile as edited and redraws as the list
changes. Someone who may edit the profile can also edit on the canvas:

- name a new profile on Start;
- choose the strategy on its node;
- add a model to the profile, reorder it with Earlier and Later, or remove
  it, on Models;
- on a Task intent profile, add a task by typing its name, and add the
  sub-agent branch. A branch shows its name and its models; its **Edit**
  button opens it to rename the task, write its one-line definition (each
  is kept when you press Enter or leave the field), add a model from its
  list, or remove the branch, and **Done** closes it. A branch you add opens
  ready to edit;
- drag a model from Models onto a branch, open or not, to append it; drag
  within a branch, or use Earlier and Later, to reorder; remove it from the
  branch with its own button.

A task name is typed naturally and made into the name a client sends as
`x-ixway-task`: "UI work" becomes `ui_work`. Spaces and hyphens become `_`,
letters are lowercased, accents and other characters are dropped, and the
name is cut to 32 characters. A name that leaves nothing, starts with a
digit ("2nd pass"), is `unknown`, `other` or `subagent`, or is another
task's name is refused, and the reason is shown beside the field; the task
keeps its name. The list's Name field
follows the same rule and shows the name that is sent.

Each edit is staged like the same edit in the list, so it appears in the
review bar and only Save writes it. The flow offers nothing the router
cannot do: no drawn connections, no reordered steps, no models moved from
one branch to another, no percentage splits. Fallback models are chosen in
the list, because choosing one takes it out of the branches' choices. The
list opens by default. In Flow, **All profile settings** opens the same form.
On a narrow screen, Flow is read only: it shows the mode, the models in order,
the strategy, task branches, dispatch and any fallbacks. Select a linked step
to reach its controls, or **Edit in List** to edit the profile there.

Anyone who can read the profile can also arrange the canvas: drag a node by
its words to put it somewhere else, or, from the keyboard, press Tab in the
canvas to reach a node and move it with the arrow keys (Shift moves further). A move changes only the picture. It is
not staged, and nothing in the profile changes. Where you put the nodes is
kept for that profile in this browser and stays through every edit; a branch
you add later lands in its own column, below a node you moved there rather
than on top of it. **Reset layout** above the canvas puts every node back.
The canvas opens at 100%; the wheel moves it, and ⌘ or Ctrl with the wheel,
or the buttons in its corner, zoom it. When the picture is wider than the
canvas, scrolling on past its bottom moves it on to the right, so End and the
branches are reached without Shift.

On a saved profile the flow also shows its **activity**: what the saved
profile did over the last seven days, from its recorded decisions. Start
carries the requests and how they named the profile, Models the exclusions,
the decision what the strategy decided, End where requests were dispatched,
and the bar's session pin, requested tier and cooldowns their own numbers.
On a Task intent profile the classification shows its decisions by mode,
each branch how many requests were labelled with its task and by which
source (header, agent, judged, carried, blocking), and Otherwise how many
fell back, with the commonest reasons. The branches are read in the
background, so the canvas appears first and they fill in.

The activity describes the saved profile, not the draft. A branch is
matched to the task recorded by its name: a branch new in the draft, or
renamed, says it has no data yet, and a recorded task the draft no longer
has is named on the classification. **Draft replay** shows what the draft
would change. A week with nothing recorded says so; it is not shown as
zero. In Shadow, a branch is what the profile would have chosen, while
declared order was sent. The numbers are counts of what was recorded: they
do not say whether a task was labelled correctly. They name no request,
session, key or person. **Show activity** above the canvas draws them; they
are hidden until then.

## Models in order and quality classes {: #models-in-order}
<!-- doc: summary="Candidates are the profile's models that pass every hard filter, kept in declared order; quality classes and minimum quality decide who passes." keys="" keywords="targets declared order quality class light standard frontier minimum quality floor filter excluded" access="configure_gateway" -->

Every model carries a **quality class**: Light, Standard or Frontier, in that
order. It is an operator declaration in Model specs (code:
`declared_capabilities`), never inferred. See
[providers and models](providers-and-models.md).

**Minimum quality** (code: the intent's `capability`) is a floor, not an exact
match: a Standard profile admits Standard and Frontier models, so one profile
can hold a two-tier pool. A model with no declared class is excluded. A
profile whose models are all excluded answers `404 intent_constraints`.

Before any strategy runs, a model is excluded, with the reason recorded, when
it is below the floor; lacks a capability the request needs; is not local and
the profile or request requires local; costs more than the maximum rate (an
unpriced or subscription model fails any maximum rate, because an unknown
price is never free); is not ready; or cannot fit the request in its declared
context window.

The editor draws a profile's models in Light, Standard and Frontier bands, top
to bottom, in declared order. The minimum-quality line sits above the lowest
class the profile uses; a band over the line is below the minimum and is not
used. Reordering within a band keeps every other model in its
place. A model's class changes only in its Model specs, never by moving it.

What survives, in declared order, is the candidate list. **Declared order** is
what is sent whenever the strategy is in Shadow, declines or falls back, so
list models in the order you want with no strategy at all, often cheapest
first.

A client can tighten a profile per request with the `x-ixway-capability`,
`x-ixway-residency`, `x-ixway-latency-slo-ms`, `x-ixway-max-cost-per-mtok`
and `x-ixway-required-capabilities` headers. A header can raise the floor or
narrow a limit, never loosen one.

## Fallback models {: #fallback-models}
<!-- doc: summary="Reserve separate models for structured safety refusals and provider unavailability, within the profile's existing hard constraints." keys="" keywords="fallback refusal safety cyber_policy capacity overload missing model rate limit 404 429 529 retry" access="configure_gateway" -->

In **Gateway → Routing → Profiles**, choose the profile's models, then set
either optional **Fallback models** picker. Leave at least one primary model.
The same model may serve both triggers:

- **Safety refusal**: explicit provider policy errors and structured refusals
  in buffered responses. Generic authentication/permission failures and refusal
  prose are returned unchanged.
- **Provider unavailable**: missing models, rate limits, overloads, transient server errors,
  connection failures, unavailable pooled accounts and dispatch capacity failures.

A chosen fallback is **reserved**: it stays out of ordinary strategy ranking,
placement and session pinning. A matching failure tries it ahead of remaining
primaries, at most once. It still has to pass quality, capabilities, location,
cost, current credential authority and any task grant or accepted quote. The
original request is sent unchanged apart from the selected model and ordinary
dialect translation. A fallback cannot loosen these controls.

These policies apply in **both Shadow and Enforced**. Review lists each model
and warns that another provider may receive the original request. Save uses
the profile's existing authority and stale-edit protection. A project admin can
choose fallbacks in the project's profile builder, within its current envelope.

Streaming content already sent to the client is never replayed. An early HTTP
error or pre-content managed Codex error can activate a fallback. Successful
non-streaming refusals use structured fields (Anthropic `stop_reason: refusal`,
Chat `refusal`/`content_filter`, Responses refusal content); inspection stops at
the configured copy bound and resumes the full relay on overflow. Quoted
requests, money-budgeted keys and host-metered requests return HTTP 200 refusals
unchanged: these controls cannot yet allocate and reserve every billed attempt.
Provider-native batch result resubmission is outside this policy.

The request's **Routing** tab shows attempts, fallback trigger and actual
models. A refused HTTP 200 generation may still be charged: its usage remains
in the trace and the combined request cost is **UNPRICED** until every attempt
can be allocated, rather than reporting the last generation as the total.
Live provider/charge qualification remains open; the initial evidence is local
stub traffic.

For application configuration, use `fallbacks: %{safety: target, capacity: target}`
on the intent, with each target also in `targets`. The topology JSON uses
`"fallbacks": {"safety": {"backend": "backup", "model": "model-id"}}`.

## Shadow, Enforced and the session pin {: #shadow-and-enforced}
<!-- doc: summary="Shadow records a strategy's ranking and sends declared order; Enforced sends the ranking. The session pin can hold a session on its first model." keys="" keywords="mode shadow enforce enforced pin session affinity per turn agrees reason strategy" access="configure_gateway" -->

Every strategy runs on every request its profile serves. The mode (code:
`mode: :shadow` or `:enforce`) decides what is sent.

- **Shadow** records the ranking and whether it agreed with what was sent,
  then sends declared order.
- **Enforced** sends the ranking, recorded as `reason: strategy`, including a
  ranking identical to declared order.

A strategy can only reorder: it cannot add a model a filter excluded or drop
one. A strategy that raises, exits or returns anything but a reordering is a
recorded fallback to declared order, never a failed request.

The **session pin** (code: `pin`) keeps a client-named session on the model
its first request used, which keeps the provider's prompt cache warm. Pins
are per node, keyed by session and profile, and expire after 24 hours idle.
The pin runs after the strategy and wins, so with it on, a strategy acts on a
session's first request only. Any strategy that can choose differently per
request needs the pin off to act later in a session, and each change then
costs a prompt-cache miss. If the pinned model is unavailable, the request
takes the next candidate and the pin is kept.

## The requested tier {: #requested-tier}
<!-- doc: summary="Under a policy default the client's model class is a floor, unless an Enforced profile declares a hint; the floor returns when no strategy decides." keys="" keywords="requested tier floor hint downgrade requested_class floor reinstated capability_source" access="configure_gateway" -->

When a routing policy default turns a plain model name into a profile, the
class of the model the client named becomes a floor: the higher of
it and the profile's minimum quality wins. A Frontier request against a
Standard-and-Frontier profile sees only Frontier models. The decision records
the floor's source as `capability_source`. A client that names the profile
itself sets no requested floor.

The editor calls this **Requested tier**:
**Minimum** is the floor, **Hint only** the hint.

A profile may declare the requested tier a **hint** (code:
`requested_tier: :hint`). The class is recorded and not applied, the whole
pool reaches the strategy, and the strategy may route below what was asked.
Two rules bound it:

- **A hint requires Enforced.** It is refused at save on a Shadow profile,
  where nothing decides.
- **Ranked is not decided.** A strategy decided only when its replay carries
  no fallback reason. Otherwise the router puts the requested floor back
  before dispatch and records `floor_reinstated` with the reason.

A model with no declared class supplies no floor; what happens then is the
unclassified-models setting on the [routing policy](routing-policy.md) page.

## When a strategy cannot decide {: #when-a-strategy-declines}
<!-- doc: summary="A strategy that lacks what it needs declines or falls back, and declared order applies; an Enforced profile that declines most requests decides nothing." keys="" keywords="decline declined fallback readiness decides nothing enforced not deciding stand aside floor reinstated" access="configure_gateway" -->

Each strategy needs something to decide from: measurements, scores, a warm
cache, a reachable judge, two populated classes. Without it, it either:

- **declines**: recorded as `declined`, and declared order is sent
  (Capability, Live, Economic, Escalation with judging off, Classifier with
  `call: :off`); or
- **falls back while ranking**: it returns declared order, or System One's
  configured fallback, with its reason recorded, and that order is sent when
  Enforced (External, Classifier, Escalation, System One).

Under a hint, both put the requested floor back. Either way the request is
served, which is the danger: **an Enforced profile that declines or falls
back on most of its requests decides nothing.** Its mode says Enforced, its
traffic follows declared order, and no error appears. A profile can run
Enforced with a judge-based strategy and decide none of its requests when its
judge is unavailable or declines. Mode is a configuration word, not an
outcome.

Read what a profile did before relying on it. Each decision records strategy,
mode, fallback reason and any reinstated floor. A profile opens on its last
seven days read from those records, step by step: how requests named it,
which models were excluded and why, how often the strategy decided, declined
or fell back (with each reason), floors reinstated, session pins, and where
requests went. A strategy decided only where its replay carries no fallback.
An Enforced profile whose strategy decided under half of at least ten
requests is flagged there and in the profile list. `/routing?profile=<name>`
lists the decisions one by one, and `mix ixway.audit` reports disagreement
per profile.

Each strategy also reads its own readiness from this node's live state,
before anything is saved, as one of four answers:

- **Available**: it has what it needs.
- **Available with limits**: it decides, but not on every request, for example
  not on a session's first request, or with one class empty.
- **Needs options**: a required option is unset.
- **Needs setup**: it declines or falls back on every request until the
  named condition holds. Enforced, such a profile decides nothing.

Readiness reads the same tables the router reads: latency samples, benchmark
scores, prices, compiled plans, judge connections and the strategies' caches.
These are per node, so another node may answer differently. A strategy that
is not ready can still run in Shadow, which is how its caches and
measurements warm up.

## Strategies that read the request or the pool {: #strategies-request}
<!-- doc: summary="Declared, Stage and Pool decide from the declared order, the request's tool history, or subscription quota, and need no judge or history." keys="" keywords="declared stage two-stage tool history switchyard stage_router pool round robin remaining quota subscription window" access="configure_gateway" -->

### Declared {: #declared}

`Ixway.Gateway.Routing.Declared` sends the models in the order listed. No
options; always decides; the baseline every other strategy is compared to.

### Stage {: #stage}

`Ixway.Gateway.Routing.Stage` scores the request's recent tool history:
errors, spinning and exploring push toward **Escalates to**; recent writes and
edits push toward **Starts on**. It calls no model and decides every request.
Its signals, score, options and readiness are on
[Stage strategy](routing-strategy-stage.md).

### Pool {: #pool}

`Ixway.Gateway.Routing.Pool` spreads requests across subscription accounts.

- `objective`: `round_robin` (default), a per-profile rotation on each node,
  or `remaining_quota`, the largest remaining percentage first.
- `window`: the quota window ranked by, default `limiting` (the smallest
  remaining fraction across windows).

Readiness: always ranks. Unavailable accounts sort last; unknown quota sorts
after known and never reads as full; models that are not subscriptions have
no quota. Ties rotate. Every window still constrains admission.

## Strategies that need measurements {: #strategies-measured}
<!-- doc: summary="Live, Economic, Capability and Cache shadow rank from latency samples, compiled plans, benchmark scores or cache activity, and decline without it." keys="" keywords="live latency cost throughput output speed completion time economic plan declared performance capability benchmark scores cache shadow" access="configure_gateway" -->

### Live {: #live}

`Ixway.Gateway.Routing.Live` ranks by measured latency, estimated cost or
measured speed.

- `objective`:
  - `latency` (default): first-token time when streamed, duration otherwise,
    from the last 15 minutes.
  - `cost`: estimated from input tokens and output cap at current rates.
  - `throughput` (shown as **Output speed**): highest output rate first.
  - `completion` (shown as **Estimated completion time**): first-byte time
    plus the expected output at the output rate. The expected output is the
    request's output cap, at most 4,096 tokens, or 1,024 tokens when the
    request sets no cap.

Readiness for `latency` and `cost`: every candidate needs five successful
samples, one within two minutes, and a collector refresh within sixty
seconds, measured separately for streaming. `cost` also needs rates for every
candidate, which subscription models lack. Any gap declines, so these two
decline everywhere until traffic flows.

Readiness for `throughput` and `completion`: every candidate needs an output
rate (and, for `completion`, a first-byte time) from any source in
[Model specs](providers-and-models.md#model-specs): the last 15 minutes, the
recency-weighted history, or a declaration. A model last measured long ago
still ranks on that history; readiness notes when any model's rate is more
than 30 days old. A model with no rate from any source declines the whole
ranking to declared order, rather than letting the measured models jump
ahead of it. Rates come from streaming traffic and apply to every request.

Models over the request's latency target sort last under every objective.

### Economic {: #economic}

`Ixway.Gateway.Routing.Economic` follows a plan compiled off the request
path each minute from declared performance in Model specs and current prices,
trading cost against a price you set on latency. It declines without declared
performance, prices or a current plan. How the plan is built, its option and
its readiness are on [Economic strategy](routing-strategy-economic.md).

### Capability {: #capability}

`Ixway.Gateway.Routing.Capability` puts the models whose benchmark score
clears a floor for the kind of work first, in declared order. One unscored
model makes it stand aside for the whole pool, and every benchmark source
ships disabled. Its options, scores and readiness are on
[Capability strategy](routing-strategy-capability.md).

### Cache shadow {: #cache-shadow}

`Ixway.Gateway.Routing.CacheShadow` orders candidates by recent
provider-reported cache activity for the same key, session and model. No
options. **It cannot be Enforced**; such a profile is refused at save. A prior
cache read is a continuity signal, not a promised hit. Evidence is
per node, empty at boot, and expires after 30 minutes.

## Strategies that ask a judge or another router {: #strategies-judged}
<!-- doc: summary="External, Classifier, Escalation and System One rank from a router service or a judge model; each falls back to declared order until its evidence exists." keys="" keywords="external switchyard advisory inline classifier p_solve escalation latch system one judge experimental" access="configure_gateway" -->

Three of these call a judge, a paid call in the usage ledger; what each judge
reads and costs is on [judges and experiments](judges-and-experiments.md).
Classifier, Escalation and System One are **experimental**, and so is
[Task intent](routing-strategy-task-intent.md): each ships off or in Shadow,
and its guide asks for held-out evidence on your traffic before enforcing.
The set is `Ixway.Gateway.Routing.Catalog.experimental?/1`, and the editor
labels those four cards with it.

### External {: #external}

`Ixway.Gateway.Routing.External` hands the ranking to a router speaking
Switchyard's `POST /v1/decision` contract.

- `route_id`: required; this profile's route in the router's `routes.toml`.
- `call`: `advisory` (default) reads a per-session verdict cached after an
  earlier request settled; `inline` calls the router inside the request with
  a redacted copy of the body. A request on a key or project in privacy mode
  is never sent and reads no cached verdict: it uses declared order.
- `capable`, `efficient`, `confidence_threshold`, `picker`: feed the generated
  router configuration; the strategy does not read them.
- `client`: default `Client.HTTP`.

Readiness: the router's base URL in application configuration. Advisory needs
a client-named session and a cached verdict, so a session's first request
falls back. A verdict naming a model not among the candidates falls back.
With the session pin on, an advisory profile never moves a session: the pin
holds the first request's fallback, and the editor's note says "The session
pin is on, and each session's first request falls back, so it never moves a
session."

### Classifier {: #classifier}

`Ixway.Gateway.Routing.Classifier` asks a judge whether **Starts on** can
finish the task; at or above the threshold Starts on leads, otherwise
**Escalates to**. It is experimental. Its call modes, options and readiness
are on [Classifier strategy](routing-strategy-classifier.md).

### Escalation {: #escalation}

`Ixway.Gateway.Routing.Escalation` starts sessions on Starts on; a judge reads
each completed Starts on answer after it is served, and an inadequate one
latches the session onto Escalates to.

- `model`, `prompt_file`: required.
- `call`: `off` (default, declines) or `deferred`.
- `capable`, `efficient`: defaults `frontier`, `standard`.
- `epoch`: string, default `"1"`; changing it starts new evidence.
- `timeout_ms`: `1` to `60000`, default `10000`.
- `client`: the judge client module.

Readiness: a client-named session and this node's latch state. Nothing
de-escalates automatically. A session whose class has no model in the profile
falls back to declared order (`tier_unavailable`), so the editor says "No
*Class* model for Starts on, so a session not yet escalated falls back to
declared order", or "…for Escalates to, so an escalated session falls back to
declared order". With the session pin on, the first request's Starts on model
is held for the session's life, so the editor notes "The session pin is on, so
a session stays on Starts on and never escalates." Turn the pin off for it to
act.

### System One {: #system-one}

`Ixway.Gateway.Routing.SystemOne` ranks from background judgments of a
session's earlier requests, so a session's first request always falls back.
It is experimental, and choosing it authorizes paid judge calls even in
Shadow. Its purposes, options and readiness are on
[System One strategy](routing-strategy-system-one.md).

## Replay before enforcing {: #replay}
<!-- doc: summary="Replay re-runs recorded decisions under a draft to show where requests would have gone and what they would have cost, never whether answers would be as good." keys="" keywords="replay what would change eval routing.eval agreement switches cost not causal waive floor threshold sweep" access="configure_gateway" -->

Recorded decisions can be replayed under another strategy or options before a
profile is Enforced. `mix ixway.routing.eval` and the profile
editor's **Draft replay** use the same engine,
`Ixway.Observe.Routing.Eval`.

**A replay shows destination and cost, never answer quality.** Nothing was
sent to the alternative, so outcomes either side of a disagreement show where
a strategy differs, not what its choice would have produced. A causal saving
needs a holdout (see [routing policy](routing-policy.md#holdout)).

### Draft replay {: #what-would-change}

Open a saved profile and choose **Draft replay** (also in the profile
row's ⋯ menu, beside **Edit** and **Decisions**). The board replays the
profile's draft: the edit staged in the page's review, or the saved profile
when nothing is staged. The draft's models, order, constraints, strategy and
options replace the live profile's. The board offers three windows: the last
100 or 500 requests the profile served in the last 30 days, or up to 500 since
its last change within that same window. The board checks the latest 200
topology edits for a change to this profile. If none contains a change, it
shows the latest 500 requests from the last seven days. The window is read
once, in the background.

- **Would switch:** requests the draft would send to a different model than
  the one that served them. Enforced, that model is the strategy's choice. In
  Shadow it is the first model in the draft's order.
- **Cost change:** each request's own usage at the other model's rates on the
  day it ran. Only requests priced from the price table on both sides are
  compared, chosen as settlement chooses
  ([pricing](pricing.md)). Hardware, subscriptions and route prices are not
  per-token prices, so they are counted and left out. An unpriced model is
  never charged as zero.
- **Moved to local:** the change in requests served by a local backend, and
  the local share before and after.
- **Could not replay:** requests with no answer, counted by reason. For
  example, a strategy cannot re-derive a decision another strategy recorded.

A model the live profile never used has no record. It joins each replayed
pool in the draft's order and is placed by its class from Model specs, so the
board names it and calls its share an estimate. Strategies that rank from
recorded facts about each model cannot place it: those requests are counted
as could not replay. These are Live, Pool, Economic and Cache shadow.

**Threshold.** Stage, Classifier and System One record the score their
threshold is read against. For them, the board draws the recorded scores and
a slider. Moving it replays the window at that threshold from what was
already read, without changing the draft. A gateway-wide override of the
threshold fixes it ([overrides](routing-policy.md#profile-option-overrides)),
and the replay runs at the override.

**Single Request** explains a single recorded request under the draft: where
the live profile sent it, where the draft would, and why.

Session pins, cooldowns and failover are not replayed. Each request is
replayed on its own.

### What a replay can replay {: #replayable-strategies}

| Strategy | Replays from | Threshold slider |
|---|---|---|
| Declared | the draft's order | no |
| Stage | the recorded signals | yes |
| Pool | recorded account facts | no |
| Live | recorded latency and cost facts | no |
| Economic | the recorded plan bucket | no |
| Capability | today's capability scores | no |
| Cache shadow | recorded cache activity | no |
| External | nothing: its ranking came from a service | — |
| Classifier | the recorded forecast | yes |
| Escalation | the recorded verdict | no |
| System One | the recorded judgment evidence | yes |

A strategy replays only the decisions it recorded itself. If the draft
changes the strategy, the old strategy's decisions are counted as could not
replay. The exceptions are Declared, which needs no record, and Capability,
which reads today's scores. External never replays, in either mode: the board
says so instead of showing numbers.

`mix ixway.routing.eval` reports more: agreement with what was sent, sessions
that would switch models (the prompt-cache cost of unpinning) and outcome
labels on each side of agreement. Its `--waive-floor` restores only the models
the requested-model floor excluded, to compare over the pool a hint would
offer.

## Optional local judge runtime evidence {: #local-judge-runtime}
<!-- doc: summary="Endpoint judges can retain approved bounded runtime metadata; native Chat resource custody does not admit System One compute." keys="" keywords="System One Engine return_meta metadata local judge physical resource unknown usage cancellation" access="configure_gateway" -->

Under **Runtime evidence (optional)**, an Endpoint judge can request bounded runtime identity and queue/compute timing
metadata. A standalone resource owner reviews that option with the judge's
other settings. Approved metadata reaches durable judgment evidence; it remains
provider-reported. Unknown fields and raw error prose are not retained. The
Endpoint receiver stops oversized bodies before decoding and does not retry.

A judge sharing a protected Chat resource cannot borrow its native-protocol
reservation. Declare its shared physical resource key: decision inference then
refuses until its protocol and cancellation custody are independently qualified.
Known protected endpoint URLs also refuse. Different URLs do not establish
separate hardware. On managed installations these resource bindings and runtime
metadata permission belong to the host.

A successful synthetic endpoint check proves a wire contract, not that a judge
agrees with an independent task outcome. The optional Engine runtime still needs
an installed pinned image/model, real cancellation/device-release evidence and
held-out effectiveness before activation. No sidecar is required for declared
routing, exact caching or local helper trials. Unknown usage stays unknown and
keeps conservative accounting; a closed socket is not an engine release proof.
