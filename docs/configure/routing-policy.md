# Routing policy

Routing policy answers one question: when a client sends an ordinary model
name, not a routing profile, which profile serves it, and for whom. Gateway ›
Routing › Routing Policy shows and changes that answer. Settings that apply to
every profile at once are on Gateway › Routing › Advanced, and are described
from [models without a quality class](#unclassified-models) onward.

Failure-specific model choices live on the policy's selected
[routing profile → Fallback models](routing-profiles.md#fallback-models): separate
optional reserves for safety refusals and provider unavailability. The defaults
and enforced levels below decide which profile, and therefore which fallback
policy, a key uses.

## What routing policy decides {: #what-routing-policy-is}
<!-- doc: summary="Routing policy picks the routing profile for a plain model name a client sends, from defaults on the key, its person and their units." keys="" keywords="default intent default profile plain model name resolution order alias mapping key default" access="configure_gateway" -->

A harness usually sends a fixed model name, such as `claude-sonnet-5`, and
cannot be told to send `ixway/auto`. Routing policy is how an operator routes
those requests through a [routing profile](routing-profiles.md) anyway,
without reconfiguring the client. In code it is the `default_intent`
descent.

A request's profile is resolved in this order, and the first answer wins:

1. The model names a configured profile. The client's choice wins.
2. The model matches an intent mapping rule the key has consented to.
3. The model names a declared alias. An alias is itself an operator's
   decision about that exact name, so it outranks every default.
4. A routing policy default, resolved as described below.
5. No default: the model is passed through to whichever backend serves it.

The client's own model name is kept on the decision as `requested_model`, and
its quality class becomes a floor on the profile unless the profile declares
the requested tier a hint. See [routing profiles](routing-profiles.md).

A default is a preference. Which profiles a key may use at all is its
allowlist, checked after resolution: a key restricted to a list of profiles
is refused with `403 profile_forbidden` when the resolved profile is not on
it. Key scope is set under [Access](access.md).

## The descent {: #descent}
<!-- doc: summary="Defaults descend key, person, unit, project, organization; the nearest level carrying a default wins." keys="" keywords="descent precedence key principal person unit team organization nearest default inheritance project" access="configure_gateway" -->

A default can be set at five kinds of level, least specific first:
Organization → Project → Unit → Person or agent → Key. The tab's (i) beside
**Policies** repeats this order. Without an enforced level, the nearest wins:

1. **Key.** The key's own default. A key is one credential: one harness or
   CI runner.
2. **Person.** The default on the principal the key is bound to, usually a
   person, sometimes an agent or service identity. A person holds several
   keys, so the key wins.
3. **Unit.** The nearest unit carrying a default, from the person's primary
   unit upward. A unit is any node of the organization tree; a team is one
   kind of unit.
4. **Project.** The key's project's default, set by its project admins under
   [Access › Projects](access.md#project-envelope).
5. **Organization.** The root of the default project's unit tree.

A retired unit supplies nothing but does not stop the walk. Only the primary
membership in force now counts. A retired person contributes nothing, and a
revoked key has no entry.

The project level is the **key's** project. Each project has its own unit
tree, and a key's person and units are in its project's tree. A key outside
the default project reaches the organization through a unit of its own tree,
when the default project's tree has exactly one root. A key bound to nobody
reaches only its project's default. The person, unit and organization levels
need the key's person, as before.

A fresh install's default project has no unit tree, so it has no organization
level yet. An approved control-MCP plan that sets an organization default then
creates the root, a unit named Organization, first; until people are placed in
units under it, its default reaches no key.

The decision records which level answered: `resolved_via` is
`key_default_intent`, `principal_default_intent`, `unit_default_intent` (a
unit or the organization) or `project_default_intent`, and the response
carries the same value in `x-ixway-resolution-reason` when the order was
otherwise plain declared order. A person or unit default records
`constraints.policy` with the level, the principal id, the unit id and the
unit path; a project default records the project id. Ids and a path, never a
name.

Policy applies when the request is made: moving someone to another unit
re-routes their future requests, never history.

## Enforced defaults {: #locked-defaults}
<!-- doc: summary="An enforced (locked) default claims every key beneath it, even keys with their own default; among enforced defaults the least specific wins." keys="" keywords="enforced enforce for everyone below locked default override default_intent_override least specific displaced cascade root override" access="configure_gateway" -->

Nearest-wins cannot say "this applies to Engineering whatever its keys say".
An **enforced** default does: the level editor's **Enforce below** toggle,
which applies to everyone below, even levels and keys that set their own. It can be set on the
organization, a unit or a person. Earlier releases called it a **locked
default**, and in code it is `default_intent_override`, default off.

An enforced default beats every key beneath it, including a key carrying its
own default, which it displaces. **Among enforced defaults the least specific
wins.** The full order, first answer wins:

1. the organization's default, if it is enforced, then the highest unit, from
   the person's unit upward, that is active, carries a default and enforces
   it;
2. the person's default, if it is enforced;
3. the key's own default;
4. the person's default;
5. the nearest unit carrying a default;
6. the project's default;
7. the organization's default.

A project default cannot be enforced.

An enforced organization root therefore overrides defaults beneath it in the
person/unit descent; an unbound key still reaches only its project's default.
A unit cannot carve itself out by enforcing its own. To allow unit
exceptions, leave the root unenforced and enforce the units. Reading a tree,
look for the highest `Enforced` badge first: it shades everything beneath it.

An enforced default does not stop a client from naming a profile itself, and an
alias still outranks it. To keep clients inside a set of profiles, restrict
the key's allowed profiles.

A decision made by an enforced default records `constraints.policy.override:
true` and, when it displaced a key's own default,
`constraints.policy.displaced` with that default. An ordinary default records
neither, so a deployment with nothing enforced produces the same records as
before. The requested-tier floor applies to an enforced default like any other.

## The key's person, never the asserted user {: #the-keys-principal}
<!-- doc: summary="Routing policy follows the principal the key is bound to, never the client-asserted user, so a shared key routes by its own binding." keys="" keywords="principal binding asserted user x-ixway-user shared key attribution divergence" access="configure_gateway" -->

The person whose default applies is the principal the **key** is bound to. A header the client sends to name a user, such as
`x-ixway-user`, is used for spend attribution and never for routing,
authentication or budget. It cannot select a policy and cannot veto one.

So a key shared by a team routes by the policy of the principal the key is
bound to, which is its own agent or service principal until someone claims
it, not by whoever used it. Spend attribution may still name the person who
asserted themselves. The two can disagree, and `mix ixway.audit` counts how
often. The fix is one key per person or harness, not a header.

## Dangling defaults {: #dangling-defaults}
<!-- doc: summary="A default naming a profile that no longer exists fails open to the client's own model and does not fall through to the next level." keys="" keywords="dangling default missing profile typo deleted renamed fail open audit warning" access="configure_gateway" -->

Defaults store a profile name against reloadable configuration. The policy-tree
editor checks that the name exists and is usable when saved. Legacy or lower-level
API values, or later removal of a profile, can still leave a **dangling** default:
one naming a profile that does not exist.

A dangling default at any level fails open: the request routes the model the
client named, as if no default applied. It does **not** fall through to the
next level. Falling through would let a typo change which policy applies
instead of making the typo visible. The gateway logs the level and name once
per node.

A dangling enforced default is worse than it looks: it fails open for every key
beneath it, including keys whose own default worked. `mix ixway.audit`'s
routing policy integrity check lists every dangling default with its level
and whether it is enforced (locked); that report, not the log line, is the durable
signal. Renaming or deleting a profile does not update the defaults that name
it.

## Models without a quality class {: #unclassified-models}
<!-- doc: summary="When a routing policy default applies to a model with no declared quality class, ixway either passes the client's model through or refuses it." keys="routing.unknown_model" keywords="unknown model unclassified fail_open known_only quality class floor passthrough models.observed" access="configure_gateway" -->

A policy default puts a floor under the profile from the class of the model
the client named. A model with no declared class has no floor to give.
**Models without a quality class** (`routing.unknown_model`, environment
`IXWAY_ROUTING_UNKNOWN_MODEL`) decides what happens:

- `fail_open` (the default): the default does not apply. The request is passed
  through to whichever backend serves the name, as if the key had no default.
  ixway does not substitute a model it can reason about for one it cannot.
  Recorded as `resolved_via: explicit` with `constraints.unknown_model:
  fail_open`, plus the level that declined.
- `known_only`: the request is refused, `404` with error type
  `unknown_model`, naming the model and the setting. Only declared models are
  served.

The setting is read only when a policy default applied, at any level. A
request with no default passes through either way.

Under `fail_open`, a missing class costs you the routing you configured for
that model; under `known_only`, it costs the client its request. Declare a
class in Model specs for every model your clients send.
`mix ixway.models.observed` lists every model a `fail_open` default passed
through, with first and last seen.

## Gateway-wide strategy settings {: #strategy-settings}
<!-- doc: summary="Settings that override one strategy option for every routing profile at once, and the External router's timeouts and refresh interval." keys="routing.stage.confidence_threshold routing.stage.picker routing.classifier.threshold routing.external.timeout_inline_ms routing.external.timeout_advisory_ms routing.external.advisory_min_interval_ms" keywords="override profile option stage threshold picker classifier threshold external timeout inline advisory interval" access="configure_gateway" -->

### Profile Option Overrides {: #profile-option-overrides}

Three settings replace a strategy option on **every** profile that uses the
strategy. Each applies only once an operator has set it; unset, each profile's
own option applies, and the default shown is documentation, not an override.

| Setting | Overrides | Default |
|---|---|---|
| `routing.stage.confidence_threshold` | Stage `confidence_threshold` | `0.5` |
| `routing.stage.picker` | Stage `picker` (`efficient_first` or `capable_first`) | `efficient_first` |
| `routing.classifier.threshold` | Classifier `threshold` | `0.5` |

Environment variables `IXWAY_ROUTING_STAGE_THRESHOLD`,
`IXWAY_ROUTING_STAGE_PICKER` and `IXWAY_ROUTING_CLASSIFIER_THRESHOLD` outrank
the stored value. A malformed environment value is ignored in favour of the
layer below and marked invalid; it never fails a request.

A profile's own option is kept but does not apply while an override is set,
so check these settings before reading a Stage or Classifier profile's
threshold. The Stage overrides also reach
System One profiles whose fallback is Stage. They do not touch External's
`confidence_threshold` or `picker`, which only configure the external router.

### External router timing {: #external-router-timing}

The External strategy's client reads three settings:

- `routing.external.timeout_inline_ms`, default `2000`: how long an inline
  call may hold the client's request. A timeout is a recorded fallback.
- `routing.external.timeout_advisory_ms`, default `10000`: how long a
  background advisory call may wait.
- `routing.external.advisory_min_interval_ms`, default `5000`: the least
  time between advisory refreshes of one session's verdict, so the router is
  not called on every turn.

## Judge calls on the request path {: #on-path-consent}
<!-- doc: summary="Blocking classification puts a judge model call inside the client's request; it needs this gateway-wide consent, re-read on every request." keys="routing.classifier.on_path" keywords="on_path consent blocking classifier judge request path latency" access="configure_gateway" -->

**Allow blocking classification** (`routing.classifier.on_path`, environment
`IXWAY_ROUTING_CLASSIFIER_ON_PATH`, default on) lets Classifier profiles that
choose Blocking call a judge while the client waits. Profiles default to Deferred.

- While it is off, a profile using Classifier with `call: :blocking` is
  refused when the topology is saved or loaded.
- The strategy re-reads the setting on every request. Turning it off makes
  live blocking profiles stand aside at once, recorded as consent withdrawn,
  without editing them.

It adds up to the blocking timeout to a session's first request. What the
judge reads and costs is on [judges and experiments](judges-and-experiments.md).

### Blocking task judging {: #task-intent-on-path}
<!-- doc: summary="Blocking task judging lets a Task intent profile ask its judge for a first request's task while the client waits; the permission defaults on." keys="routing.task_intent.on_path routing.task_intent.timeout_blocking_ms" keywords="task intent blocking judge consent on_path timeout first request latency kind" access="configure_gateway" -->

**Allow blocking task judging** (`routing.task_intent.on_path`, environment
`IXWAY_ROUTING_TASK_INTENT_ON_PATH`, default on) permits a
[Task intent](routing-strategy-task-intent.md) profile whose discovery is
**Before the first request** calling its judge while the client waits. The
profile's own choice is also required; this consent alone judges nothing.

- While it is off, such a profile behaves as **After the request**: nothing
  is refused, and the first request on a new ask falls back.
- The strategy re-reads it on every request, so turning it off stops new
  calls at once.
- A call is made only when nothing else names the task: no header, no
  sub-agent lane, no judgment of this ask and no carried task. Concurrent
  first requests in one session share one call.
- Consent is gateway-wide, and each profile that uses it is an organization
  admin's own choice. A project admin cannot opt in: a project's
  [built profiles](access.md#built-profiles) carry no strategy, so they
  never name a judge.
- The judge's concurrency, rate and budget limits are counted on each node,
  so with several nodes the blocking calls they admit can reach that many
  times each limit.

**Blocking task judge timeout** (`routing.task_intent.timeout_blocking_ms`,
default `1000`, at most `5000`) is the longest a request waits at this step,
including while it waits on a call another request in its session is
making; the call itself is also capped by the judge's own timeout. A call
that does not answer in time falls back as `judge_timeout` and is never
retried while the client waits. A failed call is not repeated for the same
ask for ten minutes, while a refusal by the judge's own limits is re-checked
on the next request. The judge reads the ask again after the request
settles.

## Dispatch capacity and batches {: #dispatch-and-batches}
<!-- doc: summary="Per-backend concurrency limits and bounded waiting, durable batch jobs, cheaper-window scheduling and provider-native batches." keys="routing.dispatch routing.batches_enabled routing.batch_scheduling routing.native_batches" keywords="dispatch concurrency limit queue wait foreground reserve batch priority batches scheduling native batch" access="configure_gateway" -->

On Routing → Advanced, **How this gateway routes work** shows which cost-based
profiles can use a current plan, which providers have request limits, and
whether the gateway accepts batch jobs. In Preview (Shadow), you can inspect
the proposed choice before using it for live traffic. Select a profile to change
its mode. Request limits and batch acceptance apply across profiles.

**Backend capacity and waiting** (`routing.dispatch`, default empty: no
limits) sets per backend a concurrency `limit`, a `foreground_reserved` share
for interactive work, a `queue_limit`, waits for interactive (`wait_ms`) and
background (`batch_wait_ms`) requests, and `aging_ms`, after which background
work may borrow the reserve. Only the last candidate waits. A full or expired
queue answers `429` with `Retry-After`. Limits are per node unless the backend
declares `node_limits` or `dynamic: true` (one fleet-wide limit).
`x-ixway-priority: batch` marks a request as background; it is a scheduling
hint, not an entitlement.

**Accept batch jobs** (`routing.batches_enabled`) defaults to **Automatic**.
Models and routing profiles served entirely by direct providers with a batch
API can use the gateway queue. **On for all backends**
also accepts ordinary queued work for other connections. **Off** pauses
submissions and new worker claims. Running calls may finish.

Clients submit jobs explicitly at `POST /v1/ixway/batches`. Ixway encrypts
the submitted requests and uses the submitting key for execution. Native
provider batching has separate connection, pricing and submission controls.

**Schedule batches for cheaper windows** (`routing.batch_scheduling`, default
on) applies only within enabled batches. It defers an item to a known cheaper
price window when the item names an Economic profile that is Enforced and
unpinned and a complete forecast exists. Anything else runs immediately.
Turning it off releases pending deferrals.

**Provider batch connections** (`routing.native_batches`, default empty)
declares backends that may run provider-native batches, with an adapter
(`anthropic` or `openai`), a declared `price_multiplier` and a `source_ref`.
Native execution is requested per batch, keeps work at the provider, and is
refused for keys governed by a routing policy default, a profile
restriction or intent mapping consent, and while a deployment-wide default
policy or holdout is active, so it cannot bypass routing policy.

The economic routing and inference queues guide has the full contracts.

**Gateway → Jobs** (`/gateway/queue`) shows ready turns, collection groups,
deferrals and active work. Operators can pause, resume, release holds or cancel
a submission there; global settings stay here. Clients opt into bounded
same-key collection with `queue: {min_items, max_wait_seconds}` on the batch
POST. Collection releases separate gateway calls; actual engine batching and
savings require engine evidence.

## Holdout {: #holdout}
<!-- doc: summary="A holdout routes a fixed, session-hashed fraction of traffic under a declared alternative policy, so a saving can be measured against it." keys="" keywords="holdout gateway policy x-ixway-policy default_policy fraction causal savings measurement" access="configure_gateway" -->

A **holdout** is not routing policy, despite the shared word in code
(`Ixway.Gateway.Policy`). It measures savings. The topology declares named
policies, which can exclude engines (such as every cloud backend) or opt
sessions out of compression, and a `holdout` sending a fraction of sessions
through one of them.

- Assignment hashes the session id, so a conversation stays in one arm and
  every node agrees. Traffic with no client-asserted session is never held
  out.
- A request's `x-ixway-policy` header can only narrow: it adds the named
  policy's excluded engines to the sampled holdout or `default_policy`, and
  cannot leave either or opt a session out of compression. A key flagged
  **May switch routing policy** (Access › Credentials, or
  `mix ixway.gen.key --policy-override`) may name any declared policy, which
  then beats sampling; `default_policy` applies last.
- The policy is recorded as `policy_id` and returned in `x-ixway-policy`.

A holdout is what makes a saving causal rather than a replay's estimate.

## Why a key routed where it did {: #why-this-key}
<!-- doc: summary="How to trace one request or key from the model it sent to the profile and model that served it, and the usual reasons it surprised you." keys="" keywords="why this key explain trace resolution reason decision routing page audit debug" access="configure_gateway" -->

For one request, start from its response or its record:

1. `x-ixway-resolution-reason` names the level that chose the profile, or the
   strategy's reason when one reordered. `x-ixway-resolved-model` and
   `x-ixway-resolved-backend` name what served it, and
   `x-ixway-decision-id` addresses the full decision.
2. `/routing` and a request's Routing tab show the decision as one sentence:
   which level and profile applied, whether an enforced default chose it, which
   strategy ran, whether it decided or fell back, and whether the floor was
   reinstated.
3. `constraints.policy` on the decision gives the level, principal id, unit id
   and unit path, and for an enforced default what it displaced.

For a key, select it in a policy's key table or find it with **Find level or
key** on the Routing policy tab. **Key Route** names the profile it uses and
explains the route step by step: the key's own
default, the level that won and whether it was enforced, and whether the key
may use that profile. A missing profile (a dangling default) says the request
goes to the model the client asked for, or is refused when the key allows only
named profiles.

The explanation is `Ixway.Org.RoutingPolicy.explain/1`. It resolves the key
from the database with the same rule that fills the gateway's table (see
[where the answer is computed](#projection)) and combines it with the key's
own default through the function the request path calls. So it cannot show a
route the gateway would not take. A revoked key has no projected entry, and
its explanation says so.

The usual surprises: an enforced default above the key displaced its own; the
key is shared and routes by its bound principal; the client named a profile
or alias; the default is dangling; the requested model has no class; the
strategy is in Shadow or declined (see [routing profiles](routing-profiles.md));
or the key's project sets a default its unit does not.

## The policy tree {: #policy-tree}
<!-- doc: summary="The Routing policy tab lists each policy with its counts, inheritance tree and keys, finds any level or key, and edits defaults." keys="" keywords="policy tree policies list set on inheritance key route find level key defaults overridden nameable organization project unit team person key default effective enforced locked missing profile dangling no default edit review who uses all keys filter page" access="configure_gateway" -->

Gateway › Routing › Routing Policy lists **Policies**: one collapsed entry
per routing profile, one per missing profile some level names, and **No
Default** for keys no level reaches. An entry's summary counts the levels
that set it (**Set On**), the projects and the keys whose answer it is, and
carries an `Enforced` badge when an enforced level sets it or a **Missing
Profile** badge when it is dangling. A profile nothing sets says **Not Set**.

Open an entry to see:

- **Projects**, **Keys**, **Key Defaults** (keys whose own default names it,
  with how many an enforced level above overrides) and **Nameable By** (see
  [who uses this profile](#who-reaches)).
- **Set On**, the inheritance tree: each organization, project, unit or
  person whose own default is this policy, under the levels above it. A
  level's count is the keys that take their answer from it. A level an
  enforced level above beats is struck through and marked **Overridden**.
  The tree shows at most 20 levels and counts the rest.
- **Keys**, the first five, with each key's project and where its answer
  came from (**Own Default** or the level). A key whose own default an
  enforced level beats shows that default struck through. **All Keys**
  focuses the policy: its keys by name, a filter by key or project name, and
  pages of 25, 50 or 100.

Every result is the one the gateway's table holds. A person's, unit's or
project's result is what a key with no default of its own would get there:
bound to that person, held by someone in that unit, or in a new unit at the
top of that project. A key minted without a person has an agent or service
principal of its own, folded into its key unless it sets a default. Retired
units and people are dimmed.

**Find level or key** searches every level and key by name and shows at most
ten matches; with nothing typed it lists the organization and the projects.
Select a key to see its **Key Route**, or a level to edit its default.

### Editing a default {: #editing-defaults}

Select the organization, a project, a unit or a person, from a policy's tree
or with Find, to change its **Default profile** in **Level Default**, or
choose **Inherit**. For every level except a project, you can also turn on
**Enforce below**. The change is staged in the page's review, like a setting,
and saved with the review bar. Saving:

- needs `configure_gateway` with a recent sign-in, and the project
  administration authority for the row's project;
- refuses a row someone else changed after you staged it;
- refuses a name no profile has, or another project's built profile.

A key's own default is set on [Access](access.md); **Edit Key Default** on a
key's route opens it. Project admins also set their project's default under
Access › Projects.

### Who uses this profile {: #who-reaches}

A policy's entry is who uses that profile: the keys whose effective default
it is, and the levels whose own default names it. **Nameable By** counts the
active keys that may name the profile themselves. A key may name a profile
unless its allowlist, or its project's, leaves the profile out. A profile
another project built counts only for that project's keys.

## Where the effective answer is computed {: #projection}
<!-- doc: summary="Defaults are resolved off the request path into one in-memory table per node; the request path does one lookup and never reads the database." keys="" keywords="projection ETS RoutingPolicy table warm sweep request path iron rule per node" access="configure_gateway" -->

Nothing on the request path reads the database. `Ixway.Org.RoutingPolicy`
walks every project's keys, principals, memberships and units in Postgres and
writes each key's effective answer into one in-memory table,
`Ixway.Gateway.RoutingPolicy`, on each node. A request does one lookup.

The table is rebuilt at boot (until then no person, unit or project default
applies), on every organization change, key update and project change, and by a sweep every sixty
seconds per node, which catches memberships starting or ending with nothing
written and writes from a separate `mix` process. Successful sweeps normally
repair a missed event within that interval; failed refreshes and partitions
do not have that convergence bound. A key's own default lives on the key.
A dangling name is kept on purpose and fails open when read.
