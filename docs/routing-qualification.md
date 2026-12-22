# Qualifying routing on a deployment

Use this protocol for one judge, target pool and workload. Mechanisms and local
tests do not establish a quality or savings win. Shadow observations do not
authorize ordinary enforcement. Answer escalation serves the original answer,
judges asynchronously and can influence later requests; never replay tools or
replace an answer already streamed.

## Freeze the experiment

Before calls, retain a manifest with:

- deployment owner, source/image identity, runtime/dependency versions;
- exact judge/backend/model, provider revision if available, prompt hash,
  epoch, projections, pool, keys/intents and per-key/mode generation;
- unique source request IDs, collection/observation windows, task assignment,
  reset procedure and independent tuning/held-out session partitions;
- independently reviewed labels, their digest and adjudication method;
- authorized call count/spend and verified account billing basis;
- minimum sessions/label coverage, tolerable false/missed escalations,
  abstention/error rate, quality loss, economic metric and uncertainty rule.

Do not fill missing acceptance criteria after inspecting results. A mutable
provider alias is not an immutable implementation. Judge/backend, prompt,
epoch and mode changes require applicable new evidence; do not erase
generation boundaries when combining reports.

Use isolated judge and workload keys. Soft key budgets cannot guarantee a hard
dollar cap. Bound calls in the driver and verify all chargeable meters before
using dollar economics. The operator must authorize provider spending and
deployment changes; this document grants neither.

## Establish usage and pricing

On a coordinated running node, the read-only pricing diagnostic is
`Ixway.Observe.Routing.Escalation.Costs.preflight/3`. Supply the exact backend,
model, time and every meter that the account can charge. Catalog coverage alone
does not establish the account's billing terms. Missing required costs stop a
complete dollar verdict; retain partial sums as partial and unknown as unknown.

Recorded spend, current catalog diagnostics and hypothetical capable-model
repricing are different. Count actual source/model/judge costs once per ledger
ID. Same-token repricing excludes alternate execution, judge overhead and
cache-switch effects. Do not rewrite old ledger amounts to improve a report.

## Collect independent evidence

Use a shadow intent with the efficient tier first, an eligible requested floor
and `pin: false`. Verify actual targets in the ledger. Capable-first shadow
traffic does not supply efficient-answer evidence.

Assign sessions/tasks to tuning and held-out sets before reading predictions.
Review actual work and test artifacts independently, using confirmed
`adequate`, `escalate` and `unknown` labels. Automated split checks cannot prove
reviewer independence or detect semantically duplicate tasks. Freeze the
configuration before held-out evaluation; further tuning requires a new set.
For answer escalation, retain at least seven days of priced judge/model/cache
evidence **and** the predeclared session/coverage minimums.

Use independently executed equivalent tasks for an authorized enforcement
comparison, with separate resettable workspaces, keys and identical grading.
Retain failed attempts, uncertainty and real cache charges. Do not replay a
captured tool transcript against side-effecting systems.

## Reproduce without provider calls

`mix ixway.escalation.eval` reports retained evidence by default. Run compiling
tasks in an isolated test build or use the running-node API:

```sh
MIX_ENV=test mix ixway.escalation.eval --as ixway/isolated-shadow --source live \
  --generation EXACT_GENERATION --request-ids cohort.json --limit 100 \
  --labels held-out-labels.json --observed-until OBSERVATION_END \
  --decision-limit 100
```

Use the timestamp format documented by `mix help ixway.escalation.eval`.
The cohort is a unique canonical UUID array, bounded by `--limit` (maximum
1,000). Inspect missing sources/judgments, selected generations, truncation and
the digest. The report's shared reference/query budgets can leave explicit
`report_observation_limit` results; split the cohort rather than treating
omissions as negatives. `--since/--until` select judgment insertion times in
report mode; the later observation end is a separate clock.

`--forecast --intent ...` performs new judgment calls and needs its own
authorization. It selects source arrivals, checks the cohort generation before
calling, stops on policy change and never creates live latches. Retain stopped,
selected, attempted and completed counts. Module docs and task help own the
full argument schema.

### Independent labels

`Ixway.Observe.Routing.Escalation.Labels` accepts at most 10,000 labels in an
8 MiB JSON document. Version 1 names `schema_version: 1`, the exact
`policy_generation`, `rubric_version: "answer-quality@1"` and a `labels` array.
Each entry carries:

- canonical `request_id`, recorded `session_id` and `virtual_key_id` (explicit
  null is valid for an absent key);
- `verdict`: `adequate`, `escalate` or `unknown`;
- `split`: `tuning` or `held_out`; `adjudication`: `pending` or `confirmed`;
- `provenance`: nonempty `reviewer` and `evidence_ref`, plus Boolean `independent`.

**Adequate** means independent evidence supports the answer's material claims
and it meets the current ask. **Escalate** means evidence establishes a material
error or unmet requirement. **Unknown** means the available evidence cannot
establish either. An unverified claim that edits/tests succeeded is unknown
unless independent evidence proves it false; an old failure followed by a
repair does not establish current failure. Review without the judge's verdict
and retain disagreements/adjudication. Tool-use, interrupted and uncaptured
answers remain mechanism coverage exclusions, not invented labels.

The loader rejects duplicate JSON keys/requests, ownership mismatches,
mixed-generation use and tuning/held-out leakage within a key/session. It cannot
verify that a claimed reviewer is independent or tasks are semantically distinct.
Legacy request-ID/verdict maps remain descriptive evidence only.

## Verify dispatch, peers and rollback

In an isolated deployment, hold a judge response, send an overlapping request,
release the response and send another. Match actual selected/ranked targets to
the exact judgment, answer-request and generation references. Repeat on two
deployed nodes, including missed publication, process restart and repair sweep.
Local peer/socket fixtures do not replace this run.

Exercise unknown, pending and failed judgments, duplicate work, epoch and mode
changes in flight, and `call: off` under traffic on both nodes. Off stops
participation; unchanged re-enable may reuse evidence. Change epoch when a reset
is intended. A fallback may reinstate the capable requested floor without
consuming a judgment: inspect the reason, not model identity alone.

Only matching enforced dispatch identities establish `dispatch_consumption`.
Timing opportunity is weaker evidence. Unexpected tool effects, cross-key or
generation reuse, duplicate spending and floor violations fail the mechanical
gate. Stop the trial, turn judging off and preserve the evidence.

## Close three separate verdicts

Run a fresh complete `mix ixway.audit` or `Ixway.Audit.run/2` over the approved
deployment. Use task help for the current check inventory, scope and deadlines;
do not copy a historical check count. Global checks remain global. Checkpoints
and same-identity resume preserve earlier intervals; they are not a fresh pass.
Timeouts, unrun checks and findings need explicit dispositions. Document
concurrent activity or quiesce the cohort; the audit does not promise one common
snapshot across checks.

Publish `pass`, `fail` or `insufficient_evidence`, bound to the manifest and
generations, separately for:

- **Mechanical safety:** actual dispatch, races, peers, rollback and a complete
  fresh audit with finding dispositions.
- **Economics:** verified account terms, complete observed costs, failures,
  cache effects and the predeclared net-cost bound.
- **Held-out quality:** independent labels, sufficient sessions/coverage,
  error rates and the predeclared uncertainty rule.

Missing rates, labels, authority, sample or deployment evidence means
insufficient evidence. Broad enforcement requires a separate operator decision
after all required gates pass. See the configuration guide's
[System One strategy](configure/routing-strategy-system-one.md) and
[routing profiles](configure/routing-profiles.md), and the [roadmap](roadmap.md).
