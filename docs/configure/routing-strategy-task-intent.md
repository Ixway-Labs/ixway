# Task intent strategy

The Task intent strategy (code: `Ixway.Gateway.Routing.TaskIntent`) sends
each kind of work to the models you chose for it. You name the tasks a
profile serves, such as `architecture`, `ui` or `subagent`, and list each
task's models in order. A request whose task is known puts that task's models
first. A task is known when the client states it, when the request comes
from a sub-agent, or when the profile's judge has read the session's ask.
It is experimental.

## What it decides {: #what-it-decides}
<!-- doc: summary="Task intent puts the models chosen for a request's task first; the task comes from the task header, the sub-agent signal or a judge." keys="" keywords="task intent lane header x-ixway-task subagent agent judge judged carried blocking kind of work experimental" access="configure_gateway" -->

For each request, Task intent asks one question: **what kind of work is this,
and which models did you choose for it?** Each task is a lane: a name and an
ordered list of the profile's own models. A lane may hold models from
different providers, because each entry is a provider and a model.

**Where the task comes from.** Up to five sources, in this order; the first
that names one of the profile's tasks wins:

1. **The client says so.** The request carries `x-ixway-task: <name>`. The
   name is matched against the profile's tasks after trimming spaces and
   lowering case. The header is a preference, not a permission: it only
   reorders models the profile already allows.
2. **A sub-agent sent it.** When the profile defines a task named
   `subagent`, a request that names a parent agent
   (`x-ixway-parent-agent-id`, or Claude Code's parent header) takes that
   lane. So does a request carrying `x-claude-code-agent-id`, because Claude
   Code's main loop sends no agent id. `x-ixway-agent-id` without a parent
   id is the root agent and does not take the lane.
3. **The judge read this ask.** With a judge named, the judge is asked, after
   a request settles, which of the profile's tasks the session's ask is
   doing. It sees the task's opening instruction and the latest user
   message, never the rest of the conversation, and answers with a
   probability. A later request with the same ask takes that task when the
   probability is at least the threshold.
4. **The session's last task.** A new ask in the same session keeps the
   last task the judge accepted until a newer judgment replaces it, for up
   to 24 hours after that judgment. A confident different task replaces it;
   a confident "none of these" clears it; an uncertain answer leaves it in
   place and is recorded beside it.
5. **The judge, before the first request.** Only with discovery **Before the
   first request**, the gateway-wide consent and an Enforced profile: when
   nothing above names a task, the judge is asked while the request waits
   (see [blocking task judging](routing-policy.md#task-intent-on-path)).

A request that none of these names keeps declared order. Judged and carried
tasks are kept separately for each key, session, profile and task list, and
for sub-agents apart from the main thread, so a sub-agent never takes or
changes the main thread's task. Editing the task list starts again.

**What it moves.** The lane's models that survived the profile's filters go
first, in the lane's order. Every other model follows in declared order.
Nothing is added and nothing is dropped: a model a filter removed, such as one
below the minimum quality, outside the execution location or above the price
limit, stays removed whatever the task says (see
[models in order](routing-profiles.md#models-in-order)).

**The requested tier.** On a profile whose requested tier is a floor (the
default, **Minimum**), the class of the model the client named is one of
those filters, so no task can send a request below it. On a **Hint only**
profile, a decided task waives it, as a decision by any strategy does: a
`ui` lane of Standard models answers a request that named a Frontier model.
The task can come from the client's own header or from a judge reading the
client's own prompt, so under a hint a client can steer its session to a
cheaper lane, and so can text inside its prompt that it did not write, such
as a pasted page or a tool result written to read like an instruction. The
classifier and System One judge the same prompt and route below a hinted
tier the same way. This grants a client nothing it lacks: it could name a
cheaper model, or the profile itself, which sets no requested floor at all.
Use **Minimum** wherever the class a client named must hold.

**It is experimental.** No measurement yet says a lane serves its task better
than declared order, or that a judge labels your own tasks correctly. Run it
in Shadow first and read the recorded tasks.

## How a request flows {: #how-a-request-flows}
<!-- doc: summary="Filters run first; the header, then the sub-agent signal, name a task; its surviving models go first, otherwise declared order with a reason." keys="" keywords="flow header agent lane filters fallback declared order precedence" access="configure_gateway" -->

{: diagram="task-intent-flow" alt="The profile's filters run first. Then up to five sources are asked in order: the x-ixway-task header, the sub-agent signal, the judge's answer for this ask, the session's carried task, and, only with blocking discovery and consent, a judge call while the request waits. The first that names a task the profile defines decides. When some of that task's models survived the filters, they go first in the lane's order and the rest follow in declared order. Otherwise declared order is sent and the reason is recorded; under a hint the requested floor comes back."}

A request reaches the strategy only after every hard rule has run: the key's
model list, the profile's minimum quality and location, the price limit,
deployment state and qualification. Task intent then reads what the gateway
already resolved: the parsed task header and whether the request came from a
sub-agent. With a judge named, it also projects the ask from the request and
reads the judge's earlier answers from this node's memory. It reads no stored
data and no price. Without blocking discovery it calls no model while the
client waits.

After a request settles, and only when no header, sub-agent signal or
blocking call named its task and its ask has no judgment yet, one background
judgment of that ask is scheduled. Its answer reaches every node, so the
next request with that ask, or a new ask in the same session, can use it.

The judge is never offered a private key's traffic, a session the client
did not name, a request carrying images, audio or files, or ixway's own
internal requests. Each judgment is a paid call, billed and limited like any
[System One judge call](judges-and-experiments.md); saving a profile with a
judge authorizes those calls, in Shadow as well. Only an organization
profile can name a judge: a project's
[built profiles](access.md#built-profiles) carry no strategy.

A header naming a task the profile does not define, or a value that is not a
task name at all, is ignored. The request is never refused for it, because a
task constrains nothing. The decision records that an unknown task was
stated, never the value itself.

## Options {: #options}
<!-- doc: summary="Tasks: up to 16 named lanes of the profile's models; an optional judge reads each ask after the request, or before it, against a threshold." keys="" keywords="options tasks name definition targets judge discovery deferred blocking off threshold reserved unknown other subagent" access="configure_gateway" -->

| Option | Code | Default | Meaning |
|---|---|---|---|
| Tasks | `tasks` | required | 1 to 16 tasks. Each has a `name`, an optional one-line `definition` and its `targets` in order. |
| Judge | `judge` | none | A System One judge connection. Without one, only the header and the sub-agent signal name a task. |
| Discovery | `discovery` | `deferred` | `deferred`: the judge reads a request after it settles. `blocking`: also before a session's first request, with the gateway-wide consent. `off`: never. |
| Judge threshold | `threshold` | `0.9` | Above 0.5 and at most 1: the least probability a judged task is taken at. |

A task's **name** is lowercase letters, digits and `_`, starts with a letter,
and is at most 32 characters. Names are unique within the profile. `unknown`
and `other` are reserved and refused. `subagent` is the reserved sub-agent
lane; it is matched only from the agent signal. The editor turns a name
typed naturally into this form ([in the editor](#in-the-editor)); the
topology document and the header take it only as written.

A **definition** is at most 240 characters on one line. It describes the task
for a judge, and is required on every task but `subagent` once a judge is
named. The judge chooses among the tasks by their definitions, and may also
answer "unknown" or "none of these"; `subagent` is never offered to it.

A task's **targets** hold 1 to 32 models, each listed once, and each must be
one of the profile's own models. A model reserved as a fallback is not one:
fallbacks never reach a strategy. A profile that breaks any of these rules is
refused when it is saved or loaded.

In the topology document:

```json
{
  "module": "Ixway.Gateway.Routing.TaskIntent",
  "opts": {
    "tasks": [
      {
        "name": "architecture",
        "definition": "Designing systems, weighing trade-offs, planning large changes.",
        "targets": [{"backend": "anthropic", "model": "claude-opus-4-1"}]
      },
      {
        "name": "subagent",
        "targets": [{"backend": "openai", "model": "gpt-5-mini"}]
      }
    ]
  }
}
```

### In the profile editor {: #in-the-editor}

The editor shows each task as a lane: its name, its definition and its models
in order, chosen from the profile's models other than fallbacks. `subagent`
is its own lane, **Sub-agent requests**, with no definition. A lane says in
words whether it is ready or which rule it breaks, and keeps a model the
profile no longer has, marked so, until you remove it.

Type a task's name naturally: the editor makes it the name a client sends,
and shows it as `x-ixway-task: <name>`. "UI work" becomes `ui_work`; spaces
and hyphens become `_`, letters are lowercased, other characters are
dropped and the name is cut to 32 characters. A name that leaves nothing,
starts with a digit ("2nd pass" is refused, never made `nd_pass`), is a
reserved name or another task's name is refused beside the field, and the
task keeps the name it had.

The profile's flow draws the same tasks as branches fanning out from the
classification step and joining again at the end, and edits them there too:
add, rename, define and remove a task, add the sub-agent branch, and drag
the profile's models onto a branch; see
[routing profiles](routing-profiles.md#flow-view).

## Before it can decide {: #readiness}
<!-- doc: summary="Task intent's readiness: tasks to choose, a task naming a model outside the profile, the judge it names, and when first requests fall back." keys="" keywords="readiness tasks missing outside model limited header subagent judge missing disabled local consent blocking first request pin" access="configure_gateway" -->

The editor reads Task intent's readiness as one of
[the four answers](routing-profiles.md#when-a-strategy-declines). Its best
answer is **Available with limits**: without a judge only requests that state
a task are routed by one, and with a judge a session's first request on a new
task keeps declared order until the judge has read it. Only blocking discovery
with consent is **Available**.

| The editor says | Answer | Why, and the fix |
|---|---|---|
| Choose: tasks. | Needs options | Tasks are required. Add at least one. |
| A task names a model that is not one of this profile's models. | Needs setup | Add the model to the profile's models, or remove it from the task. |
| Only a request that states its task (x-ixway-task) or comes from a sub-agent takes a task's models. | Available with limits | No judge, or discovery off. Have the client send the header, or name a judge. |
| That judge is not configured. / The judge is turned off. | Needs setup | Configure or turn on the judge under Judges. |
| This profile runs locally only, and the judge is not declared local. | Needs setup | Use a judge declared local. |
| A session's first request on a new task has no judgment yet. | Available with limits | Expected with After the request. |
| Allow blocking task judging is off. | Available with limits | Turn on [blocking task judging](routing-policy.md#task-intent-on-path), or keep After the request. |
| Every task is the sub-agent lane. | Available with limits | Add a task with a definition for the judge to choose. |
| A session's first request on a new ask waits for the judge. | Note | Blocking with consent: the wait is at most the blocking timeout. |
| Discovery is Before the first request, but no judge is named. | Note | Name a judge, or choose another discovery. |
| The session pin is on and kept per task. | Note | See [below](#shadow-and-enforced). |

## Shadow, Enforced and the pin {: #shadow-and-enforced}
<!-- doc: summary="Shadow records the lane ranking and sends declared order; Enforced sends it, and keeps one session pin per task." keys="" keywords="shadow enforced session pin per task observe only" access="configure_gateway" -->

In **Shadow**, the default, the ranking is recorded and declared order is
sent, with the profile's ordinary session pin. An observe-only key always runs
the strategy in Shadow. Shadow never asks the judge while the client waits,
since it could change nothing; the judge still reads requests after they
settle.

In **Enforced**, the lane's models are sent first. With the session pin on,
the pin is kept **per task**: a session's first `ui` request chooses the model
every later `ui` request in that session uses, and its first `architecture`
request chooses that task's model, independently. Within a task the pin still
wins over the ranking. A request with no task uses the profile's ordinary pin,
exactly as any other strategy does. See
[Shadow, Enforced and the session pin](routing-profiles.md#shadow-and-enforced).

## When it cannot decide {: #fallback}
<!-- doc: summary="Without a usable task, declared order is sent and the reason recorded; under a hint, the requested-tier floor comes back." keys="" keywords="fallback no label unknown explicit task low confidence unknown task stale judge unavailable judge timeout private ask unavailable targets unavailable internal request discovery off declared order floor reinstated" access="configure_gateway" -->

When Task intent cannot name a lane, declared order is sent and the decision
records why:

| Reason | When |
|---|---|
| `no_label` | No source named a task, and nothing more specific applies: for example no judge, or no judgment yet. |
| `discovery_off` | The same, on a profile whose discovery is `off`. |
| `unknown_explicit_task` | The header named no task the profile defines, and nothing else did. |
| `low_confidence` | The judge's answer for this ask is below the threshold, and the session has no task to carry. |
| `unknown_task` | The judge could not tell, or said the ask is none of the tasks. |
| `stale` | The only judgment or carried task is more than 24 hours old. |
| `judge_unavailable` | The judge is missing, off or not allowed here, or a blocking call was refused or failed. |
| `judge_timeout` | A blocking call did not answer within its timeout. It is not retried while the client waits. |
| `private` | The key is private, so no judge is consulted. |
| `ask_unavailable` | The request carries content the judge cannot read, such as an image. |
| `targets_unavailable` | The task is known, but none of its models survived the filters. |
| `internal_request` | ixway's own internal traffic, which a strategy never ranks. |

The decision records the task, where it came from (`header`, `agent`,
`judge`, `carried` or `blocking`), the judge's probability, the judgment's id
and age, and a hash of the ask; never the request's text.

A fallback decided nothing, so under a **Hint only** requested tier the
requested model's class comes back as a floor before dispatch (see
[the requested tier](routing-profiles.md#requested-tier)). It also uses the
profile's ordinary session pin, never a task's.

The profile's **fallback models** (Safety refusal, Provider unavailable) are
a different thing and are untouched by tasks: they are tried once when the
dispatched model fails, under the same checks, whether or not a lane decided,
and a lane can never name them (see
[fallback models](routing-profiles.md#fallback-models)).

## What the judge sees, and what is recorded {: #privacy}
<!-- doc: summary="The judge reads the task list and the session's ask; private keys and unnamed sessions never reach it. Decisions record labels and hashes, never text." keys="" keywords="privacy judge sees ask opening instruction latest message definitions recorded hash private key session header value redacted" access="configure_gateway" -->

**What leaves the gateway.** A judge call sends the judge connection's
provider the profile's task names and definitions, and the ask: the
session's opening instruction from the person and their latest one, with the
harness's scaffolding removed, as
[System One's judge reads it](judges-and-experiments.md#system-one). Never
the rest of the conversation, tool results or the answer. The `subagent`
task is never offered to a judge, and a request the sub-agent lane decided
is not judged.

**What never reaches a judge.** A private key's traffic, a request with no
session the client named, a request carrying images, audio or files, a
profile with discovery `off`, and ixway's own internal requests. These rules
hold for blocking calls too, and a background judgment re-checks the key
when it runs.

**What a decision records.** The task, its source, the judge's probability,
the judgment's id and age, the ask's hash and the task list's generation, and
what each judge source met. A header value is recorded only when it names one
of the profile's tasks; any other value is recorded as an unknown task, never
as written. The ask's text is not recorded in the decision. The judgment
itself, with the judge's answers and its spend, is kept as every System One
judgment is.

**Definitions are configuration.** A definition is operator text shown to a
judge, not request content. Keep secrets and customer data out of it.

## Reading its decisions {: #reading-decisions}
<!-- doc: summary="Each decision records the task, its source and probability, or why it fell back; read them per profile, one by one, or in a draft replay." keys="" keywords="decision replay task_lane fallback label source probability generation ask_hash seven day routing page draft replay" access="configure_gateway" -->

Each decision records Task intent's replay (`strategy: "task_intent"`):

- **verdict**: `task_lane` when a lane decided, `fallback` otherwise.
- **fallback**: the reason from [the table above](#fallback), or empty.
- **pin scope**: the task that decided; under Enforced it keys the session
  pin.
- **feature values**: `label` and `source`; `probability`, `judgment_id` and
  `evidence_age_ms` for a judged, carried or blocking task; `ask_hash` and
  the generations; `lane_size` and `lane_available` (the lane's models, and
  how many survived the filters); `agent` (`main` or `subagent`); and what
  each source met, under `explicit`, `judge`, `judged`, `carried` and
  `blocking`.

Where to read them:

- The profile's **seven-day view** shows how often the strategy decided or
  fell back, with each reason. Its **flow** shows the same week per lane and
  source.
- **Decisions** (`/routing?profile=<name>`) lists them one by one.
- **Draft replay** re-runs recorded Task intent decisions under the staged
  draft: changed lanes, models or threshold, without a new judgment. A
  recorded task the draft no longer defines falls back, and a judged task
  below the draft's threshold falls back as `low_confidence`. It shows where
  requests would have gone, never whether the answers would have been better.

Judge spend is in the usage ledger as `ixway_routing`, as for every routing
judge.

## Evaluating before you enforce {: #evaluate-before-enforcing}
<!-- doc: summary="Run in Shadow with deferred discovery, read the recorded tasks and reasons, try lane changes in a draft replay, then enforce; blocking last." keys="" keywords="evaluate shadow enforce safely rollout canary deferred blocking consent replay disagreement measure experimental" access="configure_gateway" -->

Nothing yet measures whether a lane serves its task better than declared
order, or how often a judge names your tasks correctly. Evaluate on your own
traffic, in this order:

1. **Save the profile in Shadow** with discovery **After the request**. Shadow
   sends declared order, so clients see no change, but every decision records
   the task it would have used. With a judge, background judgments are made
   and paid for in Shadow too.
2. **Read the recorded tasks.** The profile's flow shows them per lane for
   the last seven days (see
   [reading a profile as a flow](routing-profiles.md#flow-view)): how many
   requests were labelled with each task and by which source, and why the
   rest fell back. Check that headers and the sub-agent lane land where you expect, how
   often the judge's tasks are carried rather than judged, and which
   fallback reasons dominate. Many `low_confidence` or `unknown_task` reasons
   mean the definitions overlap or miss real work. These are counts, not
   accuracy: whether a judged task was the right one is for you to check on
   your own requests.
3. **Try changes in a draft replay** before saving them: different lanes,
   models or threshold over the same recorded tasks.
4. **Enforce.** Start with tasks stated by header or the sub-agent lane,
   whose source you control, before relying on judged ones.
5. **Consider blocking last**, only if first requests matter and the added
   wait is acceptable. Profiles default to deferred judging. Choosing blocking also
   requires the gateway-wide permission, enabled by default. Blocking runs only
   in Enforced mode.
