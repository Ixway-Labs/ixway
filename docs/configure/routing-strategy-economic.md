# Economic strategy

The Economic strategy (`Ixway.Gateway.Routing.Economic`) orders a profile's
models by cost, with time priced in dollars, from a plan compiled in the
background. The expensive work (reading prices, model specs and queue depth,
scoring every model for every request size) happens once a minute, off the
request path. A request only looks up the part of the plan that fits its size
and priority, and takes that part's order. Nothing is measured or judged per
request.

## What it decides {: #what-it-decides}
<!-- doc: summary="Economic orders a profile's models by cost plus priced time, from a plan compiled each minute, for the request's size and priority." keys="" keywords="economic cost price latency value plan compiled bucket declared performance model specs when to use" access="configure_gateway" -->

For each request, Economic answers one question: of the models that passed
the profile's filters, which is cheapest for a request of this size and
priority once each second of waiting is given a price?

It reads:

- **The compiled plan** for the profile, held in memory on each node. The plan
  is built from the declared performance in Model specs, the prices in force,
  the queue at each backend, and, for ChatGPT connections, each account's quota.
- **The request's size**: its estimated input tokens (body bytes divided by
  four) and its output cap (`max_tokens`, `max_output_tokens` or
  `max_completion_tokens`, the largest if several are set).
- **Its priority**: `x-ixway-priority: batch` or `low` reads the plan's batch
  half; anything else, including no header, reads the interactive half.

It moves to the front the model whose account is available, that meets the
profile's first-token target, and that has the lowest score: estimated cost
plus **Value of one second** times estimated seconds. It does not read quality
classes. Light, Standard and Frontier matter only through the profile's
minimum quality and the other hard filters, which run before it; Economic
then orders whatever passed. Fallback models are held back and are not part
of the plan.

**Pick it** when every model has a price you trust and a declared speed you
are willing to stand behind, and you want the cheapest adequate model to lead.
It is also the strategy batch scheduling reads: deferring batch items to a
cheaper price window needs an Economic profile that is Enforced and unpinned
(see [dispatch and batches](routing-policy.md#dispatch-and-batches)).

**Do not pick it** to protect answer quality: it ranks on declared numbers and
prices, never on whether a cheaper model can do the task. Put that limit in
the profile's minimum quality, or use a strategy that reads the request. It
also cannot plan a profile that includes a subscription backend other than a
ChatGPT connection, because such a backend has no per-request cost. To rank on
measured speed instead of declared speed, see the
[measured strategies](routing-profiles.md#strategies-measured).

Economic is **not experimental**: shipping it is a recommendation that it can
be Enforced once it is ready.

## How a request flows {: #how-a-request-flows}
<!-- doc: summary="A request picks a size bucket from the current plan and takes its order; an expired or mismatched plan, or an oversized request, declines." keys="" keywords="flow bucket lookup plan cache priority input output size decline declared order" access="configure_gateway" -->

{: diagram="economic-flow" alt="A request's estimated input tokens, output cap and priority are looked up in this node's plan cache. If the plan is current, built for these models and this value of one second, and a size bucket holds the request, the bucket's order is used: available accounts first, then models within the first-token target, then lowest cost plus priced time. Enforced sends that order and Shadow only records it. Otherwise the strategy declines and declared order is sent."}

1. **The request arrives** with its estimated input tokens, its output cap and
   its priority. A request with no output cap is treated as asking for
   65,536 output tokens, the largest size the plan covers.
2. **The plan is fetched** from this node's plan cache. It must be unexpired:
   the current time falls inside its ten-minute window and inside one of its
   price segments.
3. **The plan is checked against the profile.** It must list the profile's
   present models in the same order, and it must have been compiled for the
   profile's current **Value of one second**.
4. **A size bucket is chosen**: the smallest one in the request's priority
   half whose input and output limits both hold the request. Input limits are
   1,024, 8,192, 65,536 and 1,048,576 tokens; output limits are 256, 2,048,
   8,192 and 65,536 tokens.
5. **The bucket's order is applied** to the candidates that survived the
   filters. A model a filter removed is skipped; the rest keep the plan's
   order.
6. **Enforced sends that order; Shadow records it** and sends declared order.
   Cooldowns and the session pin come after either way.

If any of steps 2 to 5 fails, the strategy declines and declared order is
sent. See [when it cannot decide](#fallback).

### How the plan is built {: #how-the-plan-is-built}

{: diagram="economic-plan" alt="Once a minute a background job reads Model specs, the prices in force and the current queue depth, and compiles ten minutes of plan, split wherever a price changes, with a scored order for each priority and size bucket. A complete plan is stored and each node loads it into its plan cache; if any model lacks a declared speed or a cost, no plan is stored and the profile declines."}

A background job runs every minute. For each profile that uses Economic it
compiles a plan valid for the next ten minutes, split into segments at every
moment a price row starts or ends in that window, and at every ChatGPT account
quota reset. Each segment holds 32 buckets: two priorities, four input sizes
and four output sizes. The plan is stored with every fact it was built from,
and each node loads the newest one when it is published and every 30 seconds.

A node keeps a plan only while it still matches: the same models, strategy,
options, minimum quality, execution location, maximum rate and first-token
target; the same Model specs and dispatch capacity settings; and the same
prices. Editing Model specs, dispatch capacity, the gateway topology or the
price table clears every Economic plan on the node and queues a rebuild, so
Economic profiles decline for the moments until it lands. If the job stops
running, the last plan expires ten minutes after it was compiled.

**If any model lacks a fact, no plan is stored for the profile.** A model
needs a declared first-token time and output rate in Model specs, and a cost:
a declared marginal cost per second, input and output prices that are not a
hardware amortization, or, for a ChatGPT connection, the account's
per-request cost. A missing price is never treated as free.

### How a score is formed {: #score}

For every model in every bucket the plan estimates, from declarations rather
than measurements:

- **Time.** The declared first-token time, plus the bucket's output size
  divided by the declared output rate, plus the projected queue wait at the
  model's backend.
- **Cost.** One of, in this order: the account's per-request cost for a
  ChatGPT connection (its declared cost plus a charge that grows with the
  share of quota used); the declared marginal cost per second times the
  generation time, without the wait; or the bucket's input and output sizes
  at the per-token prices.
- **Score.** Cost plus **Value of one second** times the time in seconds.

Sizes are each bucket's upper limit, so a 2,000-token request is costed as an
8,192-token one. The queue wait counts the requests ahead at the backend's
capacity group (waiters plus work in flight across the fleet beyond its
concurrency limit) times the backend's measured mean duration, divided by
the limit. With no measured duration it uses the declared first-token time
plus 2,048 tokens at the declared rate; with no limit set it assumes one
slot. Batch buckets also count pending batch items. The queue is read when the
plan is compiled, not when the request arrives.

The order is then: models whose account is available first (a ChatGPT
account out of quota goes last); then models whose first-token time plus
queue wait stays within the profile's first-token target (2,000 ms for
interactive, none for batch or unset); then the lowest score; then backend
and model name, alphabetically, to break ties.

## Options {: #options}
<!-- doc: summary="Economic has one option, the dollar value of one second of generation and waiting, from 0 to 1000; 0 ranks on cost alone." keys="" keywords="latency_usd_per_second value of one second usd option cost alone latency weight" access="configure_gateway" -->

| Label | Code | Allowed | Default | What it does |
|---|---|---|---|---|
| Value of one second (USD) | `latency_usd_per_second` | `0` to `1000` | `0.0` | What one second of generation and queue wait is worth, added to each model's cost before ranking. |

At `0.0` the plan ranks on estimated cost alone; speed matters only through
the first-token target, and then the name breaks ties. At `0.01` each second
costs one cent, so a model ten seconds slower for a request must be at least
ten cents cheaper to lead. Larger values move faster models up.

The plan is compiled for one value. Changing it makes the current plan stale,
and the profile declines until the new one is compiled, normally within a
minute of saving. No other key is accepted.

No gateway-wide setting overrides this option. Every profile's own value
applies. The declared performance it reads is the Model specs setting, which
belongs to [Model specs](providers-and-models.md#model-specs).

## Before it can decide {: #readiness}
<!-- doc: summary="Economic needs declared performance and a cost for every model, and a current compiled plan before it decides." keys="" keywords="readiness declared performance model specs unpriced local cost marginal plan not compiled pin note needs setup" access="configure_gateway" -->

The profile editor reads this node's state and gives one of
[the four answers](routing-profiles.md#when-a-strategy-declines). Economic
has no required option. Each reason below stops it deciding on every request.

- **"N of M models have no declared performance in Model specs."** The plan
  needs a first-token time and output rate for every model, and Model specs
  has no row for these `backend/model` pairs. Add one per model, with
  `ttft_ms`, `output_tps`, an optional `marginal_usd_per_second` and a
  `source_ref` saying where the numbers came from. See
  [Model specs](providers-and-models.md#model-specs). These are declarations,
  not measurements: the plan believes them.
- **"N cloud models are unpriced; an unknown price is never free."** A cloud
  model needs an input and an output price in force today, or a
  `marginal_usd_per_second` in Model specs. A model on a ChatGPT connection
  is costed from its account instead, so it needs no price row while this
  node holds the account's quota snapshot. Any other subscription-billed
  model counts as unpriced here and can never be planned. Add prices on the
  [price table](pricing.md#price-table), or take the model out of the
  profile. See [unpriced is never $0](pricing.md#unpriced).
- **"N local models have no cost: declare a cost per second in Model specs,
  or price them."** A local model needs a `marginal_usd_per_second` in
  [Model specs](providers-and-models.md#model-specs), or per-token prices
  that are not a hardware amortization.
- **"No current plan for these models and options; one compiles within a
  minute of saving."** No plan in this node's cache matches the profile as it
  stands. A draft never has one: the plan is compiled for a saved profile,
  and every edit changes what it must match. Save, and recheck after a
  minute.

These cost checks are the plan compiler's own, so a model they pass is one
the plan accepts. If the plan reason persists after the others are fixed, the
cause is outside the profile: a stopped background job queue leaves no current
plan.

One note can appear whatever the answer: **"The session pin is on, so it
decides only each session's first request."** See
[Shadow and Enforced](#shadow-and-enforced).

Readiness describes this node. Plans are loaded per node, so a node that has
not yet loaded the newest plan can answer differently for up to 30 seconds.

## Shadow and Enforced {: #shadow-and-enforced}
<!-- doc: summary="Shadow records Economic's bucket order and sends declared order; Enforced sends it. With the session pin on it acts only on a session's first request." keys="" keywords="shadow enforced mode pin session first request batch scheduling unpinned" access="configure_gateway" -->

Economic runs the same lookup in both modes and has no mode restriction.

- **Shadow** records the bucket's order, and whether it agreed with what was
  sent, then sends declared order. Use it to see where Economic would send
  traffic while declarations and prices are checked.
- **Enforced** sends the bucket's order, recorded as `reason: strategy`, even
  when that order matches declared order.

The plan prices each request on its own, so the order can change from one
request to the next as sizes, priorities, prices and queues change. The
[session pin](routing-profiles.md#shadow-and-enforced) runs after the strategy
and wins: with it on, Economic chooses a session's first model and every later
request follows it, which keeps the provider's prompt cache warm. Turn the pin
off to let Economic choose per request, knowing each switch costs a cache
miss.

Batch scheduling into a cheaper price window applies only to an Economic
profile that is Enforced with the pin off. In Shadow, or pinned, batch items
run immediately.

## When it cannot decide {: #fallback}
<!-- doc: summary="Economic only declines, never ranks with a fallback; declared order is sent, recorded as declined, and a hint's requested floor returns." keys="" keywords="fallback declined declared order expired plan incomplete facts oversized request floor reinstated" access="configure_gateway" -->

Economic either takes a bucket's order or declines. It never returns a
ranking with a fallback reason. It declines when:

- no plan for the profile is in this node's cache: never compiled,
  incomplete facts, or cleared by an edit and not yet rebuilt;
- the plan has expired;
- the plan was built for a different list of models, or a different order;
- the plan was built for a different **Value of one second**;
- the request is larger than the largest bucket: more than 1,048,576
  estimated input tokens or an output cap above 65,536;
- a candidate is missing from the bucket's order.

A decline is recorded with the fallback reason `declined`, and declared order
is sent in either mode. If the strategy itself raised or exited, which is a
defect, the reason names that instead and declared order is still sent.

Under a profile that treats the requested tier as a hint, a decline is not a
decision, so the router puts the requested class floor back before dispatch
and records `floor_reinstated: declined`. See
[the requested tier](routing-profiles.md#requested-tier).

Declining is quiet: the request is served and no error appears. An Enforced
Economic profile whose background job has stopped, or whose models lost a
price, sends declared order on every request.

## Reading its decisions {: #reading-decisions}
<!-- doc: summary="An Economic decision records the plan generation and the whole bucket it used, with each model's cost, time and score, so it can be replayed." keys="" keywords="decision record replay generation bucket scores cost_usd latency_ms slo_breach compiled_plan audit routing profile view" access="configure_gateway" -->

A decision Economic made records:

| Field | Value |
|---|---|
| strategy | `economic` |
| version | the plan's generation: a hash of the segment that answered |
| verdict | `compiled_plan` |
| fallback | empty, which is what makes it a decision |
| feature values | the whole bucket used: priority, input and output limits, first-token target, and the value of one second |
| scores | per model: `cost_usd`, `latency_ms` (time including queue wait), `ttft_ms` (first token plus queue wait), `slo_breach`, `account_available` and `score`, in ranked order |

A declined request's record carries no generation, bucket or scores, only the
fallback reason `declined`.

**Decided** means the replay carries no fallback reason. Read Economic's share
of decided requests in the profile's seven-day view, which counts decided,
declined and fell back, with each reason. `/routing?profile=<name>` lists each
decision, and `mix ixway.audit` reports disagreement per profile.

Because the bucket is recorded whole, a [replay](routing-profiles.md#replay)
re-sorts the recorded figures and never reads today's prices or queue. A draft
that changes **Value of one second** is replayed by recomputing each score as
recorded cost plus the new value times recorded time, then sorting in the
same order as the plan. A model the profile never had has no recorded figures,
so a replay that adds one counts those requests as could not replay. Decisions
another strategy recorded cannot be replayed as Economic.
