# System One strategy

System One (code: `Ixway.Gateway.Routing.SystemOne`) routes from judgments a
judge model made about earlier requests in the same session. The judge runs
in the background, after a request settles. The request path never calls it:
it reads a per-node cache of those judgments and reorders the profile's
models from what it finds. When it finds nothing usable, it falls back to an
order you choose. The judge connection itself, what it reads and what it
costs are on [judges and experiments](judges-and-experiments.md#system-one).

## What it decides {: #what-it-decides}
<!-- doc: summary="Reorders models from background judge verdicts on earlier requests: escalate after an inadequate answer, or prefer adequate cheaper models." keys="" keywords="system one judge background evidence escalate adequate experimental cache purpose answer task combined" access="configure_gateway" -->

For each request, System One asks one question: **has the judge already said
something about this ask in this session?** An ask is the session's opening
instruction from the person and their latest one, after the harness's
scaffolding is removed. Two kinds of judgment can answer, depending on the
**Scoring basis** option:

- **Earlier answers** (`answer`): the judge read an answer that a Starts on
  model gave earlier for this ask and found it inadequate for a reason to do
  with the model, not the environment. From then on, every request with that
  ask in that session puts the **Escalates to** class at the front. The latch
  does not expire while the evidence's scope is unchanged.
- **Model fit for the task** (`task`): the judge read the task and each
  model's capability card and scored whether each model is adequate. Models
  scoring at or above the threshold go to the front, cheapest first when
  every one of them has a known price and the request's token counts are
  known, otherwise in the profile's order. The rest follow in the profile's
  order. Task judgments go stale after the judge connection's freshness
  window (default 15 minutes).
- **Both** (`combined`): an answer escalation, when there is
  one, wins; otherwise task adequacy applies. The judge may be called twice
  per settled request.

What it reads on the request path: the virtual key, the client-named session,
the ask, the profile and the cache. Judgments are scoped to all of these and
to a *generation*: a fingerprint of the profile's models, mode, session pin,
requested tier, execution location, every System One option, and the judge
connection's content. Change any of them and earlier judgments stop applying;
the session starts again with none.

Pick System One when you want routing informed by a model's reading of the
actual work, and can pay for that reading: every judgment is a paid call in
the usage ledger, and **choosing System One on a profile authorizes those
calls even in Shadow**. Do not pick it for traffic without client-named
sessions, or for one-request sessions: a first request never has a judgment.

System One is **experimental** (it is in
`Ixway.Gateway.Routing.Catalog.experimental?/1`, and the editor labels its
card so). Shipping it is not a recommendation to enforce it. Its verdicts are
judgments from bounded evidence, not measured probabilities of success, and
the judge's thresholds are uncalibrated until you calibrate them. The route
to enforcing it on real traffic is an
[experiment](judges-and-experiments.md#experiments): a shadow comparison, a
calibration on independently labelled judgments, then a canary.

## How a request flows {: #how-a-request-flows}
<!-- doc: summary="The request path reads only the evidence cache; judgments come from earlier requests in the session, judged in the background after they settle." keys="" keywords="flow cache lookup background judgment evidence generation ask hash fallback" access="configure_gateway" -->

{: diagram="system-one-flow" alt="An earlier request in the session is judged in the background and its verdict is published to an evidence cache on each node. The current request only reads that cache: answer evidence moves the Escalates to class to the front, task evidence puts qualified models first by cost, and with no usable evidence the profile's Without evidence order is sent and the reason recorded."}

1. **Earlier request, in the background.** After a request on this profile
   settles, ixway schedules a judgment if the request reached the cache
   lookup (step 4) and its session was named by the client. An answer is
   judged only if a Starts on model produced it, and not again once the ask
   has latched. A task is judged at most once per ask per freshness window.
   The judge connection's sampling, rate and budget limits apply. A verdict
   that should route (an escalation, or a completed task judgment) is
   published to every node's cache.
2. **This request: who and which session.** A request on an ixway role key,
   such as a judge's own call, falls back at once, as does a request with no
   session.
3. **The judge connection.** The connection named by **Judge** must exist, be
   enabled, and be allowed for the profile's execution location: a profile
   limited to local execution needs a judge declared local.
4. **The ask.** The request body is projected into its ask. A request
   carrying an image, audio, video, document or file block, or one too large
   to scan within a fixed structural budget, has no ask and falls back.
5. **Cache read.** One lookup by key, session, profile, generation and ask.
   No judge call, no database read. Task evidence older than the freshness
   window is dropped here.
6. **Decision.** Unless the purpose is `task`, answer evidence wins: the
   Escalates to class moves to the front, keeping the profile's order within
   each group. Otherwise, unless the purpose is `answer`, task evidence ranks
   the qualified models first.
7. **Fallback.** With nothing usable, the **Without evidence** order is
   returned and the reason recorded. Steps 2 to 4 always fall back to
   declared order; the Stage choice applies from step 5 on
   ([below](#fallback)).

## Options {: #options}
<!-- doc: summary="Judge, Scoring basis, Without evidence, Starts on, Escalates to and the judge threshold: what each System One option changes." keys="" keywords="options judge profile purpose evaluate fallback without evidence declared stage capable efficient starts on escalates to threshold" access="configure_gateway" -->

| Editor label | Code | Values | Default | What changing it does |
|---|---|---|---|---|
| Judge | `profile` | a judge connection's name | none; required | Which connection's judgments this profile reads and pays for. |
| Scoring basis | `purpose` | Earlier answers (`answer`), Model fit for the task (`task`), Both (`combined`) | `answer` | Which judgments are made and read. `task` and `combined` need a capability card for every model; one is generated for a model the judge has none for, when its spec or the bundled catalogue describes it. |
| Without evidence | `fallback` | Declared order (`declared`), Stage (`stage`) | `declared` | The order returned when there is no usable judgment. |
| Starts on | `efficient` | Light, Standard, Frontier | Standard | Only answers from this class are judged for escalation. Also Stage's efficient tier when Stage is the fallback. |
| Escalates to | `capable` | Light, Standard, Frontier | Frontier | The class an answer escalation moves to the front. Also Stage's capable tier. Must differ from Starts on. |
| Judge threshold (blank: the judge's own) | `threshold` | above 0.5, up to 1 | blank | The adequacy score a model needs to qualify under task evidence. Blank uses the connection's `threshold` (default 0.9). |

Three things are easy to miss:

- **The threshold applies only to task evidence.** Whether an answer
  escalates is decided when it is judged, against the connection's own
  `answer_threshold`, not this option.
- **Every option is part of the generation.** Changing any of them, the
  threshold included, makes earlier judgments stop applying. To see what a
  different threshold would have done without losing evidence, use the
  replay's threshold slider ([replay](routing-profiles.md#what-would-change)).
- **Stage as the fallback runs with Stage's defaults** for its own options,
  not System One's threshold, and the gateway-wide Stage overrides reach it
  ([overrides](routing-policy.md#profile-option-overrides)). No gateway-wide
  setting overrides a System One option.

How Stage orders the classes is on its own
[page](routing-strategy-stage.md#what-it-decides).

## Before it can decide {: #readiness}
<!-- doc: summary="What System One's readiness reasons mean: a missing, disabled or non-local judge, missing capability cards, empty classes, and the first request." keys="" keywords="readiness judge missing disabled residency local capability cards first request starts on escalates to empty pin" access="configure_gateway" -->

The editor reads System One's readiness from this node, as one of
[the four answers](routing-profiles.md#when-a-strategy-declines). Its best
answer is **Available with limits**, never Available, because every
session's first request falls back.

| The editor says | Answer | Why, and the fix |
|---|---|---|
| Choose: judge. | Needs options | Judge is required. Pick a connection, or add one under Judges. |
| That judge is not configured. | Needs setup | The named connection does not exist on this gateway. Pick another, or create it under Judges. |
| The judge is turned off. | Needs setup | The connection is not enabled, so nothing is judged and its evidence is not read. Enable it under Judges. |
| This profile runs locally only, and the judge is not declared local. | Needs setup | The profile is limited to local execution. Use a judge declared local, or lift the limit. |
| *N* of *M* models have no capability card: no card on the judge, the model's spec or the bundled catalogue. | Needs setup | Shown for `task` and `combined`. Task judgments need a card for every model. A model whose spec has no card and that the bundled catalogue does not know gets none. Write its card on the judge connection, or add one to the model under Providers & Models. |
| Each session's first request has no judgment yet and falls back. | Available with limits | Always shown. Judgments come from earlier requests, so a first request has none. Nothing to fix. |
| No *Class* model for Starts on, so no answer is judged and answer escalation never applies. | Available with limits | The profile has no model of the Starts on class. Only answers from that class are judged for escalation, so no escalation evidence ever forms. Task evidence is unaffected. Add a model of that class or change Starts on. |
| No *Class* model for Escalates to, so an escalation falls back to the Without evidence order. | Available with limits | The profile has no model of the Escalates to class. An answer escalation then has nowhere to go and falls back as `capable_tier_unavailable`. Add a model of that class or change Escalates to. |

Four notes may appear beside the answer:

- **"The session pin is on, and each session's first request falls back,
  so it never moves a session."** The pin runs after the strategy and wins. For
  System One that matters more than for most strategies: the first request,
  the only one the pin leaves to the strategy, is the one System One never
  has evidence for. With the pin on, System One can record a ranking but
  cannot move a session. Turn the pin off to let it act.
- **"This installation stores no request bodies, so the judge reads each
  request from memory as it settles."** Shown while capture is off. The
  judge still decides: settlement hands it the ask and answer from the
  bytes in memory (ADR-0283). A judgment still waiting after ten minutes or
  a restart falls back, and past requests cannot be judged again offline.
- **"*N* of *M* capability cards are generated from the model's spec or
  the bundled catalogue."** A model with no card on the judge gets one
  generated each time cards are read: its spec's card or catalogue
  description, then its capability class, the price Ixway bills, its context
  window and declared features (ADR-0284). Write a card on the judge to use
  your own words instead.
- **Readiness is per node, and partial.** It does not see the cache, the
  judge's limits, or whether requests carry client-named sessions and
  text-only asks, so a profile Available with limits can still fall back on
  most requests ([read its decisions](#reading-decisions)).

## Shadow and Enforced {: #shadow-and-enforced}
<!-- doc: summary="In Shadow System One records its ranking and pays for judgments; Enforced sends it. The session pin stops it moving a session." keys="" keywords="shadow enforced mode pin session paid judgments experiment canary reason strategy" access="configure_gateway" -->

The mode works as for every strategy
([Shadow, Enforced and the session pin](routing-profiles.md#shadow-and-enforced)).
For System One specifically:

- **Shadow** records System One's ranking, its verdict and the judgment it
  used, then sends declared order. **Judgments are still scheduled and paid
  for**: Shadow is how evidence accumulates, and it costs the same as
  Enforced to keep warm.
- **Enforced** sends System One's ranking. When it falls back, it sends the
  fallback order, which is Stage's ranking if Without evidence is Stage. The
  decision is recorded with `reason: strategy` either way, so read the
  recorded fallback, not the reason, to know whether it decided.
- **Switching mode changes the generation.** Evidence gathered in Shadow
  does not carry into Enforced; sessions start again without judgments.
- **The session pin** keeps a session on the model its first request used.
  Since that first request always falls back, leave the pin off for System
  One to act; each move it then makes costs a prompt-cache miss.

There is no System One–specific mode restriction. A profile that treats the
requested tier as a hint must be Enforced, as for any strategy.

An [experiment](judges-and-experiments.md#experiments) is a separate way to
run System One: beside a profile that uses some other strategy, it ranks
every request in a shadow comparison and later routes a fixed fraction of
sessions. An experiment needs a profile that is not already using the System
One strategy.

## When it cannot decide {: #fallback}
<!-- doc: summary="System One never declines; it falls back while ranking, to declared order or Stage, with a recorded reason, and a hint's requested floor returns." keys="" keywords="fallback reason no_session ask_unavailable none unavailable no_evidence capable_tier_unavailable incomplete_candidate_evidence unknown_task no_qualified_candidate floor reinstated" access="configure_gateway" -->

System One does not decline. It always returns an order, and when it has no
verdict to act on it **falls back while ranking**: the order it returns is
the fallback order, and the reason is recorded in its replay. Which order
depends on where it stopped.

Before the cache is read, the fallback is always **declared order**, whatever
Without evidence says, and no judgment is scheduled from the request:

| Reason | Meaning |
|---|---|
| `internal_request` | The request is on an ixway role key, such as a judge's own call. |
| `no_session` | The request carries no session. |
| `profile_unavailable` | The judge connection named by Judge does not exist. |
| `judge_disabled` | The judge connection is turned off. |
| `judge_residency` | The profile runs locally only and the judge is not declared local. |
| `ask_unavailable` | No ask could be read: no instruction from the person, an image, audio or file anywhere in the conversation, or more than 50,000 content parts. Tool definitions and history length do not count. |

From the cache read on, the fallback is the **Without evidence** order,
declared or Stage:

| Reason | Meaning |
|---|---|
| `none` | No judgment for this key, session, ask and generation. Every first request, and every request after a new instruction until it is judged. |
| `unavailable` | The cache is not warmed yet on this node, or is full (100,000 scopes per node) and this scope is not in it. |
| `no_evidence` | Evidence exists but none for what the profile has the judge score, or task evidence was older than the freshness window. |
| `capable_tier_unavailable` | An answer escalation applies, but no candidate is of the Escalates to class. |
| `incomplete_candidate_evidence` | The task judgment has no score for one of the candidates. |
| `unknown_task` | The judge could not say what kind of work the task is. |
| `no_qualified_candidate` | No candidate reached the threshold. |

**The requested tier.** Under a hint, the client's requested class is waived
only for a strategy that decides. Every System One fallback, Stage's ranking
included, carries a reason, so the router puts the requested floor back
before dispatch and records `floor_reinstated` with that reason
([the requested tier](routing-profiles.md#requested-tier)).

## Reading its decisions {: #reading-decisions}
<!-- doc: summary="What a System One decision records: verdict, fallback reason, the policy, the judgment it used and timings; decided means no fallback reason." keys="" keywords="decision replay verdict answer_escalation candidate_adequacy fallback evidence judgment generation ask_hash audit routing profile seven day" access="configure_gateway" -->

Each decision records System One's replay (`strategy: "system_one"`):

- **verdict**: `answer_escalation`, `candidate_adequacy`, or `fallback`.
- **fallback**: the reason from [the tables above](#fallback), or empty.
- **policy**: what the judge scores (`purpose`), the threshold in force, the Escalates to
  class, the Without evidence choice, and, under task evidence, each
  candidate's estimated cost.
- **evidence**: for each purpose used, the judgment's id, its source
  request, the judge call's ledger request, the model that answered, the
  connection and question revisions, the judge's answers, its verdict and
  when it was made. The ask's text is never recorded, only its hash.
- **feature values**: the generation, the ask hash, the connection name, the
  candidates, the evidence's age, and the time spent projecting the ask and
  reading the cache.
- **stage**: Stage's own record and ranking when Without evidence is Stage.

**Decided** means the replay carries no fallback reason: the verdict is
`answer_escalation` or `candidate_adequacy`. An Enforced decision records
`reason: strategy` even when it fell back, so the recorded reason alone does
not say System One decided.

Where to read them:

- The profile's **seven-day view** shows how often the strategy decided or
  fell back, with each reason, and flags an Enforced profile that decided
  under half of at least ten requests.
- `/routing?profile=<name>` lists decisions one by one.
- `mix ixway.audit` reports disagreement per profile.
- **Replay** re-runs recorded decisions from the recorded judgment evidence
  ([replay](routing-profiles.md#replay)). Its threshold slider re-reads the
  recorded task scores at another threshold, and a recorded Stage fallback
  keeps the order Stage gave at the time. A replay shows where requests
  would have gone and what they would have cost, never whether the answers
  would have been as good.

Judge spend is in the usage ledger as `ixway_routing`
([judges](judges-and-experiments.md#judges)).
