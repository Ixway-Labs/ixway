# Classifier strategy

The Classifier strategy (`Ixway.Gateway.Routing.Classifier`) asks a judge
model one question per session: can the cheaper class finish this task? The
judge answers with a probability, and the strategy puts that class first when
the probability reaches a threshold, or the stronger class first when it does
not. It is the only strategy that reads what the user actually asked for, and
it is experimental: read [what it decides](#what-it-decides) before enforcing
it.

## What it decides {: #what-it-decides}
<!-- doc: summary="A judge forecasts once per session whether the Starts on class can finish the task; the threshold decides which of two classes leads." keys="" keywords="classifier judge p_solve forecast experimental starts on escalates to two class session" access="configure_gateway" -->

For each request, the Classifier answers: should this session start on the
**Starts on** class (code: `efficient`, Standard by default) or the
**Escalates to** class (code: `capable`, Frontier by default)?

It answers from a forecast called `p_solve`: the judge's estimate of the
probability that the Starts on class completes the whole task correctly on a
fresh run. The judge reads the conversation's opening instruction, its latest
follow-up, and two files you write: a forecasting prompt and a capability card
describing what your Starts on models can and cannot do. What the judge reads,
how it is redacted and capped, and what it costs are on
[the classifier judge](judges-and-experiments.md#classifier-judge).

- If `p_solve` is at or above the threshold, the Starts on models lead.
- Otherwise the Escalates to models lead.
- The other class follows, then any model with neither class, each group in
  the profile's declared order.

The forecast belongs to the session, not the request. One forecast is made
per client-named session and profile, cached, and read back by every later
request of that session. The strategy never adds or removes a model; it only
reorders the candidates the profile's filters already allowed.

**Pick it** when the other signals cannot see the difficulty you care about:
the Stage strategy reads tool-result history, which is empty before an agent
has run a tool, and the Capability strategy reads a complexity level you
declare per profile. Only the Classifier reads the ask itself.

**Do not pick it** to save money without evidence. It is **experimental**:
shipping it is not a recommendation to enforce it, and the editor labels its
card that way. The upstream router it was modelled on measured this approach
on its own benchmark and found it both less accurate and more expensive than
a free deterministic scorer. Every forecast is a paid judge call in your usage
ledger. Run it in Shadow, replay its decisions, and enforce it only if your
own traffic shows it earns its cost.

## How a request flows {: #how-a-request-flows}
<!-- doc: summary="A request reads its session's cached forecast, compares p_solve with the threshold, and puts one class first; anything missing sends declared order." keys="" keywords="flow forecast cache deferred blocking threshold verdict declared order fallback" access="configure_gateway" -->

{: diagram="classifier-flow" alt="A request with a client-named session reads its session's forecast from a cache that the judge model fills, either after a request settles (deferred) or inside the first request (blocking). If p_solve is at or above the threshold the Starts on class leads, otherwise Escalates to leads; with no forecast, a failed judge or an empty class, declared order is sent with the reason recorded."}

1. **The request arrives** on the profile. With **Call** set to Off the
   strategy declines here. A request authenticated by any ixway role key (the
   judge's own calls among them) is never classified, and neither is a
   request on a key or project in privacy mode. A request with no
   session the client named has nothing to look a forecast up by; a session
   id ixway generated does not count.
2. **The forecast cache** is read, keyed by the session and the profile. It is
   one memory lookup, shared across a cluster's nodes, and an entry lasts 24
   hours from when it was written.
3. **The judge fills the cache.** In Deferred mode it runs in the background
   after a request of the session settles with a successful response, so the
   session's first request always finds the cache empty. In Blocking mode a
   request that finds the cache empty calls the judge itself, waits for the
   answer, and writes it, so only the session's first request pays the wait.
4. **The decision**: `p_solve` is compared with the threshold (default `0.5`).
   The comparison runs on every request, so a changed threshold applies to
   live sessions at once.
5. **The order**: the chosen class's models first, then the other class, then
   unclassed models.
6. **The fallback**: no forecast, a failed or unparseable judge answer, or no
   candidate in the chosen class sends the profile's declared order and
   records why. Under a requested-tier hint the requested floor comes back
   first ([when it cannot decide](#fallback)).

A cached forecast is not cleared when you edit the profile. A new prompt,
card or judge model applies to sessions that are forecast afterwards; a
session already forecast keeps its number until the entry expires.

## Options {: #options}
<!-- doc: summary="The judge model, prompt and card files, call mode, the two classes and the threshold; a gateway-wide threshold setting beats the profile's." keys="" keywords="options judge model prompt_file card_file call deferred blocking off threshold capable efficient starts on escalates to" access="configure_gateway" -->

| Editor label | Code | Values | Default |
|---|---|---|---|
| Judge model | `model` | a model name | required |
| Prompt file | `prompt_file` | a file path | required |
| Capability card file | `card_file` | a file path | required |
| Call | `call` | `deferred`, `blocking`, `off` | `deferred` |
| Escalates to | `capable` | Light, Standard, Frontier | Frontier |
| Starts on | `efficient` | Light, Standard, Frontier | Standard |
| Forecast threshold | `threshold` | `0` to `1` | `0.5` |

- **Judge model.** The model the judge call asks, named directly and never
  through a routing profile: a judge routed through a classified profile
  would end up classifying itself. A provider must serve it.
- **Prompt file** and **Capability card file.** Paths to the system prompt the
  judge follows and to the card describing your Starts on models. Both are
  read when profiles load (a topology save or a restart) and held in memory;
  a missing, unreadable or empty file is refused at save. A relative path the
  working directory lacks is read from the application's own directory, so
  the shipped starting pair, `priv/routing/classifier/prompt.md` and
  `priv/routing/classifier/card.md`, works in a release. The shipped card
  describes a generic model and says so: rewrite it for your pool. Editing a
  file on disk takes effect at the next load, and each file's SHA-256 is
  recorded on every decision, so a rewrite shows in the evidence.
- **Call.** *Deferred: after a request* (`deferred`) judges in the
  background and adds no latency; a session's first request is never
  classified, and a session that ends after one request never is.
  *Blocking: inside the first request* (`blocking`) judges while the client
  waits, up to the blocking judge timeout, and needs the gateway-wide
  consent **Allow blocking classification**
  ([judge calls on the request path](routing-policy.md#on-path-consent));
  without it the profile is refused at save. A cost quote against a Blocking
  profile is refused, because the quote would have to pay for the judge.
  *Off* (`off`) disarms the strategy without editing the profile's models: it
  declines and declared order is sent.
- **Escalates to** and **Starts on.** The two classes the forecast chooses
  between. They must differ. Models of the third class are ranked after both.
- **Forecast threshold.** The threshold: Starts on leads when
  `p_solve` is at or above it. Raising it sends more sessions to Escalates to;
  lowering it sends more to Starts on.

**A gateway-wide threshold beats the profile's.** Once an operator sets
`routing.classifier.threshold` (environment
`IXWAY_ROUTING_CLASSIFIER_THRESHOLD`), it replaces this option on every
Classifier profile, and the editor shows the override. Unset, each profile's
own value applies. See
[overrides of profile options](routing-policy.md#profile-option-overrides).
The judge's timeouts are gateway-wide too, on
[the classifier judge](judges-and-experiments.md#classifier-judge).

A `client` option also exists in code for an alternative judge client; the
editor does not show it, and the default calls the judge through this node's
own gateway.

## Before it can decide {: #readiness}
<!-- doc: summary="What the editor's readiness answer says for Classifier, why, and how to fix it: missing files or judge model, call off, blocking consent, empty classes." keys="" keywords="readiness needs options needs setup available with limits judge model unserved document unreadable blocking consent first request pin" access="configure_gateway" -->

The editor reads the Classifier's readiness from this node's state as one of
[the four answers](routing-profiles.md#when-a-strategy-declines). It can say:

| Editor says | Answer | Why, and the fix |
|---|---|---|
| Choose: judge model, prompt file, capability card file. | Needs options | A required option is empty. Fill in the ones named. |
| Call is off, so it declines. | Needs setup | Call is Off. Set Deferred or Blocking. |
| Allow blocking classification is off. | Needs setup | Turn on [Allow blocking classification](routing-policy.md#on-path-consent), or choose Deferred. |
| Deferred: each session's first request falls back until its forecast is cached. | Available with limits | How Deferred works. Choose Blocking only if the first request must be classified. |
| *path* cannot be read. | Needs setup | The prompt or card file is not loaded and does not exist where a load would read it: the path as given, or, for a relative path the working directory lacks, the same path under the application's own directory. Fix the path or the file. |
| No provider serves the judge model *name*. | Needs setup | Add a provider that serves it, or name one that is served ([model specs](providers-and-models.md#model-specs)). |
| No Standard model for Starts on; when the forecast picks it, the request falls back to declared order. | Available with limits | The profile has no model of the Starts on class. When the forecast picks the class that is present, it decides as usual; when it picks the empty one, the strategy does not decide and records `tier_not_in_candidates`. Add a model of that class, or change Starts on. |
| No Frontier model for Escalates to; when the forecast picks it, the request falls back to declared order. | Available with limits | The same for Escalates to. |

With the session pin on, the editor adds a note. For a Deferred profile it
reads "The session pin is on, and each session's first request falls back,
so it never moves a session": that first request always falls back and the
pin holds the session there. For a Blocking profile it reads "The session pin
is on, so it decides only each session's first request"
([Shadow and Enforced](#shadow-and-enforced)).

While capture is off, a Deferred profile also notes that the judge reads
each request from memory as it settles. The forecast is still made: the ask
comes from the bytes in memory, not the stored thread (ADR-0283). A forecast
still waiting after ten minutes or a restart falls back.

Readiness does not check for the judge's key. The judge is called on this
node's active `role: routing` key; without one, every judge call fails and is
recorded as a fallback.

## Shadow and Enforced {: #shadow-and-enforced}
<!-- doc: summary="In both modes the judge runs and is paid for; Shadow records the ranking and sends declared order, Enforced sends it. The pin limits it to the first request." keys="" keywords="shadow enforced pin session affinity cost judge paid prompt cache miss deferred second request" access="configure_gateway" -->

The strategy runs identically in both modes; only what is sent differs
([Shadow, Enforced and the session pin](routing-profiles.md#shadow-and-enforced)).

- **Shadow** records the forecast, the chosen class and the ranking, then
  sends declared order. **The judge still runs and is still paid for**: a
  Deferred forecast is scheduled after each session's settled request until
  one succeeds, and a Blocking call still holds the first request. Shadow is
  how you collect forecasts to replay.
- **Enforced** sends the ranking. A Blocking profile acts from a session's
  first request; a Deferred one from the first request after its forecast
  lands, usually the second.

The session pin decides whether the verdict can act at all:

| Call | Pin on | Pin off |
|---|---|---|
| Deferred | The first request falls back to declared order and the pin holds the session there, so the verdict never moves it. | The first request uses declared order; later requests follow the verdict, and the switch costs one provider prompt-cache miss. |
| Blocking | The first request follows the verdict and the pin holds it. | The same: every request reads the same cached verdict, so the class does not change while the entry lasts. |

Neither pin setting is chosen for you. There is no mode restriction on the
strategy itself; a requested-tier hint needs Enforced, as for every strategy
([the requested tier](routing-profiles.md#requested-tier)).

## When it cannot decide {: #fallback}
<!-- doc: summary="Call off declines; every other gap ranks declared order with a recorded reason, and under a hint the requested floor is reinstated." keys="" keywords="fallback declined declared order reason no_cached_verdict ixway_role_key privacy_mode consent_withdrawn cached_error tier_not_in_candidates floor reinstated" access="configure_gateway" -->

The strategy stands aside in two ways (see
[when a strategy cannot decide](routing-profiles.md#when-a-strategy-declines)):

- It **declines** only with Call set to Off. The router records `declined`.
- It **falls back while ranking** in every other case: it returns the
  profile's declared order with a reason, and that order is sent in either
  mode. Under Enforced the decision still reads `reason: strategy`, because a
  ranking was returned; the fallback reason is what says nothing decided.

| Recorded reason | When |
|---|---|
| `ixway_role_key` | The request came on an ixway role key; the role is recorded with it. |
| `privacy_mode` | The key or its project is in privacy mode: the judge is not called and no cached forecast is read. |
| `no_session_id` | The client named no session. |
| `no_cached_verdict` | Deferred, and this session has no forecast yet: every first request. |
| `consent_withdrawn` | Blocking, the cache is empty, and blocking consent has been turned off since the profile loaded. |
| `no_ask_in_body` | Blocking, and the request has no user message with an ask once harness wrappers are removed. |
| `document_not_loaded` | Blocking, and this node has no loaded prompt or card for the configured path. |
| `client_error` | Blocking, and the judge call failed: a timeout, an error status, or an answer with no valid `p_solve`. |
| `cached_error` | The cache holds a failed forecast instead of a number. |
| `tier_not_in_candidates` | The forecast chose a class with no model among the candidates. |

A failed forecast is cached on purpose, so a judge that timed out is not
waited on again every turn. In Blocking mode it stands until the entry
expires. In Deferred mode the next settled request of the session tries again,
so a passing judge outage heals.

If the strategy itself raises or returns something other than a reordering,
the router records that as its own fallback, and declared order is sent.

**The requested tier.** On a profile whose requested tier is a hint, any
decision with a fallback reason gets the client's requested class back as a
floor before dispatch, recorded as `floor_reinstated` with the reason. A cold
cache or a failed judge therefore routes at the class the client asked for,
never below it ([the requested tier](routing-profiles.md#requested-tier)).

## Reading its decisions {: #reading-decisions}
<!-- doc: summary="Each Classifier decision records p_solve, threshold, verdict, where the forecast came from and the file revisions; decided means no fallback reason." keys="" keywords="decisions replay p_solve threshold verdict decision_source cached_forecast blocking_forecast revision routing.eval audit seven day" access="configure_gateway" -->

Every decision the Classifier records carries:

- **Verdict**: `efficient` (Starts on led) or `capable` (Escalates to led),
  empty on a fallback.
- **`p_solve` and `threshold`**: the forecast and the threshold actually in
  force, including a gateway-wide override. Both are empty on a fallback.
- **Where the forecast came from**: `decision_source` is `blocking_forecast`
  for a judge called inside this request, `cached_forecast` for a cache read,
  or `replayed_forecast` in a replay. The features also record `source`
  (`deferred` or `blocking`, whichever wrote the entry) and the entry's age.
  A cache read and a judge call rank the same way; only one of them cost
  money.
- **Configuration**: the call mode, the judge model, and the revisions of the
  prompt file, the card file and the text projection the judge read.
- **Counts** of candidates in each class and unclassed, and **scores**:
  `p_solve` for each Starts on model, `1 - p_solve` for each Escalates to
  model, `0` for unclassed models.
- **Crux**: on a Blocking judge call, the judge's one-sentence reason.
- **Fallback**: the reason from [the table above](#fallback), or empty.

**Decided** means the fallback is empty. Mode alone does not tell you: an
Enforced profile records `reason: strategy` on its fallbacks too.

Read them in three places:

- The profile's own seven-day view, which counts decided, declined and fell
  back with each reason.
- `/routing?profile=<name>`, decision by decision.
- `mix ixway.audit`, which reports disagreement per profile.

The Classifier replays from the recorded `p_solve` without calling the judge
again, so **Draft replay** offers a threshold slider for it, and a
decision another strategy recorded cannot be replayed under it
([replay before enforcing](routing-profiles.md#replay)). A replay shows where
requests would go and what they would cost, never whether the answers would
be as good. `mix ixway.routing.eval` adds agreement and outcome labels over a
window of recorded decisions.
