# Judges and experiments

## Judges {: #judges}
<!-- doc: summary="A judge is a model ixway calls to inform routing. Four strategies call one: System One, Classifier, Escalation and Task intent." keys="" keywords="judge system one classifier escalation paid call ledger ixway_routing comparison cost when it runs" access="configure_gateway" -->

A judge is a model ixway calls to inform a routing decision. Every judge call
is ixway's own inference spend: it is recorded in the usage ledger, classified
`ixway_routing`, and netted before any saving is computed, so a judge that
saves less than it costs shows up as exactly that.
Unknown judge cost stays unknown; it is never recorded as zero.

Judges feed four [routing strategies](routing-profiles.md). Task intent's
judge is a System One judge connection asked which of the profile's tasks an
ask is doing:

| Judge | Strategy | When it runs | What it reads | Calls |
|---|---|---|---|---|
| System One | System One | After a request settles, in the background | A bounded, redacted projection of the stored request, and for answer checks the answer | Per eligible settled request; combined can make two |
| Classifier judge, deferred | Classifier | After a request settles, in the background | The task's opening instruction and latest follow-up, the operator's prompt and capability card | One per session |
| Classifier judge, blocking | Classifier | Inside a session's first request | The same | One per session, while the client waits |
| Escalation judge | Escalation | After a request settles, in the background | The completed answer, the ask and a few tool-result excerpts | One per completed answer from the Starts on class, until the session latches |
| Task intent judge, deferred | Task intent | After a request settles, in the background | The task's opening instruction and the latest user message, and the profile's task definitions | One per new ask in a session |
| Task intent judge, blocking | Task intent | Inside the first request of an ask that nothing else names, on an Enforced profile | The same | One per ask, while the client waits; concurrent first requests in a session share it |

Three rules hold for all of them:

- **Only client-named sessions are judged.** A request with no session the
  client asserted has nothing for a later request to read back.
- **A judge never judges itself.** Judge calls are gateway requests on an
  ixway role key, and a request on any role key is never ranked by a judging
  strategy.
- **Only the two blocking judges add latency to a request:** blocking
  classification, and blocking task judging. Blocking task judging needs a
  Task intent profile whose discovery is **Before the first request**; its
  gateway-wide consent is on by default (see
  [blocking task judging](routing-policy.md#task-intent-on-path)). Every
  other judge runs after the response, and its verdict reaches a later
  request of the same session.

Background judging does not need stored bodies. Each judge reads the request
as it settles, from the bytes in memory, and only its verdict is stored
(ADR-0283). A judgment still waiting after ten minutes or a gateway restart
reads the stored request instead; without one it is excluded, counted rather
than guessed. Judging past requests again offline needs stored bodies.
Private traffic is never judged, in the background or on the request path. See
[data and privacy](data-and-privacy.md#privacy-mode).

## System One {: #system-one}
<!-- doc: summary="System One judge connections: the endpoint, credential reference, thresholds, capability cards, declared rates and spend limits for background judgments." keys="routing.system_one.profiles" keywords="system one judge connection jev clef typesafe cloudflare compatible endpoint capability card rates daily budget epoch" access="configure_gateway" -->

System One is a background judgment layer. A **judge connection**
(setting `routing.system_one.profiles`, a map keyed by connection name, at
most 32) names an endpoint, and a routing profile opts in by choosing the
System One strategy with that connection. Existing profiles are not changed
when a connection is added.

Choose **Add judge** on the Judges tab to open the connection form. Choose
**Review changes** and **Save** to add it. Edits to a saved judge use the
review bar. A save is refused if the judge changed since it was opened. The
compatibility check and an offline evaluation are paid operations and run at
once, on their own buttons.

Choose **Delete** in a judge row's ⋯ menu, then review and **Save** to
remove the connection. Clear references from routing profiles and hybrid
extraction and stop its experiments first. Credentials, evaluation evidence
and usage history are retained. Discard keeps the connection.


A connection declares:

- **Endpoint:** TypeSafe Jev, Cloudflare Clef, or a compatible endpoint
  implementing `POST /v1/systemone`; a pinned model; and a declared location,
  cloud (the default) or local. A profile limited to local execution can use
  only a judge declared local. A declared location is an operator assertion,
  not an attestation.
- **Credential:** a reference to an environment variable (never one Ixway
  itself reads, such as `SECRET_KEY_BASE` or `DATABASE_URL`) or a stored secret,
  chosen by name. A new key is stored in the vault first; the judge editor
  never holds one, so a staged change cannot carry a key. The plaintext is
  never returned.
- **Thresholds:** `threshold` and `answer_threshold`, both default `0.9`.
  These are uncalibrated until you calibrate them on your traffic.
- **Capability cards:** one description per `backend/model`. Task and
  combined judgments need a card for every eligible candidate. A model with
  no card on the judge gets one generated each time cards are read, from its
  card under Providers & Models or else the bundled catalogue, with its
  capability class, the price Ixway bills, its context window and declared
  features (ADR-0284). A card you write here replaces the generated one and
  is used exactly as written. A model neither source describes has no card
  until you write one. A card is a declaration, not a benchmark score.
- **Rates:** declared input and output USD per million tokens, with a source.
  Leave both blank to keep cost unknown.
- **Limits:** request timeout (default 5 seconds), task-evidence freshness
  (default 15 minutes), sampling rate (default all), queue age, concurrent
  calls (default 2), calls per minute (default 120), recent-failure
  suppression, a per-call reservation (default `$0.01`) and a UTC daily budget
  (default `$1.00`).
- **Enabled:** unchecking it stops new judgments and stops routing from using
  the connection's evidence.

What it judges, by the strategy's `purpose`:

- `answer`: whether a completed answer from the Starts on class was adequate,
  plus independent checks for environmental failure. A model-related failure
  latches the session onto the Escalates to class for that ask.
- `task`: whether each candidate is adequate for the task, from its card.
  Adequate candidates rank by estimated cost when every price and token bound
  is known, otherwise in declared order.
- `combined`: answer escalation first, then task evidence.

**Choosing System One on a profile authorizes paid background judgments even
in Shadow.** Calls run on a dedicated two-slot queue, are admitted across
nodes before any provider call, are never retried automatically, and settle
through the usage ledger with the connection's declared rates. A reservation
is an estimate, not an invoice cap. A call with unknown outcome keeps its
reservation and stays visible; it is not retried blindly.

Evidence is scoped to key, session, profile, ask and generation. The
generation changes when the model, cards, thresholds, credential reference,
`epoch` or the profile's routing settings change, so old evidence stops
applying. Change the `epoch` after rotating a credential's contents if old
evidence should no longer count. Each node holds at most 100,000 evidence
scopes; a full, cold or unavailable cache abstains, and the strategy falls
back. These are judgments from bounded evidence, not measured probabilities
of success.

### Judge endpoints {: #system-one-endpoints}

No judge connection is configured by default, and nothing calls a judge until
you add one and a routing profile or experiment chooses it. Any of these can
serve one:

- **TypeSafe Jev**, a hosted service at `https://api.typesafe.ai`. Its model
  defaults to `jev-1.13.0`.
- **Cloudflare Clef**, through Workers AI. Choose `clef` or `clef-flash` and
  enter your 32-character Account ID; the editor builds the Workers AI REST
  address from it. In the Cloudflare dashboard, **Workers AI › Use REST API**
  shows the Account ID and creates a Workers AI token. Cloudflare's hosted
  selectors are not weight pins.
- **A compatible endpoint** that implements `POST /v1/systemone` and the same
  typed response contract, including an open model you serve yourself. There
  is no emulation over an ordinary chat API.

The response must name exactly the pinned model that was requested. Pinning
the actual weights behind that name is the operator's responsibility: record
a dated qualification in the `epoch` and change it after a provider update.
Ixway ships no judge weights or model server. Saving a connection makes no
call; **Test endpoint compatibility** makes two small paid calls and proves
only the tested contract, not weights, calibration, residency or capacity.

### Imported model cards {: #imported-model-cards}

When a model saved under Providers & Models has a description in the bundled
catalogue, ixway keeps a snapshot of it, bounded to 2,000 bytes, with the
catalogue row it came from and a revision. No linked website is fetched. A
judge with no card for a candidate generates one from that snapshot each time
it reads cards, so editing or importing a model updates a generated card.

To pin a judge to fixed text instead, select a routing profile in the judge
editor and choose **Add imported model cards**. It adds cards only for models
missing from the draft and keeps the cards you wrote; review them and save
the judge as usual. The action itself saves nothing and calls no judge. A
saved card does not change when the model is imported again: to refresh one,
remove it from the draft, add the imported card again and save. A changed
card starts a new generation and does not reclassify earlier requests.
Imported text describes intended use, not measured quality, and it never
changes capabilities, classes, prices or which requests are eligible.

## The classifier judge {: #classifier-judge}
<!-- doc: summary="The classifier judge forecasts whether the cheaper class can finish the task, deferred after settlement or blocking inside the first request." keys="routing.classifier.timeout_blocking_ms routing.classifier.timeout_deferred_ms" keywords="classifier judge p_solve forecast deferred blocking timeout prompt card role routing key" access="configure_gateway" -->

The Classifier strategy's judge answers one number, `p_solve`: the probability
that the Starts on class completes the whole task correctly on a fresh run,
plus a one-sentence reason. It reads the operator's forecasting
prompt and capability card, and the task: the conversation's opening user
instruction and its latest follow-up, each redacted and capped at 4,000
characters, with harness wrappers such as `<system-reminder>` stripped first.
It does not read the transcript. ixway ships a starting prompt and card under
`priv/routing/classifier/`; the card describes a generic model and should be
rewritten for your pool. Both files' hashes are recorded on every decision, so
a rewrite is visible in the evidence.

How it runs depends on the profile's `call` option:

- **Deferred** (the default). The judge runs after a request settles, on the
  background routing queue, and its forecast is cached for the session. The
  next request reads the cache. A session that ends after one request is
  never classified, and a request whose upstream failed schedules nothing.
- **Blocking.** The judge runs inside a session's first request, while the
  client waits; every later request reads the cached verdict. A failed call is
  cached too, so a timeout is not paid again on every turn. It requires the
  gateway-wide consent on the [routing policy](routing-policy.md) page.
- **Off.** No judge; the strategy declines.

Timeouts:

- **Blocking judge timeout** (`routing.classifier.timeout_blocking_ms`,
  environment `IXWAY_ROUTING_CLASSIFIER_TIMEOUT_BLOCKING_MS`, default `2000`):
  the longest a first request waits for its forecast.
- **Background judge timeout** (`routing.classifier.timeout_deferred_ms`,
  environment `IXWAY_ROUTING_CLASSIFIER_TIMEOUT_DEFERRED_MS`, default
  `10000`).

A timeout, a client error, an unparseable forecast or a cold cache is a
recorded fallback, never a failed request. The judge is called through this
node's own gateway on an active `role: routing` key
(`mix ixway.gen.key --role routing`), with its model named directly rather
than through a profile, and settles as `ixway_routing`. A deferred or blocking
verdict that changes the class mid-session costs a provider prefix-cache miss
when the pin is off; with the pin on, the verdict acts only on the first
request.

## Escalation judges {: #escalation-judge}
<!-- doc: summary="An escalation judge reads a completed answer after it is served and can latch the session onto the stronger class for later requests." keys="" keywords="escalation judge answer adequate escalate unknown latch epoch deferred answer cap tool excerpts" access="configure_gateway" -->

The Escalation strategy's judge reads one completed answer after it was served
and answers `adequate`, `escalate` or `unknown`. It never retries an
answer already delivered and never replays tool side effects.

It reads:

- the completed text answer, capped at 8,000 characters; a longer answer is
  declined, not graded from a truncation;
- the ask, projected as for the classifier;
- up to four recent tool-result excerpts from the same request, each redacted
  and capped at 1,000 characters. They are context, not proof that tests
  passed.

Only final answers from the Starts on class are eligible, on Anthropic,
OpenAI Chat and Responses traffic, read from memory as the request settles.
Tool calls, interrupted responses, answers no longer held and oversized
answers are excluded and counted.

It runs when the profile sets `call: :deferred`, once per eligible answer, on
the background routing queue, through the same loopback and `role: routing`
key as the classifier judge. The profile's `timeout_ms` (default 10 seconds)
bounds each call. An `escalate` verdict **latches**: later requests in that
session go to the Escalates to class, and nothing later undoes it, so nothing
de-escalates automatically. Unknown and failed judgments do not latch.

Latches are scoped to key, session, profile and generation. The prompt, judge,
pool, mode or `epoch` changing starts a new generation; moving Shadow to
Enforced does not activate Shadow latches. To reset routing live while keeping
history, change the `epoch`. `call: :off` pauses judging and is not a reset.
Each node holds at most 100,000 latches without eviction; at capacity, new
sessions get ordinary routing with the requested floor.

## Experiments {: #experiments}
<!-- doc: summary="An experiment compares System One's choices against an existing profile's routing, from a shadow comparison through a canary to promotion." keys="" keywords="experiment campaign shadow comparison canary promoted control treatment arm qualification calibration incumbent" access="configure_gateway" -->

An experiment (code: a campaign) trials a System One judge connection against
the routing an existing profile already does, the **incumbent**, on your own
traffic. It needs an enabled judge allowed for the profile's
execution location, and a profile not already using the System One strategy.
A profile has at most one experiment that is not stopped, and a deployment at
most 32. Creating one authorizes background judge spend.

The experiment freezes the incumbent's configuration and the judge
connection. If either changes, the experiment stops affecting routing at once,
and moving it to the next phase is refused.

It moves through phases, each a deliberate operator step:

1. **Shadow comparison.** The incumbent dispatches every request. Beside each
   decision, System One's ranking and its source judgments are recorded.
   Inspect eligibility, evaluated requests, usable evidence and where the two
   would differ.
2. **Calibrate.** Freeze a dataset of up to 500 completed judgments and label
   them independently, by a person or a deterministic check, never by the
   judge itself. Sessions are split 60/20/20 into training, validation and
   test.
3. **Canary.** Allowed only once calibration qualifies: for every required
   question, at least the minimum held-out sessions (default 30) and a
   session-balanced Brier score within the limit (default `0.15`). A fixed
   fraction of key-and-session pairs (1% to 50%, default 10%) becomes the
   **treatment arm**, routed by System One; the rest are the **control arm**
   on the incumbent. Assignment is stable across nodes. When System One
   abstains, the incumbent routes.
4. **Record outcomes.** Attach independent outcomes to finished sessions,
   tasks or traces.
5. **Promoted** (code: `active`). Allowed only when the report clears every
   check: enough sessions in both arms (default 30), complete costs and
   outcomes (default 90% outcome coverage), a quality loss no larger than the
   limit (default 5%), a cost improvement at least the minimum (default 5%),
   treatment p95 latency (default 120 seconds) and error rate (default 5%)
   within limits, a complete report window (default 24 hours) and full
   observer coverage. Promotion changes only the experiment's phase: it keeps
   the same treatment fraction and does not rewrite the incumbent profile,
   whose strategy stays as it was. Widening needs a new experiment.

Treatment cost is compared as upstream cost plus judge cost against control
upstream cost. Unknown costs or outcomes block promotion. The report reads at
most 5,000 requests per source in its window; overflow blocks promotion. These
are conservative review aids, not sequential-testing guarantees.

### Stop reasons {: #stop-reasons}

A stop restores the incumbent for every session; pinned sessions keep their
pins. A monitor checks canary and promoted experiments about once a minute.
It stops one whose configuration changed at once, and one that breaches a
guardrail once the treatment arm has the minimum sample.

| Reason | Meaning |
|---|---|
| `operator_stop` | Stopped by an operator. |
| `configuration_changed` | The incumbent profile or the judge connection changed, or the judge was disabled. |
| `report_window_truncated` | The window held more than the report can read. |
| `error_rate` | Treatment error rate exceeded the limit. |
| `latency` | Treatment p95 duration exceeded the limit. |
| `quality` | Treatment success fell below control by more than the allowed loss, on conservative bounds. |
| `cost_per_success` | Treatment cost per success rose above control's, on conservative bounds with complete evidence. |

A stopped experiment is archived after 30 days: its serving evidence and its
place in recent lists are removed, while audit rows, datasets, labels and
ledger links remain.
