# Capability strategy

The Capability strategy (`Ixway.Gateway.Routing.Capability`) checks the
profile's models against published benchmark scores and puts the ones good
enough for one kind of work first, keeping your order within each group. It
calls no model and reads nothing from the request. It needs a score for every
model, and no benchmark source is on until an operator turns one on.

## What it decides {: #what-it-decides}
<!-- doc: summary="Capability puts the models benchmark evidence calls adequate for one kind of work first, in declared order; it never ranks by score." keys="" keywords="capability benchmark score percentile adequate floor gate declared order kind of work epoch swe-bench" access="configure_gateway" -->

For each request, Capability asks one yes-or-no question per candidate: does
benchmark evidence put this model at or above the floor for this kind of work
at this complexity? Models that pass go first, the rest follow, and both
groups keep your declared order.

**It does not rank by score.** A model at the 90th percentile does not jump a
model at the 60th if both clear the floor. If your order is cheapest first,
the result is the cheapest model the evidence calls adequate, and a request
moves to a costlier model only when the scores say every model ahead of it
falls short.

It reads one entry per candidate from this node's capability score table,
which holds, per model, kind of work and complexity:

- a **score**: the model's percentile among the models each benchmark
  measured, `0.0` to `1.0`, averaged across enabled sources by trust weight.
  `0.5` is the median.
- a **confidence**: `unknown`, `low`, `medium` or `high`: the lowest of its
  inputs, one step lower when sources disagree widely or a benchmark measured
  fewer than ten items.

Scores are keyed by model id, so one model served by two providers shares a
score.

The table is filled from benchmark sources seeded with
`mix ixway.capabilities.seed`. Two ship: `epoch_ai` and `swebench_verified`.
**Every source ships disabled.** Seeding stores rows either way; they reach
routing only with `--enable`, which records that you accept the source's
terms. The task prints the licence and attribution text each time.

The gateway loads the table at boot and reloads it from the database on a
fifteen-minute schedule. Each node keeps its own copy, and every connected
node in a cluster reloads on that schedule, not only the node that runs the
scheduled job. The seed task runs as a separate process, so a running
gateway sees a new seed within about fifteen minutes, not immediately.

Pick it for a profile that serves one kind of work, such as bug fixing,
with models listed cheapest first, when the cheap model should be used only
where the evidence says it is good enough. Do not pick it when any model has
no published scores, such as a local fine-tune or a new release (see
[below](#readiness)); when the profile serves a mix of work or difficulty,
since both are fixed per profile; or when the choice should follow how a
session is going, since it reads nothing about the request.

Capability is **not experimental**, and the editor does not label it so. It
can only move models the evidence accepts ahead of ones it rejects, never
otherwise reorder, so it is safe to enforce once it has scores.

## How a request flows {: #how-a-request-flows}
<!-- doc: summary="Capability reads one benchmark score per candidate, splits them at the floor and sends passing models first; one unscored model makes it decline." keys="" keywords="capability flow score lookup floor adequate inadequate declined none_adequate unstratified" access="configure_gateway" -->

{: diagram="capability-flow" alt="The candidates, in declared order, each get a benchmark score lookup by model, kind of work and complexity. If any candidate has no score the strategy declines and declared order is sent. Otherwise each model is tested against the score and confidence floors: passing models go first and the rest follow, each group in declared order; if none pass, declared order is kept with the verdict none_adequate. Enforced sends that order; Shadow records it and sends declared order."}

1. **Candidates.** The router has already removed models that fail the
   profile's hard filters (see
   [models in order](routing-profiles.md#models-in-order)). What is left, in
   declared order, reaches the strategy. A model a filter removed is never
   looked up, so it needs no score on that request.
1. **Score lookup.** For each candidate, Capability reads the score for its
   model id, the profile's kind of work and its complexity. If there is no
   score at that complexity, the model's overall score for that kind of work
   is used instead, at one step lower confidence, and the decision records
   that it was not measured at that complexity.
1. **Any model unscored.** If even one candidate has no score at all, or the
   table is empty, Capability declines for the whole request. It does not
   order the models it can score around the one it cannot, because that
   would quietly demote the unknown model. Declared order is sent.
1. **The floor.** Each scored model passes when its score is at least
   **Minimum score percentile** and its confidence is at least **Minimum
   confidence**.
1. **Some pass.** Passing models go first, then the others, each group in
   declared order. The verdict is `adequate_first`.
1. **None pass.** Declared order is kept and the verdict is `none_adequate`.
   That is still a decision, and the verdict tells you the floor is above
   your whole pool.
1. **What is sent.** Enforced sends the result. Shadow records it and sends
   declared order. Cooldowns and the session pin apply afterwards in both.

## Options {: #options}
<!-- doc: summary="Capability's four options: kind of work (required), complexity, minimum score percentile and minimum confidence; no gateway-wide override applies." keys="" keywords="capability options task_class complexity_level min_score_pct min_confidence kind of work complexity percentile confidence" access="configure_gateway" -->

| Editor label | Code | Values | Default |
|---|---|---|---|
| Kind of work | `task_class` | Code synthesis, Code repair, Code edit, Agentic tool use, Reasoning analysis, Prose docs | none; required |
| Complexity | `complexity_level` | Trivial, Routine, Involved, Deep | Routine |
| Minimum score percentile | `min_score_pct` | `0` to `1` | `0.5` |
| Minimum confidence | `min_confidence` | Unknown, Low, Medium, High | Low |

**Kind of work** chooses which benchmark scores are read. The six are the
kinds of work the score table records: writing new code, fixing bugs, editing
existing code, multi-step tool use, reasoning and analysis, and prose and
documentation. Choose the one the profile's traffic mostly is. Instruction
following is also recorded in the table but is refused here: it says whether
an answer applies cleanly at all, not how well a model does a kind of work, so
ordering on it would favour a model that formats well over one that fixes
bugs. An unknown option is refused at save.

**Complexity** chooses the difficulty band to read. Of the shipped sources,
only SWE-bench Verified publishes bands, and only for bug fixing, labelled by
expert time to fix: Trivial is under 15 minutes, Routine 15 minutes to an
hour, Involved one to four hours, Deep over four hours. Every Epoch score covers all difficulties at
once. Where a model has no score in the band you chose, its all-difficulty
score answers, one confidence step lower. The level is the same for every
request the profile serves; nothing on the request path estimates a turn's
difficulty. A profile serving a mix is gated at whichever level you choose for
all of it. The Deep band holds three SWE-bench items, so a Deep score reaches
the strategy at `unknown` confidence unless another source agrees.

**Minimum score percentile** is the score floor. `0.5` asks for at least the
median of the models a benchmark measured. Raise it and fewer models pass, so
requests move to later, usually more expensive, models more often. At a floor
above every model's score, nothing passes and the verdict is `none_adequate`.
Lower it toward `0` and nearly every scored model passes, so declared order
stands.

**Minimum confidence** is the confidence floor. A model below it fails even
with a high score. With the default, Low, an all-difficulty score that was Low
drops to Unknown when it stands in for a missing band, and fails. Choose
Unknown to let score alone decide. Choose Medium or High to require stronger
evidence. A model that fails stays a candidate; it only moves behind the ones
that pass.

No routing policy setting overrides a Capability option. The gateway-wide
[overrides](routing-policy.md#profile-option-overrides) cover Stage and
Classifier only.

## Before it can decide {: #readiness}
<!-- doc: summary="Capability needs a kind of work and a benchmark score for every model in the profile; one unscored model makes it stand aside." keys="" keywords="capability readiness unscored stands aside needs setup seed enable propose alias benchmark source pin" access="configure_gateway" -->

The editor reads Capability's readiness from this node's score table, as one
of [the four answers](routing-profiles.md#when-a-strategy-declines). It can
give these reasons:

- **Needs options: "Choose: kind of work."** Kind of work is required and has
  no default. Choose one; the other options have defaults.
- **Needs setup: "Stands aside: N of M models have no benchmark score for
  this kind of work."** At least one of the profile's models has no score for
  the kind of work at the chosen complexity, and no all-difficulty score
  either. Until every model has one, Capability declines on every request,
  and an Enforced profile decides nothing. The count covers every model in
  the profile except reserved fallback models, including one a filter might
  remove on a given request.
- **Note: "The session pin is on, so it decides only each session's first
  request."** Shown while the pin is on. See
  [below](#shadow-and-enforced).

To fix a stands-aside:

1. Seed and enable a source that covers the models, for example
   `mix ixway.capabilities.seed --source epoch_ai --fetch --enable`. Read the
   terms it prints first: `--enable` is you accepting them.
1. Run `mix ixway.capabilities.propose` to see which models still have no
   rows. It prints, for every model the gateway serves, the quality class its
   percentiles would suggest, and lists the models it found no rows for. It
   writes nothing. The editor's count is the exact check: it reads your kind
   of work and complexity.
1. If a publisher spells a model differently, map its label to your model id
   with `mix ixway.capabilities.alias <source> "<label>" <model>`, then run
   the seed again. A near match the seed proposes is never used until you
   map it this way.
1. If a model has no published scores, such as a local or newly released
   model, remove it from the profile or choose another strategy.
1. Wait up to fifteen minutes for the serving nodes to reload the table, then
   reopen the profile.

Readiness does not check the floors. A profile whose floor is above every
model reads **Available** and records `none_adequate` on every request; see
[reading its decisions](#reading-decisions).

## Shadow and Enforced {: #shadow-and-enforced}
<!-- doc: summary="Shadow records Capability's adequate-first order and sends declared order; Enforced sends it. The session pin holds a session on its first model." keys="" keywords="capability shadow enforced enforce pin session agrees reason strategy" access="configure_gateway" -->

Capability runs on every request in both modes and has no mode restriction.

- **Shadow** records the ordering, its verdict and whether its first model
  matches the one sent, then sends declared order. Apart from cooldowns and
  pins, a disagreement is a request where the evidence put your first
  declared model below the floor. Running in Shadow first shows how often that happens before anything
  changes.
- **Enforced** sends the ordering and records `reason: strategy`. That
  includes `none_adequate`, which sends declared order but is still the
  strategy deciding.

A decline sends declared order in either mode.

The **session pin** is on by default and runs after the strategy, holding a
client-named session on its first request's model (see
[the session pin](routing-profiles.md#shadow-and-enforced)). With the same
candidates and table, Capability gives the same order every time, so the pin
matters only when the table reloads with new scores or a request's candidates
differ, for example when a model cannot fit the context. Turn it off only if
sessions should follow those changes, at a prompt-cache miss per switch.

## When it cannot decide {: #fallback}
<!-- doc: summary="Capability declines when any candidate is unscored or the table is empty, recorded only as declined; none_adequate is a decision, not a fallback." keys="" keywords="capability declined fallback unscored no table none_adequate requested tier hint floor reinstated" access="configure_gateway" -->

Capability never falls back while ranking. It either decides or declines.

**It declines** when any candidate has no score, or when the score table is
empty, which is how a fresh install starts. The decision records the fallback
reason `declined` and declared order is sent, in both modes. The record does
not say which of the two causes it was, or which model was unscored. Use the
editor's readiness or `mix ixway.capabilities.propose` to find out.

If the strategy itself raised or exited, the router records that as the
fallback reason instead and sends declared order. Options are
checked at save, so an invalid option never reaches a request.

**`none_adequate` is not a fallback.** When every model is below the floor,
Capability ranks declared order and records no fallback reason, so it counts
as decided.

**The requested tier.** When a routing policy default turns a plain model
name into this profile, the client's model class is normally a floor applied
before the strategy runs (see
[the requested tier](routing-profiles.md#requested-tier)). If the profile
declares the requested tier a hint, which requires Enforced, the whole pool
reaches Capability:

- On a decline, the router puts the requested floor back before dispatch and
  records `floor_reinstated: declined`.
- On `none_adequate`, the floor is **not** put back, because the strategy
  decided. Declared order of the whole pool is sent, which can lead with a
  model below the class the client asked for. If that matters, keep the
  requested tier a floor.

## Reading its decisions {: #reading-decisions}
<!-- doc: summary="A Capability decision records its options, which models passed and failed, each score, the evidence date and a verdict; decided means no fallback." keys="" keywords="capability decision replay verdict adequate_first none_adequate adequate inadequate stratified as_of audit routing eval" access="configure_gateway" -->

A decision Capability made records, under the strategy's replay:

| Field | What it holds |
|---|---|
| `strategy`, `version` | `capability` and `capability@1` |
| `task_class`, `complexity_level` | the kind of work and complexity read |
| `min_score_pct`, `min_confidence` | the floors applied |
| `adequate`, `inadequate` | the models that passed and failed, as `backend:model` |
| `stratified` | `false` if any score was an all-difficulty score standing in for the chosen band |
| `as_of` | the oldest of the candidates' latest evidence dates |
| `scores` | each candidate with its score |
| `verdict` | `adequate_first` or `none_adequate` |
| `fallback` | empty: it decided |

A declined decision carries only `fallback: declined`, with no options,
scores or verdict. Its recorded ranking is declared order, so it shows as
agreeing with what was sent; count declines, not disagreements, to see
whether Capability is working.

**Decided** means the replay carries no fallback. `adequate_first` and
`none_adequate` both count. Read them:

- **The profile's seven-day view** in the editor shows how often Capability
  decided or declined. An Enforced profile that decided under half of at
  least ten requests is flagged.
- **`/routing?profile=<name>`** lists the decisions one by one.
- **`mix ixway.audit`** reports disagreement per profile.
- **Replay** ([replay before enforcing](routing-profiles.md#replay)).
  Capability replays from today's scores, not the scores at the time, so it
  can replay decisions another strategy recorded. In `mix ixway.routing.eval`,
  a replay that declines is counted as not replayable: with one unscored
  model, no ordering can be rebuilt.

A steady run of `none_adequate` means the floor is above the whole pool.
Before relying on the verdicts, check `stratified` and `as_of`: `false`
means some model was not measured at your complexity, and an old date means
its evidence may predate its latest release.
