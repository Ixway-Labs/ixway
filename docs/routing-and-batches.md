# Economic routing and inference queues

[Managed Codex accounts](codex-pooling.md) participate as individually scoped
backends, with quota/reset facts and declared subscription opportunity costs.

Open **Gateway → Routing → Advanced** (`/configure/routing?tab=advanced`) for the audited controls, schema examples,
consent notices, and a snapshot of configured Economic intents and local
artifacts. Application configuration remains bootstrap. No paid request is made
by the compiler. Settings → Instance → Topology & Activity still owns the atomic topology document.

Economic strategies, capacity limits, price feeds and durable batch acceptance
remain opt-in. Once configured, plan compilation and price feed polling are automatic;
future-window scheduling defaults on **within** the enabled batch lane. An
explicit stored `routing.batch_scheduling: false` still wins. Existing intent
strategies, shadow/enforce mode, session pinning and requested-tier floors do not
change. External routing stays advisory by default (ADR-0098).

## Economic plans

Select `Ixway.Gateway.Routing.Economic` on an intent, initially in shadow mode.
Its only option is `latency_usd_per_second` (default `0.0`), weighting estimated
generation plus waiting time against dollars. Declare `routing.profiles`:
The compiler prefers candidates projected to meet the intent's first-token SLO
before comparing weighted cost. This is an estimate, not a completion guarantee.

```json
{
  "local/qwen-model": {
    "ttft_ms": 250, "output_tps": 40,
    "marginal_usd_per_second": 0.00001,
    "source_ref": "operator-power-measurement-2026-09-10"
  },
  "cloud/provider-model": {
    "ttft_ms": 500, "output_tps": 100,
    "source_ref": "operator-latency-profile-2026-09-10"
  }
}
```

These values are illustrative, not provider claims. Keys are `backend/model`.
Cloud targets need input and output rows in the effective-dated pricing table.
Enter known peak/off-peak windows through the pricing API or configure automatic
price feeds below. The minute compiler materializes boundaries within a
ten-minute horizon. Missing prices never
become free, and local amortized reporting prices are not marginal route costs.

Separate interactive and batch buckets include gateway fleet depth and pending
durable workload. These are projections, not scraped engine queues. Expiry,
incompatible configuration or incomplete facts causes normal strategy fallback.
Existing session pins survive refresh. Use `pin: false` only when per-request
changes are appropriate. Synchronous ranking remains deterministic analytic ranking. Durable batches
add bounded joint placement below; neither is an empirically accepted quality policy.
Token buckets use upper bounds; an unspecified output cap uses the largest
65,536-token bucket. Requests above the grid decline. Rank estimates are not
settlement prices or promises about provider completion length.

## Bounded synchronous waiting

Example `routing.dispatch`:

```json
{
  "local": {
    "limit": 4, "foreground_reserved": 1, "queue_limit": 128,
    "wait_ms": 1000, "batch_wait_ms": 30000, "aging_ms": 10000
  }
}
```

`x-ixway-priority: batch` (also `low`) selects background priority; ordinary
requests are interactive and `critical` sorts first. These are scheduling hints,
not privileged entitlements. Queue overflow/expiry returns 429 with `Retry-After`.
Only the final candidate waits. Process death abandons its waiter, and lowering
limits never preempts running work. Aged background work may borrow reserves.
Waiting is also capped by the remaining request first-token SLO when one exists.

For a shared backend, add `node_limits`, e.g.
`{"gateway-a@host": 2, "gateway-b@host": 2}`. Exact BEAM node names are required,
the sum cannot exceed `limit`, and unassigned nodes get zero. Without this map,
limits are **per node**, not fleet-wide. Keep documents consistent and drain
before reallocating; asynchronous settings are not a fenced handoff protocol.

### Dynamic fleet allowances

Set `"dynamic": true` alongside a backend's `limit` instead of `node_limits`.
Here `limit` is fleet-wide. Every second, background allocation exchanges demand
and drain acknowledgements through Postgres; admission still uses ETS only.
Demand includes active/queued work and immediate capacity refusals, so a node
with zero allowance can ask for a share. Grants expire after ten seconds if
renewal cannot complete. Cold/stale nodes queue within their configured bounds
or return capacity 429s; existing streams are not killed.

Capacity moves only after the donor installs an atomic admission fence and
acknowledges that its active count drained below that fence. Lost nodes retain
their charged capacity: heartbeat expiry is **not** permission to reuse it.
This intentionally sacrifices availability during partitions. Use the explicit recovery protocol below; never delete allocation state to recover an uncertain owner. Mode changes (including
removing a dispatch policy) require a drained rollout across every gateway.
The allocator moves gateway concurrency permits, not GPU replicas or hardware.
Foreground reserves apply conservatively to each node's allowance. A small
allowance may be entirely reserved, in which case background work waits for
aging before borrowing it. Configure `batch_wait_ms` longer than `aging_ms`
when that borrowing is desired. Placement estimates do not guarantee immediate
availability of a node-local background slot.

## Automatic price feeds {: #automatic-tariffs}

Set price feeds (`routing.tariff_sources`) through the settings API or
**Settings → Model Pricing → Prices** ([price feeds](configure/pricing.md#price-feeds)). Example configuration
(the URL and rates below are illustrative; no source ships enabled):

```json
{
  "cloud-contract": {
    "adapter": "windows",
    "url": "https://tariffs.example.com/ixway.json",
    "backend": "cloud",
    "models": {"provider-model": "provider-model"},
    "freshness_seconds": 86400,
    "token_env": "IXWAY_TARIFF_FEED_TOKEN"
  }
}
```

`models` maps local gateway model IDs to feed model IDs. `token_env` is optional;
its value is never stored in settings or snapshots. It may not name a variable
Ixway itself reads (`SECRET_KEY_BASE`, `DATABASE_URL`, `IXWAY_ENCRYPTION_*`,
`IXWAY_ADMIN_*` and the like), and setting or changing it needs
`configure_gateway` in addition to `configure_pricing`. Feeds are polled every five
minutes, with redirects/retries disabled, a 15-second request timeout and a
4 MiB response cap. Successful normalized imports are durable and idempotent for
the same observation. Failed fetches/invalid documents leave prior finite facts
in place. Imported facts are backend-scoped catalog rates, not negotiated
overrides; existing pricing precedence and fallback still apply.

The `windows` response contract is:

```json
{
  "version": 1,
  "windows": [{
    "model": "provider-model",
    "effective_from": "2026-09-10T00:00:00Z",
    "effective_to": "2026-09-11T00:00:00Z",
    "input": "2.00",
    "output": "8.00"
  }]
}
```

Rates are nonnegative decimal strings in USD per million tokens. Both rates
must cover the current instant for every configured model; future intervals may
be supplied without overlap. The importer clips all intervals to the source's
freshness limit (300–86400 seconds), retains past rates and records normalized
source snapshots. It never treats a missing rate as zero. The `windows` adapter accepts explicit UTC windows at whole-second precision.
The `weekly` adapter below expands recurring local calendars. Subsecond boundaries are refused rather than rounded into
an earlier price. Removing a source stops polling, not the validity of facts
already published; withdraw/override invalid prices through the pricing control
plane rather than relying on a source being disabled.

For current OpenRouter list prices, use `adapter: "openrouter"` and
`url: "https://openrouter.ai/api/v1/models"` with exact model mappings. This
adapter converts the documented prompt/completion per-token fields; it does not
invent future discounts or claim account-specific prices. See the
[OpenRouter models contract](https://openrouter.ai/docs/api/api-reference/models/list-all-models-and-their-properties).

### Recurring local calendars

Use `adapter: "weekly"` with the same source URL, mappings and freshness limit.
A version-1 feed supplies `rules`, for example:

```json
{"version": 1, "rules": [{
  "model": "provider-model", "zone": "America/Denver",
  "weekdays": [1, 2, 3, 4, 5, 6, 7],
  "start": "00:00:00", "end": "00:00:00",
  "fold": "reject", "gap": "reject", "input": "2.00", "output": "8.00"
}]}
```

Weekdays are ISO Monday=1 through Sunday=7. An end at or before the start is on
the next local day; equal times mean a full day, whose UTC duration can change
at DST. `fold` must be `earlier`, `later` or `reject`; `gap` must be `skip` or
`reject`. A skipped occurrence supplies no rate. Completeness still requires
both prices at the current instant. Adjacent windows are legal; overlaps are
rejected. At most 256 rules expand within the source's 24-hour maximum horizon.
Imports retain the IANA database version. The release locks `tz`; timezone data
updates require a dependency/release update, never a background download.

For the [LiteLLM published price document](https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json),
use `adapter: "litellm"` and exact model mappings. The adapter reads
`input_cost_per_token` and `output_cost_per_token` into current finite USD rates.
Missing/negative rates reject the import. Context-dependent tiers, cache prices
and vendor discounts are not inferred from other fields. Configure a narrower
feed if the upstream document exceeds the shared 4 MiB transport cap.

### Reclaiming quarantined capacity

These endpoints require the existing admin API credential:

1. `GET /api/admin/routing/allocations/:backend` returns exact incarnation IDs,
   revisions, held capacity and fence receipts.
2. `POST .../:backend/fence` with `{"owner": "node@host/incarnation"}` permanently
   blocks that incarnation from receiving grants. Record the returned revision.
3. Terminate/fence that VM externally and verify its provider-side work has
   stopped. A stale heartbeat, expired grant or missing node is insufficient.
4. `POST .../:backend/release` with the owner, exact `revision`,
   `"upstream_stopped": true` and an `evidence` reference to that external proof.

A stale revision is refused. Release keeps the tombstone, so an old VM cannot
rejoin with its former identity. The database fence alone does not terminate an
upstream or invalidate an already installed local grant. Receipts are durable
control metadata; never paste credentials or prompt content into evidence.

## Durable batches

Migrate and run the `inference_batch` Oban
queue on nodes with a reachable local HTTP gateway (default two workers/node).
Tune `jobs.inference_batch_concurrency` under **Settings → Instance → System & Limits**
(`/configure/instance`) (or `IXWAY_INFERENCE_BATCH_CONCURRENCY`). It applies live to running
queues on each node and is restored at boot; it does not start stopped queues
or preempt running work. Concurrency is per node, independently of fleet dispatch
allowances. When `routing.batches_enabled` is unset, direct connections to providers
with a batch inference API enable automatic admission. Ixway recognizes
providers whose pinned catalogue declares batch support or batch prices,
including Google and xAI. It also recognizes documented APIs from
[Vertex AI](https://docs.cloud.google.com/vertex-ai/generative-ai/docs/samples/generativeaionvertexai-batch-predict-gemini-createjob),
[Mistral](https://docs.mistral.ai/inference/batch-processing),
[Groq](https://console.groq.com/docs/batch),
[Together AI](https://www.together.ai/batch-inference),
[Fireworks](https://fireworks.ai/blog/batch-api), and
[Alibaba](https://docs.modelstudio.console.alibabacloud.com/en/model-studio/batch-inference). All declared destinations of an alias or profile
must qualify. Set it to `true` to accept ordinary jobs for other backends or
`false` to pause all submissions and new worker claims. Reset restores
automatic admission when providers change.
By default these are ordinary non-streaming gateway calls. Explicit native
provider execution is a separate opt-in described below. Submit with an existing virtual key:
Turning the setting off pauses new worker claims as well as submissions; running
calls may finish, and status/cancellation remain available.

```http
POST /v1/ixway/batches
x-ixway-key: <virtual-key>
Content-Type: application/json

{
  "idempotency_key": "daily-summary-2026-09-10",
  "name": "Daily summaries",
  "expires_in_seconds": 3600,
  "requests": [{
    "custom_id": "summary-1",
    "path": "/v1/messages",
    "body": {
      "model": "ixway/economy", "max_tokens": 1024,
      "messages": [{"role": "user", "content": "Summarize this report."}]
    }
  }]
}
```

The 202 response contains `data.id`. Same idempotency key and payload returns the
same batch; changed content returns 409. `x-api-key` and Bearer auth also work.

| Operation | Path |
|---|---|
| Status and item metadata | `GET /v1/ixway/batches/:id` |
| One result | `GET /v1/ixway/batches/:id/results/:custom_id` |
| Cancel | `POST /v1/ixway/batches/:id/cancel` |

The API allows only the submitting key to read/cancel. Browser custody and
project workflow authority are described below. Allowed item paths are `/v1/messages`,
`/v1/chat/completions`, `/v1/responses`; arbitrary URLs, authentication/priority/session headers, streaming
and provider-background requests are rejected. Use URL-safe custom IDs. Optional per-item `headers` accepts only the five
constraint headers: `x-ixway-capability`, `x-ixway-residency`,
`x-ixway-latency-slo-ms`, `x-ixway-max-cost-per-mtok` and
`x-ixway-required-capabilities`. Names must be lowercase; values are strings,
validated by the same parser as interactive requests. Constraints cannot relax a
profile. Each value is bounded to 1,024 bytes; unknown names and CR/LF are refused.
The worker owns the credential, batch priority and item session identity.

Gateway results include a `disclosure` map of the recognized `x-ixway-*` routing
response headers, alongside `request_id` and the provider body. Unknown spend
remains unknown; the selected model is not a subscription fee allocation.

Limits:
100 items and 1 MiB encoded submission, ten unexpired batches/key, TTL up to 24
hours, 4 MiB result/item. Status reads do not load all results into memory.

Item states: `pending`, `running`, `completed`, `failed`, `interrupted`,
`cancelled`, `expired`, `unauthorized`. Batch `completed` means every item is
terminal, not successful: inspect counts. Proven predispatch capacity rejection
is rescheduled; upstream errors are not. An interrupted item may have executed
and billed: check provider records before explicitly resubmitting with a new
idempotency key. Cancellation cannot undo billing.

Payloads, results and original-key credentials are encrypted with row/purpose
binding. Keep the endpoint encryption root stable and identical across workers.
Submission consents to retention even with raw capture off. Terminal work loses
its payload; the cleanup sweep erases terminal credentials and deletes batches
seven days after submission. The sweep runs every five minutes, so physical
deletion is not immediate. Expiry bounds attempts; it is not a completion SLA.

A batch with per-item constraints uses ordinary gateway execution for those
items. The future-window optimizer excludes them, because its profile-level
estimates do not model the stricter request. This does not relax enforcement:
normal gateway routing rechecks constraints, permission, quota and capacity.
Native provider batches refuse non-empty per-item headers.

`latency: batch` on an intent or SDK helper only leaves the first-token SLO
unset. `x-ixway-priority: batch` is a synchronous scheduling hint. Only a POST to
`/v1/ixway/batches` creates durable work; none of these forms implicitly chooses
provider-native execution.

### Inspect and manage queued work

Choose the view for your responsibility:

| View | Scope | Workflow authority |
|---|---|---|
| Personal → Jobs (`/me/jobs`) | Current personal ownership or service custodianship, intersected with readable projects | Current custodian |
| Organization → Work → Workload (`/workload`) | Authorized aggregate projects; current backlog and retained seven-day outcomes | Read-only report |
| Jobs, project scope (`/workload/jobs`) | Authorized aggregate projects with people disclosure | Current project administrator |
| Gateway → Jobs (`/gateway/queue`) | Organization-wide operator metadata | Current gateway operator |

All workflow changes also require recent authentication and a writable runtime.
Unit-scoped reporting stays unavailable because submissions carry no trusted
unit attribution; a unit grant never widens to the whole project. My jobs still
honours custody. The global operator disclosure boundary is unchanged.

Optional `name` identifies the job (1–128 UTF-8 bytes), participates in
idempotency and is visible to metadata readers. Keep content out of names.
Existing submissions use request `custom_id` as their label. Search, state and
project filters run before the 2,000 matching-request cap. The partial marker
also qualifies triage counts and oldest pending age. Direct submission-ID
lookup works independently of the board prefix.

Six lanes show attention, running, ready, collecting, scheduled and paused work.
Cards name the job before key/model metadata and show elapsed submission age
and release conditions. A collection opens group membership; select a specific
submission before acting. Every control names its pending/running scope. Recent
outcomes retain the latest 20 fully finished submissions within seven days,
including failures and cancellations. Selection survives completion.

Projected dispatch turns describe fair key claims across a complete operations
snapshot. A native provider group takes one turn. New arrivals and concurrent
workers can change them. Filtered, custody/project and clipped populations
withhold global positions. Neither completion order nor private provider order
is inferred. Metadata refreshes every five seconds; Freeze view pauses sampling,
and failed refreshes retain a labelled stale answer. Selecting or filtering a
frozen view performs one explicit read while automatic sampling remains paused.

**Pause pending**, **Resume pending**, **Release hold** and **Cancel submission**
are audited per-submission workflow actions. Pause leaves active requests and
provider reconciliation running. Release hold resumes the submission and
releases collection/economic holds, then normal authorization, routing, local
task authority and capacity apply. It does not turn on globally disabled batches.
Cancellation after dispatch can still incur spend; native cancellation remains
visibly requested during reconciliation. Settings and concurrency stay in
Settings, linked only for permitted readers.

The inspector distinguishes collection deadline, planned eligibility, attempt
expiry and seven-day result retention. Projected cost reads the scheduler's
`estimated_cost_usd` with candidate/basis details, and remains an estimate.
Workload links eligible readers to Spend and Savings; it invents no per-job
actual/projected accounting join. Unknown local cost stays unknown.

Queue metadata reads load no credentials, prompts or results. Browser **View
result** links are confined to current personal/service custody plus self-content
or project content disclosure. They return private, no-store responses and do
not grant an operator or project administrator another person's result. The
submitting-key result API remains available.

For this upgrade, pause batch admission, drain old inference workers, apply the
migration and update every worker sharing the database before enabling batches
and using queue controls. Older workers do not understand collection or
per-submission holds. A mixed-version worker pool cannot enforce those holds.

### Collect compatible work before dispatch

An optional top-level preference adds a bounded collection hold:

```json
"queue": {"min_items": 8, "max_wait_seconds": 30}
```

Use this alongside `idempotency_key` and `requests` on the ordinary batch POST.
Every member must share the path, requested model and constraint headers.
Compatible submissions on the **same virtual key** with the same queue policy
collect together. The target is 2–100 pending requests; the wait is 1–300 seconds
and must be strictly shorter than `expires_in_seconds`. This is unavailable with
native execution. Invalid or unknown options are refused.

The cohort seals at the target count or its oldest collection deadline. Paused,
cancelled and expired submissions do not fill it; later arrivals begin another
cohort. Status returns `queue.policy`, `collect_until`, `released_at`, `paused_at`
and `dispatch_now_at`. Retries with the identical submission reuse its original
deadline; changed preferences conflict under the same idempotency key.
Deadline release occurs on the next worker check. A due collection whose
worker has not run is labelled **Release due · awaiting worker**.

The wait bounds **collection**, not total completion time. Released requests
still pass through economic scheduling and ordinary gateway execution. Worker
concurrency and capacity determine how many dispatch together. Engines may form
continuous batches internally, but this preference does not create a GPU bulk
request or apply a provider batch discount. Collection alone is no savings
evidence. Omit `queue` to preserve the existing behavior.

Automatic profile-level collection defaults, cross-key coalescing and
engine-native batching remain separate work; [ADR-0264](adr/architecture-decisions.md#adr-0264)
records the foundation, initial contract and gaps.

### Future-window scheduling

`routing.batch_scheduling` defaults to true; turn it off to release deferrals or
keep enabled batches immediate. This does not enable the batch API. Address the body
explicitly to an Economic intent with `mode: :enforce`, `pin: false`, complete
profiles and prices; provide an output cap for useful bounded estimates. Other
strategies, shadow/pinned intents and default/mapped model addressing execute
normally. No model rewrite or provider-native Batch discount is introduced.

The scheduler compares known windows up to the batch's original 24-hour maximum
expiry, including dollar-weighted waiting cost. It serializes conservative
interval reservations across candidate backends and protects the configured
foreground reserve. Estimates must fit the price window, a five-second expiry
margin and the 300-second client bound. Unknown/infeasible horizons execute
normally; estimated completion is not a guarantee.

Status responses include each item's `scheduled_at` and `schedule`: reason,
projected finish, cost/objective, generation and price-row references. A deferred
item remains `pending`, releases its Oban worker slot, and rechecks at least once
per minute. Turning scheduling off releases pending deferrals on their next
wake. Cancellation, expiry, authentication and ordinary gateway budgets/routing
still apply; running work is never rescheduled. Placement compares the greedy baseline with deterministic joint orderings of
up to eight pending items sharing a batch and Economic intent. Other batches and
running work remain fixed reservations. A joint result must improve the summed
objective and place every member feasibly. Status records `method`, `joint_size`,
`joint_objective` and `baseline_objective`; neither this bounded heuristic nor its
all-candidate reservations promises a global optimum or provider capacity.

### Durable fairness

Ready work takes turns across submitting virtual keys, using the least recently
served key and its oldest ready item. A future scheduled item cannot hold up
another ready key. Claims are serialized across gateways and service timestamps
come from Postgres. A capacity-rejected attempt consumes a turn before retrying.
This is request-turn fairness, not token-weighted or organization-level fairness;
a native batch is one bounded group turn. Oban wakeups and configured worker
concurrency still determine when an eligible turn runs.

## Explicit provider-native batches

Configure `routing.native_batches` under **Gateway → Routing → Advanced**:

```json
{"anthropic-api": {
  "adapter": "anthropic", "price_multiplier": 0.5,
  "source_ref": "reviewed-provider-contract-2026-09-14"
}}
```

The numeric factor is an operator declaration against the backend's ordinary
input/output/cache component prices; this example does not configure a live
account or automatically apply a vendor discount. `adapter` is `anthropic` or
`openai`. Use a direct HTTPS origin with an explicit API-key/bearer credential,
matching provider identity and exact model declarations. Translation overrides,
credential shards, custom upstream paths and Codex subscription accounts are
refused. Keys governed by defaults, profile restrictions or mapping consent must
use the normal gateway lane. A deployment-wide default policy or active holdout
also refuses native work, so direct submission cannot bypass routing policy.
A `/v1/responses` line that names stored state another project created refuses
the whole batch (see
[projects that share a credential](api.md#stored-state-between-projects)).
Native batches do not use Economic intent deferral
or gateway concurrency permits as provider queue reservations.

Add this field to an otherwise ordinary submission:

```json
"execution": {"mode": "native", "backend": "anthropic-api"}
```

All members must have the same path and model, URL-safe custom IDs of at most 64
characters, and an explicit output cap of 1–65,536. Anthropic accepts
`/v1/messages`; OpenAI accepts `/v1/chat/completions` and `/v1/responses`.
Existing 100-item/1 MiB submission limits apply. Results are capped at 4 MiB per
item and 16 MiB per provider file. Budget checks use the aggregate undiscounted
byte/output-cap estimate at the selected backend; unknown prices refuse a
budgeted key. Each member consumes rate-limit admission. Budgets remain soft
under concurrent groups and delayed provider settlement.

The batch response's `execution` reports submission state, provider ID, known
OpenAI input-file ID and cancellation/result errors. A create with an unknown
outcome becomes `interrupted` and is never retried automatically. Check the
provider before resubmitting. Known IDs are polled durably, including after worker
recovery. Partial OpenAI output and error files are joined by custom ID; duplicate
or unknown IDs leave the work pending reconciliation, and missing results become
explicit interrupted items. A provider success after cancellation still settles
and remains available as a completed item.

Cancellation, key revocation and expiry request provider cancellation and keep
polling. Turning batch admission off pauses new submissions, while known provider
work continues to reconcile. Encrypted provider credentials are retained for that
purpose even after the gateway connection changes, then erased when work is
terminal or reaches the seven-day local retention boundary. Local expiry/deletion
does not erase provider files: native submission is explicit consent to provider
retention too. See the [Anthropic contract](https://platform.claude.com/docs/en/build-with-claude/batch-processing)
and [OpenAI contract](https://developers.openai.com/api/docs/guides/batch).

Each returned result is committed idempotently into the existing customer ledger.
Provider usage is authoritative; the declared price multiplier and source are
recorded in routing evidence, with `native_batch_declared_multiplier` as the cost
basis. Missing usage/prices remain UNPRICED. No provider generation or first-token
timing is inferred from elapsed batch time.

## Verification

The maintainers' routing-plan benchmark measures compiled interval lookup and
uncontended fenced admission, with an injected stall as its failing control.
It does not measure HTTP, body parsing, loaded-queue fairness,
provider-native batch formation or physical engine performance.

The source test suite covers mechanics and multi-node peer contracts, and the
[gateway overhead benchmark](performance.md) measures whole-gateway fixture
traffic. The [testing guide](testing.md#gateway-and-routing-benchmarks) has
the maintainer commands. Actual deployed recovery, fairness, throughput and completed-task
economics need the [roadmap's qualification](roadmap.md#local-engines-subscriptions-and-durable-work).
