# Operability reference

Current operator surfaces. Examples assume the gateway is at
`https://ixway.example.internal`. Administration accepts scoped platform or
named automation credentials; the standalone deployment recovery bearer is
shown below. Missing or invalid credentials return 401, and valid credentials
without the action's authority return 403. Managed installations refuse the
recovery bearer. See [API keys](api-keys.md) for ordinary integration credentials.

## Fleet traffic

Open **Gateway overview** (`/gateway`) to follow requests from ixway
to configured destinations; **Gateway › Routing › Activity** (`/routing`) shows
why each request went where it did. Select a destination for the last sixty seconds of
observed settlements: first-byte and request-duration means, output tokens,
errors/interruption, priced subtotal and UNPRICED coverage. The map refreshes
each second. **Pause** freezes the view; **List** provides a table alternative.
Local/cloud filters and six-destination pages keep larger fleets readable.
Above the map, Performance shows gateway-added time to first byte, error rate
and failovers over 24 hours or seven days. Expand **Latency and failure details**
for backend health and trends.

**In flight** includes fresh connected-peer depth. **Waiting to dispatch** is the
bounded dispatch queue on the serving gateway node, before upstream dispatch.
Declared parallelism is configuration. None measures a cloud provider's or a
local engine's private queue, and traffic bypassing ixway is not visible.

The batch panel refreshes active item metadata every five seconds. **Ready**
means due, **Scheduled** means a future execution window, and **Running** means
a worker has claimed the item. Disabled batch execution can still have ready
work. Running work can also be waiting for dispatch or already in flight;
these counts overlap. Expired/cancelled pending work awaiting cleanup is shown
separately. An intent's scheduling candidates are not guaranteed destinations.
Failed queries retain their last timestamp and an explicit stale indication.

Recent usage is memory-only and starts fresh when the collector restarts.
It includes only settlements received during the window, with missing token
measurements and unpriced requests disclosed separately. Use **Requests** from
the destination inspector for durable history. After installing the feature,
apply migrations and restart the application to start its supervised collector;
do not compile or migrate underneath a live development server.

## Product news

The **Notifications** bell shows product announcements and links to your pending MCP
reviews. Opening the panel marks announcements as seen. Reviews stay visible
until you decide them or they expire. **All notifications** opens the archive at
`/news`. An instance owner or operator with current publication permission
can publish a Markdown update there, immediately or at a future UTC time.
Scheduled updates need the application's ordinary Oban worker to announce
when due. Review the rendered update, audience and UTC time before confirming.
Blank publication time means now. Under **Your scheduled updates**, the publisher
can inspect, reschedule or cancel their own future all-reader notices until publication.

Updates with no audience are visible to all signed-in readers. Trusted
integrations can publish for a `user:<id>` audience or the cloud application's
current reader audiences through `Ixway.News`; the publication form publishes
to everyone. Seen state is not acknowledgement of a payment or operational
notice. Those delivery and acknowledgement workflows belong to the cloud
application. OSS installations need no cloud connection to publish or read news.

## Node worker budgets

An installation's saved job concurrency settings apply per node. A deployment
can keep smaller gateway replicas within explicit worker budgets by setting
`config :ixway, Ixway.Operator.ConfiguredOban, queue_ceilings: [default: 1,
derive: 1, extract: 1, intel: 1, inference_batch: 1]` in that node's runtime
configuration. Each configured queue resolves to the smaller of its shared
setting and local ceiling, at boot and on subsequent setting changes. Other
queue options and pauses remain intact; an absent queue remains absent and
`queues: false` continues to start no producers. Invalid or duplicate ceilings
refuse startup. Changing deployment ceilings requires controlled node replacement.
These are local resource bounds, not a cluster-wide concurrency or exactly-once
guarantee. Include every active replica's pools and workers in SQL/CPU budgets.

## Operational events

Set `IXWAY_OPERATIONAL_LOGS_ENDPOINT` in the serving deployment to opt in.
Use the full OTLP/HTTP JSON logs URL of your collector, for example
`https://collector.example.net/v1/logs`. Ixway uses the configured destination
directly and follows no redirects. Supply a URL without embedded credentials,
query parameters, or a fragment. Configure collector access and retention
in the deployment. Select the `ixway.operational_events` instrumentation scope
at the collector.

The schema version is `1`. The resource identifies the serving boot with
`service.instance.id`; records have `ixway.scope=physical_boot`. A shared
database can contribute errors on more than one boot. Each event reports the
observing boot only. The exporter provides no tenant-specific stream and
carries no request IDs, tenant IDs, SQL text or parameter values, exception
text, credentials, URLs, or captured content.

| Event code | Severity | Meaning |
| --- | --- | --- |
| `runtime.observer_started` | Info | The exporter started observing this boot. |
| `runtime.coverage` | Info | Cumulative observation and transport counters. |
| `gateway.refused`, `gateway.shed` | Warn | A gateway refusal or an admission shed with a bounded category. |
| `gateway.upstream_failed`, `gateway.upstream_interrupted`, `gateway.transport_failed` | Warn | Settled upstream errors, interrupted upstream streams, or gateway 502/504 outcomes. |
| `observe.dropped`, `observe.failed` | Error | Envelopes dropped or a failed observation storage stage. |
| `observe.degraded` | Warn | Observation accepted with degraded coverage. |
| `database.query_failed` | Error | A primary or query pool operation returned an error. |
| `database.checkout_slow` | Warn | Observed checkout time of at least 25 ms in the primary or query pool. |
| `worker.failed` | Error | Oban reported a job exception. |

Events are coalesced by code and `ixway.category` into approximately five-second
batches. `ixway.count` is the number of observations in that group.
`observedTimeUnixNano` is the batch collection time. Native Logger output
remains available separately.

The `runtime.coverage` heartbeat reports `ixway.observations` plus successful
`ixway.sent_records`, `ixway.lost_records`, and `ixway.failed_exports` through
the previous send attempt, and `ixway.started_at_ms` identifies when the
exporter attached. Observations count occurrences and records count
coalesced entries, including heartbeats. Counts reset if the exporter restarts.
During an outage a release-shell operator can inspect the latest counters with
`Ixway.OperationalEvents.status()`. A failed batch is counted and discarded.
A partially accepted batch counts the collector's rejected records as lost.
Coverage starts when the exporter attaches and applies only to these sources.

## Admin API

Every route is under `/api/admin` and accepts JSON with an authorized Bearer
credential. This standalone recovery example creates a deployment-managed key;
scoped automation issuance instead needs explicit service custody and a current
responsible person as described in [the API contract](api.md#current-authority-and-administrative-edits).

```sh
curl -sS https://ixway.example.internal/api/admin/keys \
  -H "authorization: Bearer $IXWAY_ADMIN_TOKEN" \
  -H 'content-type: application/json' \
  -d '{"name":"agent-prod","budget_usd":"100","budget_window":"monthly","rpm_limit":60,"tpm_limit":100000,"raw_capture":false}'
```

The `token` in the response is shown once. Only its SHA-256 is stored. Key
updates use `PATCH /api/admin/keys/:name` with the listed `revision`; revocation uses
`DELETE /api/admin/keys/:name`; listing uses `GET /api/admin/keys`.

The **Keys & connections** page and Settings › Access › Credentials show active keys by
default. Revoking automatically moves a key to the revoked view; **All** shows
both. Configure calls the revoked view **Archived (revoked)**. Archival is a view over
the existing revoked status, not deletion: identities remain available for
historical and late-arriving logs. "No recorded activity yet" is informational,
not proof that deletion is safe. Expand **Key ID** to copy a UUID for a policy.
The admin API continues to list all keys.

Dashboard headline counts use compact units (`1k`, `2.56M`). Headline monetary
magnitudes round up to the nearest $0.01 and carry `~` when approximate. Hover
or keyboard-focus the number for its exact source value. Detailed tables and
accounting retain their existing precision and unpriced states.

Price declarations use `POST /api/admin/pricing` with the same fields as the
settings page: `pattern`, `usage_type`, `usd_per_million`, `provenance`,
`source_ref`, and optional `backend_id`. Declarations are effective-dated and
supersede rather than rewrite history.

## Runtime settings

`GET /api/admin/settings` returns every supported setting and its winning
source together with its type, options, environment override, apply timing,
description, group and edit `revision`. `PUT /api/admin/settings/:key` accepts
`{"value": ..., "revision": N}`. `DELETE` sends `{"revision": N}` and removes
only the stored layer. Read the current revision first; stale or missing
revisions return 409, including after a reset. Values pinned by the
matching environment variable return `environment_locked`; the API never
accepts a write the runtime would silently ignore.

**Settings** (`/configure/<area>`, ADR-0248) renders the same registry by
task. Its areas are Setup, Providers & Models, Routing, Pricing, Optimization,
Access, Organization, Data & Privacy, Intelligence and Instance. Access holds
sign-in policy; Instance holds system limits, operations, integrations (metrics,
trace export, mail) and topology history. Each area opens only for the action
it needs. Generic settings and staged editors use the review bar; provider/model
edits, credentials, Restore and operations retain their own checked save flows.
The retired `/settings` page and its section links redirect to the
area that now holds them. The configuration guide (`/docs`) explains every
area and setting; its settings reference is generated from the same registry.

"Edits apply after restart" describes timing, not a pending restart. Details show
whether a value is inherited, saved or environment-managed. Global strategy
overrides are explicitly distinguished from the settings of individual intents.
Opening a control or search result does not activate it. The registry covers:

- extraction, local intelligence, session reconstruction, and classification;
- shaping, prompt cache, semantic cache, and inference-debt policy;
- atomic gateway topology, request/capture bounds, and overload admission;
- economic routing, finite price-feed imports, bounded dispatch and durable batch jobs
  ([rollout and defaults](routing-and-batches.md));
- observation, execution-telemetry, retention, and dashboard-feed capacity;
- live Oban queue concurrency and Ixway-owned egress pool capacity;
- Prometheus access, OTLP metrics/trace export, and passwordless mail delivery.

Each setting says whether it applies immediately or at the next instance
restart. Stored changes append an `operator_setting_changes` row with actor,
source, old value, and new value. The atomic `gateway.topology` JSON document
holds backends, aliases, intents, catalog defaults, capabilities, routing
policies, holdout, and the counterfactual baseline; the complete document is
validated before ETS swaps, so partial topology changes never serve traffic.

Only bootstrap substrate stays outside the registry: database connectivity,
the listen socket, Erlang distribution/cookie, release material, and the
encryption root. Compiled extension modules and accepted optimization artifacts
also stay outside arbitrary settings because their build/evidence gates remain
authoritative.

## Encrypted credentials

`POST /api/admin/secrets` accepts `name`, `purpose`, and `credential`. The
plaintext is returned nowhere. `GET` lists only reference metadata and
`DELETE /api/admin/secrets/:name` refuses while a topology or setting still
uses the reference.

Credentials are AES-256-GCM encrypted under the independent encryption keyring
(`IXWAY_ENCRYPTION_KEYS` and `IXWAY_ENCRYPTION_CURRENT_KEY`; ADR-0149 §7), not
under the endpoint's secret key base, and decrypted into protected ETS. A write
is refused until a current key is configured; see the
[deployment guide](deployment.md). Ordinary setting/history rows contain only a
reference name. Gateway topology accepts references such as:

```json
{"auth":{"type":"api_key","secret":"anthropic-primary"}}
```

Extraction, mail, metrics scrape/export, and execution trace export have named
`*_secret` settings. Which credential wins when both a deployment value and a
saved reference exist depends on the setting:

- **Mail** (`MAILER_API_KEY`) and the **metrics scrape token**
  (`IXWAY_METRICS_SCRAPE_TOKEN`): the environment value wins; the saved
  reference is read only when it is absent.
- **Execution trace export** (`execution.export_bearer_secret`) and **OTLP
  metrics push** (`metrics.otlp_bearer_secret`): a saved reference that
  resolves replaces the `authorization` header configured at boot, including
  `IXWAY_TRACE_EXPORT_BEARER_TOKEN`.
- **Extraction** (`extract.api_key_secret`, `extract.gateway_key_secret`,
  `extract.classification_key_secret`): a saved reference replaces the
  configured key, and one that no longer resolves removes it rather than
  falling back.

Execution trace export and OTLP push resolve only vault entries stored for the
**trace export** purpose, and labeling resolves only **provider** entries. A
reference to an entry of another purpose is refused when saved and sends no
credential when read. After upgrading, re-store a credential that was saved
under another purpose as a trace-export entry (Settings › Access › Secrets)
if its OTLP setting stops authenticating. A stored credential is never sent over
plain `http://` to a host other than this machine. The deployment's own
`IXWAY_TRACE_EXPORT_BEARER_TOKEN` is unaffected and keeps going to the collector
the deployment names, `http://collector:4318` included; it is not sent to an
export endpoint that was changed in settings to a different one.

This store is the self-hosted application facility, not an external
secret-manager replacement.

For a same-node `extract.backend=self`, mint one active key with
`role: extraction` (and `role: classification` when the ladder escalates to
`self`) but do not place its plaintext token in configuration. The loopback
client uses a random per-boot assertion accepted only from loopback and maps it
to that ETS-warmed role key, so ordinary key budgets, limits, settlement, and
revocation still apply. `IXWAY_EXTRACTION_KEY` and
`IXWAY_CLASSIFICATION_KEY` remain compatibility credentials for an explicitly
remote gateway URL.

## Safe operations

Settings › Instance › Operations and `/api/admin/operations` expose the
running-instance equivalents of operational Mix tasks: extraction and local
fingerprint backfills, scoped reingest, live-data audit, chain verification,
pricing refresh, local capability probes, latency/intelligence evaluation, and
rollup repair.

These are durable Oban jobs, not a shell bridge. Inputs are typed and bounded;
spend, network, and mutation operations require server-validated confirmation;
database constraints allow only one active run in each safety group; queued
runs may be cancelled; and results/failure codes remain visible after a page
reload. No endpoint accepts argv, module names, paths, or arbitrary code.

If a maintenance operation stays running after its worker dies, verify that
the worker has stopped and inspect any external effects. An operator with
maintenance authority can release the group with
`DELETE /api/admin/operations/:operation_id?confirm_worker_stopped=true`.
A live matching Oban job blocks recovery. After reconciliation the operation
records `failed` with `worker_outcome_unknown`.

**Rebuild rollups after an upgrade that adds a rollup counter.** The hourly
rollups behind Overview and Spend are written as requests settle, so a counter
added by a release starts at zero for every hour recorded before it. The
policy-refusal count is one: Overview's Requests tile separates requests the
gateway refused by a key's rate limit or budget ("12 refused by policy") from
the other requests that were not ok, but hours recorded before the upgrade
keep counting their refusals as "not ok" until the rollups are rebuilt. After
migrating and starting the new release, run **Rebuild rollups** from
Operations once (or `mix ixway.rollups.rebuild` from a source checkout). Until
then the live-data audit's rollup conservation checks report the missing
refusals.

Input is another. Overview, Spend and People state **Input** as total input
(uncached input plus cache reads plus cache writes), which the rollups record
in their own columns. Those columns are empty for every hour recorded before
the upgrade, and the pages show `—` for Input (and no cache-read share on
Overview's token tile) over any window that includes such an hour, rather
than a partial total. **Rebuild rollups** fills them from the request rows;
until then the conservation checks report how many requests sit in those
hours.

**Backfill tool-call digests after upgrading to a release that adds them.**
Tool calls record canonical digests of their input and result as they are
processed. Calls processed earlier have none, and `ixway.retry_streak` skips
a call without an input digest. Run **Backfill tool-call digests** from
Operations once (a dry run reports the count first). It fills digests from
content that is still retained; calls whose content is gone stay unknown.

**Re-derive stale rows after an upgrade that bumps the derive version.**
Derived columns keep the answer of the code that wrote them. Derive version 9
corrects cache truth's TTL clock: rows derived earlier measured the gap from
the predecessor's completion, so a long response followed by a late turn may
read `prefix_change` where the cache had expired (`ttl_expiry`). Run
**Re-derive requests** from Operations with scope `stale` (or
`mix ixway.reingest --stale` from a source checkout). It enqueues one
idempotent derive job per stale row on the derive queue; use `limit` to work
through a large ledger in slices and a dry run to see the count first.

**Rebuild a session's tool calls after a change to how calls are read.** Tool
calls are minted once, when a thread is first accreted, so a re-derive alone
does not re-read them. After an upgrade that reads more from existing traffic,
such as the calls inside Codex code-mode programs
([ADR-0285](adr/architecture-decisions.md#adr-0285)),
rebuild each session that matters from a source checkout:
`mix ixway.reingest --session <session-id> --reset-accretion`. Reset is
session-wide, and it needs that session's stored content, its block metadata
or a capture. A session whose content was never kept keeps the calls it had.

Developer and release workflows remain intentionally absent: benchmarks,
release versioning, migrations, source-fixture export, asset generation, and
filesystem-writing report commands belong to a checked-out source tree rather
than a running production instance.

## Multiple provider credentials

Quota shards are declared inside a backend. A credential can narrow itself to
a list of literal model IDs and can be drained by setting `enabled: false` and
reloading the registry during a deploy. Model patterns such as `claude-*` are
refused, on a backend and on a credential alike (ADR-0111): a pattern can be
routed against but never enumerated, so `/v1/models` and the router would
disagree. An empty or omitted credential `models` list serves every model the
backend serves. Preview an older topology with `mix ixway.models.expand`.
If a patterned backend resolves to no model IDs, `--write` refuses the entire
update. Restore discovery or name a literal model before trying again. An
empty backend allowlist can enable the full provider catalogue.

```elixir
%{
  id: "anthropic",
  dialect: :anthropic,
  base_url: "https://api.anthropic.com",
  models: ["claude-sonnet-4-5", "claude-haiku-4-5"],
  credentials: [
    %{id: "primary", auth: {:api_key, {:env, "ANTHROPIC_KEY_A"}}, weight: 3},
    %{id: "batch", auth: {:api_key, {:env, "ANTHROPIC_KEY_B"}}, weight: 1,
      models: ["claude-haiku-4-5"]},
    %{id: "old", auth: {:api_key, {:env, "ANTHROPIC_KEY_OLD"}}, weight: 1,
      enabled: false}
  ]
}
```

Selection is deterministic weighted round-robin among enabled credentials that
match the resolved model. Disabling affects new requests; an in-flight request
keeps its already-selected credential and drains normally.

## Threshold webhooks

Create an endpoint with `POST /api/admin/webhooks`:

```json
{"name":"finops","url":"https://alerts.example.internal/ixway","thresholds":[50,80,100],"secret_env":"IXWAY_FINOPS_WEBHOOK_SECRET"}
```

`secret_env` names an environment variable of your own; the variables Ixway
boots from (`SECRET_KEY_BASE`, `DATABASE_URL`, `IXWAY_ENCRYPTION_*` and the
like) are refused and never sign a delivery.

Budget, RPM, and TPM crossings use a durable outbox. Each event has one UUID,
sent as `Idempotency-Key`; receivers should persist and deduplicate it. When a
secret reference resolves, `X-Ixway-Signature` is `sha256=` plus the lowercase
HMAC-SHA256 of the exact request body, and `X-Ixway-Signature-V2` is
`t=<unix seconds>,sha256=<hex>`, the HMAC-SHA256 of `<t>.<body>` computed when
the attempt is sent. Verify V2 and refuse a `t` outside a few minutes of your
clock to reject a replayed capture; the original header stays for existing
receivers. A secret reference that does not resolve sends the delivery
unsigned and logs a warning naming the endpoint. Delivery retries are at least once, the
only honest network contract; the stable key makes processing effectively
exactly once.

On a standalone installation, open **Settings › Instance › Integrations** to
see the 25 most recent threshold deliveries. Refresh to see an updated attempt
count, the last failure category, or the time the receiver accepted the event.
While the delivery job is retained, the page also reports its queue, retry or
terminal state.
A missing acceptance timestamp means Ixway has no success receipt. A successful
HTTP response records acceptance by the receiver. Its downstream processing is
outside Ixway's observation.

An operator can send a synthetic test to one of the first 50 enabled receivers
in name order. The test sends `ixway.webhook.test`, a fresh event ID and a
synthetic flag using the configured signing method. Its receipt appears on the
open page. Each test makes one attempt, independently of actual thresholds,
usage and retries. Each operator can run three webhook tests in fifteen minutes.

The optional management workload sampler is enabled in deployment-owned config:

```elixir
config :ixway, Ixway.RuntimeMetrics,
  enabled: true,
  profile_id: "250m-1GiB-v1",
  cpu_budget_millis: 250,
  memory_budget_bytes: 1_073_741_824
```

Match these budgets to independently enforced task limits. The sampler needs
Linux cgroup CPU/memory counters and a successful bounded database probe. Its
fresh, boot-bound windows are available only through the authenticated management
API; unsupported or failed probes remain unavailable. See
[workload windows](management.md#workload-windows) for measurement semantics.
