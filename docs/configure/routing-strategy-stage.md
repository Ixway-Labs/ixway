# Stage strategy

The Stage strategy (`Ixway.Gateway.Routing.Stage`) decides, on every request,
which of a profile's two quality classes goes first, from where a coding agent
is in its run. It is a port of Switchyard's stage router. It reads only the
request the client just sent, scores the tool history in it, and calls no
model.

## What it decides {: #what-it-decides}
<!-- doc: summary="Stage reads a request's tool history and sends it to the Starts on class or the Escalates to class; it calls no model and is not experimental." keys="" keywords="stage strategy tool history coding agent escalate starts on escalates to switchyard stage_router two class" access="configure_gateway" -->

A coding agent's run has stages. Early on it explores and recovers from
errors; later it settles into writing and editing. Stage answers one question
per request: should this turn run on the **Starts on** class (code:
`efficient`, usually the cheaper one) or the **Escalates to** class (code:
`capable`)?

**What it reads.** The conversation in the request body and nothing else:
the agent's tool calls and results, the message count, and whether the
context was compacted. It reads Anthropic Messages, OpenAI Chat and Responses
(Codex CLI) bodies. No stored data, measurement, price or judge; it costs
well under a millisecond on a large coding turn.

**What it moves.** Classes, not individual models. Each model's class is its
declaration in Model specs (see
[models and quality classes](providers-and-models.md#models-and-quality-classes)).
The winning class's models go first in declared order, then the other class's,
then any model in neither class, such as a Light model the profile's minimum
quality admits. Nothing is dropped: a strategy only reorders the candidates
the filters left (see [models in order](routing-profiles.md#models-in-order)).

**It is not experimental.** The editor shows no experimental label on its
card, and enforcing it is not gated on a held-out experiment. Replaying
recorded traffic first still shows what it would change
([replay](routing-profiles.md#replay)).

Pick it when:

- the profile serves tool-using agents, such as Claude Code or Codex;
- the profile holds models of two classes, and you want the cheaper class by
  default with the stronger one when the agent is in trouble;
- you want per-request routing with no judge to pay for.

Do not pick it when:

- requests carry no tool history (plain chat or completions): each takes the
  picker's class, which declared order already gives you;
- the profile holds one class only;
- the session pin is on and you expect it to change class mid-session (see
  [Shadow and Enforced](#shadow-and-enforced)).

Unlike the upstream router, a request the score cannot settle goes straight
to the picker's class, never to a classifying model, and Stage never rewrites
the request or adds a handoff note. It only reorders.

## How a request flows {: #how-a-request-flows}
<!-- doc: summary="Stage counts errors, churn, writes and tests in the latest tool history, applies two hard rules, then a score against the threshold, then the picker." keys="" keywords="flow signals score threshold critical error compaction tests passed picker cascade rules" access="configure_gateway" -->

{: diagram="stage-flow" alt="The request's latest tool results and calls are counted into signals. A critical error or compacted context sends it to Escalates to; tests passing after a write with no errors sends it to Starts on; otherwise a score beyond the threshold picks Escalates to when positive and Starts on when negative, and anything else takes the picker's class. Only an error inside the strategy falls back to declared order."}

1. **Read the history.** Stage reads the last N tool results and tool calls,
   N being **Recent tool results read** (default 3). It scans each result's
   first and last 16 KB, where errors and test summaries sit, so a phrase deep
   inside a very large result can be missed.
1. **Count the signals**, described [below](#signals).
1. **Escalate.** A critical error in the window, or a compacted context
   anywhere, sends it to Escalates to, whatever else the history shows.
1. **Settle.** Tests passed, at least one recent call wrote or edited, and
   nothing in the window errored: the turn goes to Starts on.
1. **Score.** Otherwise the signals are weighed into one signed score. If its
   size exceeds the threshold, positive goes to Escalates to and negative to
   Starts on.
1. **Fall open.** Otherwise the request takes the picker's class, Starts on
   by default.
1. **Order.** The chosen class's models lead in declared order, the other
   class follows, then models in neither class.

**No tool history.** Under eight messages, every signal is zero and the
request takes the picker's class. Eight or more messages with no tool calls
read as spinning, which alone scores 0.46: the picker's class at the default
threshold, Escalates to below 0.46. A compaction preamble escalates it either
way.

### The signals {: #signals}

- **Errors.** Each of the latest tool results is matched against error
  phrases. *Critical*: out of memory, connection refused. *Hard*: a Python
  traceback, a missing module or failed import, command not found, an
  assertion error, a value error, a syntax error, a timeout, no such file.
  *Soft*: a non-zero exit code. The worst in the window counts, so an error
  lasts until N later results push it out.
- **Spinning.** The conversation is at least eight messages deep and none of
  the latest calls wrote, edited, read a file or updated a plan: activity
  with nothing produced and nothing investigated.
- **Exploring.** At least eight messages deep, no write or edit among the
  latest calls, but at least one read or plan update. Spinning and exploring
  never both fire.
- **Writes and edits.** The share of the latest calls that wrote or edited a
  file, out of those that wrote, edited, read or planned. A call is sorted by
  its tool name (Write, Edit, `apply_patch`, Read, TodoWrite and their
  equivalents) and, for a shell tool, by its command: an in-place `sed`,
  `perl` or `patch` edits, a redirect or heredoc writes, `grep`, `ls`,
  `find` or `cat` of a path reads. Any other call, such as running tests,
  fills a window place and counts as none.
- **Tests passed.** A recent tool result reads like a passing test run
  ("tests passed", "test result: ok") with no failure marker and no non-zero
  failure count. "0 failed" still passes. It errs toward not seeing a pass,
  because a false pass would drop an unfinished task to Starts on.
- **Compacted context.** A message carries Claude Code's compaction preamble.
  It stays in the conversation, so every later request in that session
  escalates too: compaction erased the history that showed its state.

### The score {: #score}

Each signal is worth 0.1. A hard error counts one, a soft error about 0.43;
errors, spinning and exploring add, the share of writes and edits subtracts.
The sum is spread onto -1 to +1:

```
score = tanh(5 x 0.1 x (severity / 0.7 + spinning + exploring - writes_share))
```

The threshold is read against the score's size. Some values:

| What the latest history shows | Score | Beyond 0.5? |
|---|---|---|
| A soft error alone | 0.21 | no |
| A hard error alone | 0.46 | no |
| Spinning or exploring alone | 0.46 | no |
| A soft error while spinning | 0.61 | yes, Escalates to |
| A hard error while spinning or exploring | 0.76 | yes, Escalates to |
| Every counted call a write or edit | -0.46 | no |

One full signal scores 0.46, deliberately just under the default 0.5, so a
scored escalation takes two signals agreeing. Two consequences follow. At the
default threshold the score alone can only escalate: the most it can say for
Starts on is -0.46, so Starts on comes from the settled-turn rule or the
picker. And 0.76 is the largest score possible, so at a threshold of 0.77 or
more the score never decides, and only the two rules and the picker do.

## Options {: #options}
<!-- doc: summary="Stage's five options: the Starts on and Escalates to classes, the score threshold, the class an undecided request takes, and the window it reads." keys="" keywords="options capable efficient confidence_threshold picker recent_window efficient_first capable_first override" access="configure_gateway" -->

| Editor label | Code | Values | Default | What changing it does |
|---|---|---|---|---|
| Escalates to | `capable` | Light, Standard, Frontier | Frontier | The class a troubled turn moves to. Must differ from Starts on. |
| Starts on | `efficient` | Light, Standard, Frontier | Standard | The class a settled turn moves to. |
| Escalation threshold | `confidence_threshold` | 0 to 1 | 0.5 | How far the score must go, in either direction, before it decides. A score exactly at the threshold does not count. |
| Class when undecided | `picker` | Starts on class (`efficient_first`), Escalates to class (`capable_first`) | Starts on class | The class a request takes when no rule fires and the score is not beyond the threshold. |
| Recent tool results read | `recent_window` | 1 to 50 | 3 | How many of the latest tool results (errors, tests) and tool calls (writes, edits, reads, plans) count. |

**Threshold.** Below 0.46 one signal decides, in both directions: a single
hard error escalates, and pure writing moves to Starts on. Toward 0.76, more
requests are left to the picker. Despite the label, the same threshold
governs a negative score's move to Starts on. The default is upstream's
calibrated value.

**Picker.** The Escalates to class as the default is accepted but
**unbenchmarked upstream**: every published threshold and result comes from
the Starts on default, so there are no calibrated thresholds or measured cost
figures for it. Choosing it means calibrating for yourself.

**Window.** A larger window keeps an error counting longer and smooths the
writes-and-edits share. Message depth, which gates spinning and exploring, is
the whole conversation's count and is not windowed. Saving refuses an unknown
option, a value out of range, or the same class on both sides.

**Gateway-wide overrides.** Two settings beat this profile's threshold and
picker on every Stage profile once an operator sets them:
`routing.stage.confidence_threshold` and `routing.stage.picker`, or their
environment variables. The profile's own option is kept but does not apply
while an override is set, and the option shows the value that beats it. The
same overrides reach System One profiles whose fallback is Stage. See
[overrides of profile options](routing-policy.md#profile-option-overrides).

## Before it can decide {: #readiness}
<!-- doc: summary="Stage needs only models of its two classes; an empty class limits it, and the session pin note says it decides first requests only." keys="" keywords="readiness available limits no efficient model no capable model pin class empty" access="configure_gateway" -->

Stage needs no measurements, prices, caches or judge. Its readiness reads
one thing: whether the profile's models declare the two classes its options
name. It has no required option and nothing it can lack, so it never reads
**Needs options** or **Needs setup**. See
[the four answers](routing-profiles.md#when-a-strategy-declines).

**Available** when the profile's models include at least one of each class.

**Available with limits** (codes `no_efficient_model`, `no_capable_model`):

- "No Standard model for Starts on, so the other class leads." None of the
  profile's models declares the Starts on class (Standard by default; the
  sentence names whichever class the option holds). Every request still
  ranks, with Escalates to models first.
- "No Frontier model for Escalates to, so the other class leads." The same
  for the Escalates to class: Starts on models always lead, so nothing
  escalates.

Both can show at once. Then no model of either class leads and every
request goes out in declared order. To fix either, add a model of that class
to the profile, declare the class of a model already in it in Model specs
([models and quality classes](providers-and-models.md#models-and-quality-classes)),
or change the option to a class the profile holds.

Reserved fallback models are left out, because they are not ranked. The
check reads the profile's model list, not what one request's filters leave:
a minimum quality, a location or cost limit, a context window or a client
header can still empty a class for one request, and the decision records it
(see [When it cannot decide](#fallback)).

**Note, whatever the status** (code `pinned`): "The session pin is on, so it
decides only each session's first request." Stage chooses per request, and
the pin overrides it after a session's first request. See
[Shadow and Enforced](#shadow-and-enforced).

## Shadow and Enforced {: #shadow-and-enforced}
<!-- doc: summary="In Shadow Stage records its class choice and declared order is sent; Enforced sends it. With the session pin on it acts on a session's first request only." keys="" keywords="shadow enforced mode pin session first request prompt cache agrees reason strategy" access="configure_gateway" -->

Stage runs on every request its profile serves, and either mode is allowed.

- **Shadow.** The ranking and its scores are recorded, with whether the
  first model it ranked is the one that was sent, and declared order is
  sent. Shadow is how to collect real scores before enforcing: the replay
  threshold slider reads them.
- **Enforced.** The ranking is sent, recorded as `reason: strategy` on every
  request, including one that fell open to the picker's class and one ranked
  back onto declared order.

**The session pin.** The pin runs after the strategy and wins, so with it on
(the default) Stage acts on each session's first request only (see
[Shadow, Enforced and the session pin](routing-profiles.md#shadow-and-enforced)).
A new session's first request comes before the agent has run any tool, so it
takes the picker's class and the pin holds the session there: Enforced with
the pin on, most sessions stay on the picker's class. A resumed conversation
can carry earlier tool results in its first request and so start elsewhere.
To let Stage escalate later in a run, turn the pin off. Each class change
then costs a prompt-cache miss: the price of a stronger model when the agent
is in trouble and a cheaper one once it settles.

The pin keys on a session the client names. A request with no client-named
session is never pinned, so Stage acts on every such request.

## When it cannot decide {: #fallback}
<!-- doc: summary="Stage never declines: no history or an empty class still ranks. Only a fault inside it falls back to declared order, and only that reinstates a floor." keys="" keywords="fallback declined never declines degraded no_capable_tier no_efficient_tier floor reinstated hint requested tier" access="configure_gateway" -->

Stage never declines. Every request it is asked about gets a ranking: one
with no tool history, one in a dialect it cannot read (it sees no
conversation), one whose classes are missing. Falling open to the picker's
class is itself a decision, recorded with `decision_source: default_tier`
and no fallback reason.

**An empty class** is a ranking, not a fallback. The other class leads, and
the decision's `degraded` field names the empty side: `no_capable_tier`,
`no_efficient_tier`, or `no_declared_tier` when both are empty and the
models go in declared order. The candidate counts per class are recorded
beside it.

**A fault** is the only fallback. If Stage raised, exited, threw, returned
something that is not a reordering of its candidates (`not_a_permutation`) or
anything else (`invalid_return`), the router sends declared order and records
the reason. Each is a bug, not a configuration state, and the request is
still served. No strategy runs when no candidate survives the filters.

**The requested tier.** Under a profile whose requested tier is a hint, the
client's class is put back as a floor only on requests where the strategy did
not decide (see [the requested tier](routing-profiles.md#requested-tier)).
Since Stage decides every request it ranks, the floor is reinstated only
after a fault. So under a hint, a request that named a Frontier model and
showed no trouble falls open to the picker's class and can be sent to a
Standard model; that is Stage's decision, not a fallback. Keep the requested
tier a floor (the default) if a client's named class must hold.

## Reading its decisions {: #reading-decisions}
<!-- doc: summary="Each Stage decision records its signals, score, threshold, picker, verdict and source; decision_source, not the decided rate, shows how often signals moved it." keys="" keywords="replay feature values decision_source verdict score confidence degraded agrees audit routing eval what would change" access="configure_gateway" -->

Each decision records Stage's replay beside the router's own fields:

| Field | What it says |
|---|---|
| `verdict` | The class it chose: `capable` (Escalates to) or `efficient` (Starts on). |
| `decision_source` | Why: `critical_override` (critical error or compaction), `signals` (the settled-turn rule, or a score beyond the threshold), or `default_tier` (the picker). |
| `score`, `confidence` | The signed score and the size it was decided at. A settled turn and a picker decision record confidence 0; a picker decision still records the score it did not act on. |
| `threshold`, `picker` | The values in force, after any gateway-wide override. |
| `severity`, `spinning`, `exploring`, `recent_production_intensity` | The four weighed signals. |
| `tests_passed`, `compaction_seen` | The two rule inputs. |
| `tool_results_seen`, `no_error_streak` | Counts nothing scores on: tool results in the request, and clean results within the window. |
| `capable_candidates`, `efficient_candidates`, `unclassed_candidates`, `degraded` | The class counts and any empty side. |
| `scores` | Per model: the confidence for Escalates to, its negative for Starts on, 0 otherwise. |
| `fallback` | Empty unless the strategy faulted. |

The router adds the mode, the ranked order, whether the model sent was the
one ranked first (`agrees`) and, Enforced, `reason: strategy`. The request
body itself is never recorded.

**What "decided" means.** A strategy decided when its replay carries no
fallback reason. Stage's carries one only after a fault, so its decided rate
on the profile's seven-day view is close to every request and says little.
To learn how often the signals moved a request, read `decision_source`: the
share of `default_tier` is the share the picker decided. In a `signals`
decision, confidence 0 is the settled-turn rule and anything above it is the
score.

**Where to read them.** The profile's seven-day view shows how often the
strategy decided and where requests went. `/routing?profile=<name>` lists
decisions one by one. `mix ixway.audit` reports disagreement per profile.

**Replay.** Stage replays from the signals it recorded, so
[what would change](routing-profiles.md#what-would-change) can re-run a
window under another threshold, picker or pair of classes, with a threshold
slider over the recorded scores. A different **Recent tool results read**
cannot be replayed: the bodies it would recount were never stored. Decisions
another strategy recorded count as could not replay. A replay shows
destination and cost, never answer quality
([replay before enforcing](routing-profiles.md#replay)).
