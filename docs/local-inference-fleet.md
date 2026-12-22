# Local inference fleets

Ixway can prefer self-hosted inference, place work across equivalent replicas,
and divert to approved cloud targets when local capacity is unavailable. Use
this for a homelab with different GPUs or an enterprise with shared inference
deployments. Model quality is chosen first. Hardware placement follows it.

The controls are optional. Existing topology keeps its routing behavior until
placement or telemetry is enabled. The decision is recorded under
`feature_values.replica_placement`, including the proposed order, profile facts,
telemetry status and any reason to retain the prior order.

```mermaid
flowchart LR
  Q[Reviewed model classes and capabilities] --> E[Eligible models]
  E --> S[Model strategy]
  S --> P[Local preference and equivalent replicas]
  T[Cached engine observations] --> P
  W[Gateway workload] --> P
  P --> D[Shared-resource reservation]
  D --> U[Upstream inference]
```

## Run Ixway Intelligence on your hardware

Where to run a model server for ixway's own features, the address ixway uses,
and the Compose and Kubernetes GPU recipes are in the configuration guide's
[Run ixway Intelligence on your hardware](configure/local-inference.md#run-ixway-intelligence-on-your-hardware),
which ixway also serves in-app at `/docs/local-inference`.

## Device onboarding boundary

Device onboarding is not yet available. The versioned [device contract](architecture.md#inference-device-control-boundary)
separates pairing, reported hardware, owner-approved budgets, provisioning,
serving evidence and route exposure, but adds no companion, enrollment endpoint
or automatic configuration. Continue using the reviewed deployment controls
below. Attaching an existing Ollama engine does not grant install, restart,
stop or exclusivity authority. A healthy or paired device will still need
explicit model/project exposure and independent strict qualification.

## Describe the deployment

Open **Gateway › Providers & Models** and edit a provider to change deployment location, shared resource identity,
replica identity, deployment revision, declared concurrency, telemetry and
hardware-cost declarations. Open a model's **Model specs** from the models table to edit each deployment's
artifact revision, quantization, context limit, measured prefill/decode rates,
cold-load time and measurement reference. The table explains missing profile
facts and replica readiness. The topology document also accepts these fields.

| Field | Meaning |
|---|---|
| `engine` | Runtime/API implementation; independent from deployment location |
| `location` | `local`, `cloud` or `unknown`; explicit values override legacy engine-derived locality |
| `resource_group` | Endpoints competing for the same physical capacity/power budget |
| `replica_group` | Operator assertion of equivalent model deployments; separate machines can belong to one group |
| `deployment_revision` | Serving deployment generation; bump when endpoint/deployment assumptions change |
| `lifecycle` | `ready`, `draining` or `disabled`; only ready accepts new requests |
| `max_parallel` | Advisory concurrent request capacity; configure Dispatch for a hard limit |
| `model_profiles` | Per-model artifact/context facts and calibrated throughput/load estimates |
| `telemetry` | Opt-in passive engine observation contract |

Give separate GPUs separate resource groups. Give two API endpoints on the same
GPU the same resource group. A tensor-parallel deployment spanning three GPUs
is one serving resource if those GPUs accept work together. A replica group
alone does not combine or reserve physical capacity.

Profile numbers below are illustrative, not benchmark recommendations:

```json
{
  "id": "workstation",
  "engine": "ollama",
  "dialect": "openai_chat",
  "base_url": "http://workstation.lan:11434",
  "auth": "none",
  "models": ["qwen-model"],
  "location": "local",
  "resource_group": "workstation-gpu",
  "replica_group": "qwen-pool",
  "deployment_revision": "deploy-1",
  "lifecycle": "ready",
  "max_parallel": 1,
  "model_profiles": {
    "qwen-model": {
      "revision": "reviewed-weights-digest",
      "quantization": "Q4_K_M",
      "context_tokens": 8192,
      "prefill_tps": 450,
      "decode_tps": 30,
      "load_ms": 6000,
      "source_ref": "operator-measurement-2026-10-01"
    }
  },
  "telemetry": {
    "enabled": true,
    "workload_scope": "gateway_only",
    "interval_ms": 1000,
    "stale_ms": 5000,
    "timeout_ms": 2000
  }
}
```

The example explicitly asserts that all inference work on this resource enters
Ixway. Use `workload_scope: "shared"` (the default) when other clients call the
engine. Ollama reports residency but no queue or running counts, so shared
Ollama deployments retain prior replica order. Declaring exclusive Ixway traffic
permits gateway-based work estimates; direct clients invalidate that assertion.

Declare quality and capability separately through the **Models** table or
`declared_capabilities`. Placement requires the same model, nonempty matching
replica/deployment/artifact revisions, quantization, context limit and declared
class before it permutes replicas. Different GPUs may have different measured
rates. A model missing those equivalence facts retains strategy order.
Context eligibility uses the gateway's input-token estimate plus the supplied
output cap; the upstream tokenizer remains authoritative for actual context use.

An upstream performance-clustering system can supply Light, Standard and
Frontier declarations and approved target sets. Throughput, parameter count,
warmness and engine pressure never assign those classes here.

## Calibrate a deployment

The calibration import, its version-1 measurement format, coverage strata,
freshness and the offline `mix ixway.fleet.calibrate` task are in the
configuration guide's
[Calibrate a deployment](configure/local-inference.md#calibrate-a-deployment).

## External model performance contract

The version-1 manifest an external evaluation system supplies, its limits and
what Save changes are in the configuration guide's
[External model performance contract](configure/local-inference.md#external-model-performance-contract).

## Prefer local capacity

Create a routing profile with reviewed local and cloud alternatives. Select
placement **Preview** first, then **Enforce** after inspecting decisions.
Model-strategy mode and placement mode are independent: a model strategy in
shadow does not prevent enforced placement from changing dispatch order. Fleet
shows both modes and the local-first and session-pin settings separately.
The profile's **Models (in order)** editor lets operators move selected targets earlier
or later. Newly selected targets append; unchecked targets disappear. Edits and
background traffic refreshes preserve the reviewed order and unsaved draft.
Only explicit Save publishes it. Declared routing and evidence-unavailable
fallbacks use this order, subject to strategies, eligibility and session pins.
Local-first preference requires placement to be shadow or enforce. A topology
intent can declare:

```json
{
  "name": "ixway/local-standard",
  "capability": "standard",
  "residency": "any",
  "mode": "enforce",
  "placement": "enforce",
  "local_first": true,
  "pin": false,
  "targets": [
    {"backend": "workstation", "model": "qwen-model"},
    {"backend": "second-gpu", "model": "qwen-model"},
    {"backend": "approved-cloud", "model": "approved-alternative"}
  ]
}
```

All target backends must exist and satisfy the intent's class/capability and
authentication policy. Local preference applies within contiguous equal-class
bands; it cannot push an earlier Frontier choice behind a Standard model.
`residency: "local_only"` excludes cloud diversion entirely. Explicit
`location: "unknown"` does not satisfy that constraint. Deployment location is
an operator assertion, not an attestation of geography or provider retention.

With `pin: true`, the first chosen provider remains authoritative for the
session while it is eligible. Placement records a pin override. Prefer pinning
when cache continuity matters; use `pin: false` for per-request balancing.
Replicas are not assumed to share prefix caches. A resident model only means
its weights are loaded, not that the request's prefix is cached.

If cloud alternatives fail before a response begins, an enabled local-first
intent can reconsider its deferred local targets once. Existing cooldown,
deadline, capability, lifecycle and authorization checks still apply. This
includes local targets rejected by a busy hard reservation. It does not replay
a response that has already started. After a capacity wait, Ixway rechecks the
current deployment, credentials, model inventory, profile membership and hard
constraints before making an upstream request.

The profile form also exposes a first-byte latency target: a positive
millisecond value, `interactive` (2,000 ms), `batch` (no target), or empty. This
caps remaining admission wait, not an upstream deadline guarantee. Shared
resource limits, queue bounds, reserves and maximum waiting time remain in
**Gateway › Routing › Advanced → Backend capacity and waiting**. Only
the final candidate waits. Existing key budgets remain in **Settings › Access ›
Credentials**.
A maximum token rate requires known input and output rates; unpriced local
deployments and subscription targets are excluded rather than treated as free.
It is not a cloud spend budget or physical hardware allocation.

## Explain recorded placement

On **Gateway overview**, inspect **Placement decisions & shadow proposals** and
select **Explain**. The panel separates before-placement order, proposed head,
recorded relay, exclusions, dispatch attempts and pin overrides. It includes
recorded profile facts, telemetry age, work bounds and policy constraints, with
links to the relevant next actions. It reads the request's recorded evidence,
not today's deployment or engine state.

The asynchronous metadata-only sample contains at most 100 routed settlements
whose request timestamps fall within the last 15 minutes, refreshes every five
seconds and displays its latest 12 rows. Sample counts are not fleet totals.
Shadow head changes and predicted latency are proposals, not measured speedup
or savings. A recorded relay may still end as interrupted; its measured first
byte describes that served attempt. The **All routing decisions** link opens
the wider routing report. Missing fields on older records remain unknown.

## Reserve shared capacity

Configure `routing.dispatch` using the canonical resource key. For one gateway:

```json
{
  "resource:workstation-gpu": {
    "limit": 1,
    "foreground_reserved": 0,
    "queue_limit": 32,
    "wait_ms": 500,
    "batch_wait_ms": 30000,
    "aging_ms": 10000
  }
}
```

Every endpoint with that resource group uses the same atomic reservation.
For multiple gateways, declare exact `node_limits` whose sum fits the limit,
or use the existing `dynamic: true` allocator. Its leases/fences preserve the
ceiling during handoff and partitions; lost capacity is not reused until its
explicit recovery contract permits it. See [Routing and batches](routing-and-batches.md#bounded-synchronous-waiting).

`max_parallel`, peer-depth snapshots and engine metrics are advisory. They do
not create a hard cluster ceiling without a Dispatch policy. Change resource
identity or Dispatch mode only during a drained rollout across all gateways;
running leases retain the identity they acquired. Resource identity edits require
the old resource's endpoints to be drained/disabled, no observed outstanding work,
and the edited backend to remain drained until publication. Move existing
backend-ID Dispatch policies to the canonical resource key before assigning a
group; missing migrations are refused rather than silently dropping the limit.
Other clients calling the
engine directly bypass Ixway reservations.

A gateway that misses intermediate maintenance publications adopts the latest
authoritative topology safely. If old local work remains, it temporarily drains
the affected old and new resource domains, then completes the handoff after that
work finishes. Fleet displays the pending resource transition and blocks Resume
until the automatic handoff completes. A Registry restart retains this guard.
Removing an endpoint does not erase its running work: any surviving endpoint on
the same resource still includes that work in Fleet occupancy. The removed
endpoint cannot accept new requests. Retained membership follows observed local
and fresh connected-peer work; peer expiry is a loss of observation, not proof of
physical idleness. Dispatch's independent reservation fences remain authoritative.

Use **Drain** before maintenance: new selections and queued dispatches reject
that backend, while existing streams finish. **Resume** returns it to ready.
Disabling also rejects new work. These actions do not unload weights or kill
GPU processes. Topology writes retain current operator authorization and audited,
revisioned atomic publication.

## Read engine observations

| Adapter | Passive endpoint | Available placement signals |
|---|---|---|
| Ollama | `/api/ps` | Loaded-model residency only |
| vLLM | `/metrics` | Waiting/running requests, KV pressure, optional cache capacity |
| SGLang | `/v1/loads` | Waiting/running requests, waiting uncached tokens, token and request capacity, KV pressure |
| llama.cpp | `/metrics`, fallback `/slots` | Deferred/processing requests or slot occupancy/context capacity |
| TRT-LLM | `/metrics` | Supported exported queue/running/KV fields when present |

Set `telemetry.adapter` only when the endpoint differs from the backend's
engine declaration. An optional `telemetry.url` must use the same scheme, host
and port as the serving endpoint, without credentials/query/fragment in the
URL. Authentication is resolved from the backend; client-passthrough credentials
are unavailable to background polling. Redirects and retries are disabled.

Polling uses at most four workers per gateway and 1 MiB per response. One
deterministic connected owner polls each endpoint; timestamped observations
replicate in coalesced batches. Polling does not issue inference requests.
Missing, failed, stale and replaced-deployment samples stay unknown. Request
counts sum across ranks; KV pressure retains the hottest rank instead of
averaging it away.
Due endpoints are scheduled fairly, so slow endpoints cannot monopolize all
workers. Disabled, replaced or reassigned polling work is cancelled. SGLang
freshness uses the oldest engine-published rank timestamp; repeatedly fetching
an old cached load report does not refresh it. vLLM token capacity uses its
published resolved cache size and remains unknown when that field is absent.

Enforced local-first profiles can divert on fresh external engine pressure even
when no equivalent replica group exists. The initial heuristic enters diversion
when the engine has a waiting request, KV pressure reaches 95%, or running
requests reach known capacity. Recovery requires low-water pressure and a
500 ms dwell. These thresholds are recorded with the decision; they are not
calibrated guarantees. Stale/missing observations cannot trigger cloud diversion,
and no alternative means the request can still wait locally within Dispatch's
bounds.

Placement estimates require declared rates and enough current work evidence.
Enabled stale telemetry, unaccounted engine work or unknown peer token bounds
retain the prior order. Gateway input-token estimates remain held through the
request's full lease: transport keepalives and start frames cannot prove prefill
has ended. Fleet displays this distinction and the age/source of observations.
Enabled telemetry with missing running or queued counts also declines analytic
placement unless the operator declares `gateway_only`. With telemetry disabled,
placement uses gateway work estimates and records that assumption. Concurrency
estimates respect the smallest known engine, deployment and global Dispatch
ceiling. The physical reservation display distinguishes that resource ceiling
from this gateway's allowance and its local wait queue.

## Interpret cost and utilization

Gateway occupancy is upstream elapsed work, which can include engine queues
and client backpressure. It is not a GPU utilization or energy measurement.
Request-seconds may exceed wall seconds when requests overlap.

Shared-resource diagnostics union completed upstream intervals, then allocate
one declared fixed cost and one variable power estimate per bounded resource
window. Each local attempt records its resource identity and declared host
budget at dispatch, including attempts that fail before a cloud fallback
succeeds. Later endpoint moves do not reassign that work. Changes or gaps in
historical cost facts make allocation unavailable rather than repricing it.
The collector starts empty on restart, excludes unfinished work and marks
missing or bounded-away intervals incomplete. It cannot reconcile a power
meter or provider invoice.

New gateway requests carry dispatch-time resource and budget facts;
hardware-derived request costs remain **UNPRICED** until physical allocation can
be established. A resource's hardware budget may come from the selected endpoint
or another endpoint in the same resource group. Leaving the selected endpoint's
own cost model unset does not remove an inherited resource budget. Unknown
hardware facts do not produce zero-dollar inference.

When no hardware budget is declared for the resource, configured token price
rows retain their pricing authority. Existing supported conditional route-price paths
also retain their behavior; ordinary Ollama inference continues to use the price
table. Ollama without a resource hardware budget or configured model price
settles as the local token pricing policy says (Settings › Model Pricing,
[pricing policy](configure/pricing.md#undeclared-prices)): $0.00 by policy by
default, UNPRICED, or an estimated API equivalent. Each records its
counterfactual reference; Savings counts the first and last on their own
coverage rows rather than as a saving.

An advisory concurrency of one or a gateway permit alone cannot prove exclusive
host use throughout a request: direct clients, other gateways and policy edits
can introduce overlap. Hardware budget estimates remain available in Fleet's
resource windows. Historical envelopes without dispatch evidence retain the
legacy estimator for compatibility; their estimates do not prove physical use.
Hardware estimates require explicit idle/peak power, electricity rate and capital
cost, plus an amortization period when capital cost is nonzero. Missing required
facts are unknown; an explicit zero capital cost needs no amortization period.
Explicit zero costs are valid declarations. Fleet permits incremental cost entry
and displays an incomplete declaration as UNPRICED. Shared wait queues count once in the fleet
total even when several endpoints use the same resource.

## Qualify your fleet

Start in shadow, calibrate each deployment on representative prompt/output
sizes, then compare declared order and placement with the same approved models.
Include a slow GPU, concurrent long generations, cold weights, stale scrapes,
drain while queued, cancelled streams, cloud failure, gateway restart and peer
partition. Check tail latency, diversion count, per-resource reservations,
prefix-cache behavior and unpriced costs. Inspect settled decisions and run
`mix ixway.audit` against the resulting real traffic.

The source tests qualify routing mechanics and distributed coherence. They
do not establish a heterogeneous GPU speedup, savings or model-quality result.
The remaining deployment evidence lives in [the roadmap](roadmap.md). An
adversarial review of the fleet design found failure cases in stale
observations, pins and partitions; their repairs are covered by the source
tests, and the review's validation boundaries are the ones stated above.

## Finite local qualification

Ordinary local routing uses the provider wizard and needs no trial or grant.
**Local trials (optional)** in Model specs/Review provide a stricter, finite
workflow. They do not establish general model adequacy or GPU capacity.

The implemented slice accepts buffered native OpenAI Chat on one protected
resource/model/runtime, with explicit finite controls. The repository-helper
fixture uses an inert read-file tool and independent output checks. Its retained
qualification is a deterministic loopback-engine campaign, not real-model
efficacy: 4,096 request bytes/context tokens, 256 output tokens, a 512-token
template reserve and one physical request at a time. Each fixture run is bounded
to four sends/four minutes. Credentials, subscriptions, media, opaque state,
reasoning, streaming and arbitrary tool/history replay are outside that slice.

An owner reviews deployment identity/custody, runs separate development and
confirmation cohorts, then issues a task-bound grant. Its original monotonic
lifetime is at most five minutes, with primary-read freshness at most 15 seconds.
Changed identity, tasks, cohort, treatment or authority requires applicable new
evidence. Withdrawal is permanent; an old snapshot cannot reopen admission.
Failed or changed strict work does not fall through to an excluded cloud model.
A shared local Ollama installation stays attach/observe until its owner
establishes the required whole-resource control and termination contract.

All endpoints on the hardware must name the same protected resource. Only the
preallocated owner runtime admits this slice; another gateway, alias, model or
decision protocol cannot borrow it. Ordinary keys and trials share custody.
Unknown engine completion, cancellation or caller death retains work. An empty
queue, socket closure or elapsed lease does not prove hardware is idle.

### Reproduce the isolated consumer fixture

A disposable fixture in the source repository exercises this slice end to end:
it serves a private deterministic engine through the real gateway and writer,
drains derivation, and requires every offered request plus a complete traffic
audit. It refuses a shared or populated database and should never point at a
shared engine. Maintainers run it as described in the
[testing guide](testing.md#isolated-local-consumer-fixture).

### Invalidate and recover

Close physical admission in Review, withdraw affected grants and cancel pending
trials. Preserve uncertain custody and original evidence. If termination is
unknown, establish actual gateway/engine fencing; a new physical generation
requires a full gateway VM restart and explicit proof references, not an
authority-process restart. Review fresh custody/identity, rerun applicable
qualification and issue a new finite grant.

Before reverting to an older binary without this contract, fence all gateways
and direct clients and retire protected membership through current recovery.
Keep the forward schema; do not reverse qualification ledger migrations over
evidence rows. An application/config rollback or independently verified fenced
backup restore preserves history. Deleting evidence is not recovery.

Default-off exact stateless text reuse, optional judge protocol support and
offline economics/scenario tools qualify only their stated mechanics. No
Semantic Router Engine efficacy, deployed grant timing, model superiority,
physical allocation or cash saving follows from the fixture. Real campaigns
and wider stream/context/concurrency domains remain in the [roadmap](roadmap.md).
