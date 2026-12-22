# Instance

Instance holds what the deployment needs beneath the gateway. A limit here
applies to each node separately, not to the cluster. Defaults are the shipped
defaults, not an installation's values.

## Request limits {: #request-limits}
<!-- doc: summary="Request body size, the response copy kept for settlement, and the keepalive that holds a silent stream open." keys="gateway.max_body_bytes gateway.max_settlement_copy_bytes gateway.stream_keepalive_ms" keywords="body size 413 request too large keepalive sse proxy timeout cloudflare nginx 524 settlement copy limit" access="configure_gateway" -->

**Request size limit** (`gateway.max_body_bytes`) defaults to 32 MiB
(33,554,432 bytes). A larger body is refused with a 413 in the client's
dialect before anything is forwarded.

**Observation copy limit** (`gateway.max_settlement_copy_bytes`) defaults to
32 MiB. ixway keeps a copy of each response to settle it. Past the limit the
copy stops growing and `[:ixway, :egress, :copy_truncated]` fires. The client
still receives every byte.

**Stream keepalive interval** (`gateway.stream_keepalive_ms`) defaults to
20,000 ms; 0 turns it off. A proxy closes a silent connection,
often after 60 to 100 seconds, and a model can be silent that long before its
first token. After this much silence on a streamed response, ixway writes an
SSE comment, `: keepalive`, and repeats it each interval.

- The first comment commits the 200. Failover still runs after it, but a
  later failure arrives as the dialect's in-band error event.
- Comments are not stored and do not count as the first byte.
- Keep the interval below the shortest idle timeout in the path.
- A non-streamed request cannot be kept alive; the proxy's timeout is its
  limit.

The capture limit, `gateway.max_capture_bytes`, decides which bodies are
stored, so it is on [data and privacy](data-and-privacy.md).

## Overload admission {: #admission}
<!-- doc: summary="The per-node shed valve: refuse new requests with 529 before reading the body, by concurrency or observation backlog." keys="gateway.admission.max_in_flight gateway.admission.max_observe_pending" keywords="admission shed valve 529 retry-after concurrency in flight observation backlog overload infinity node saturated" access="configure_gateway" -->

Two limits refuse new chat requests with 529 and `Retry-After` before the body
is read. Running requests continue.

| Setting | Default | Trips when |
|---|---|---|
| Concurrent request limit (`gateway.admission.max_in_flight`) | 10,000 | This node has that many requests in the chat path. |
| Observation backlog limit (`gateway.admission.max_observe_pending`) | 20,000 | Settlements waiting to be written exceed this. |

Both accept `infinity`, which disables that signal.

The backlog trip sits below the observation queue's drop watermark (50,000) on
purpose: refusing new work beats losing the record of work already paid for.
When it trips, look at database health and job concurrency, not traffic.

## Drain on stop {: #drain}
<!-- doc: summary="What a stopping node does: readiness goes 503, queues pause, in-flight requests finish or end in band, then it stops." keys="" keywords="drain shutdown sigterm readyz draining rolling deploy terminationGracePeriodSeconds preStop IXWAY_DRAIN_TIMEOUT_MS cut" access="operate_instance" -->

On SIGTERM a node drains before it stops:

1. `/readyz` answers 503 `draining`; `/healthz` stays 200. Requests that still
   arrive are served.
2. The node's job queues pause.
3. It waits until no gateway request is in flight, or the deadline passes.
4. Their settlements are written, and the node stops.

Shortly before the deadline each remaining request is ended in band: a started stream gets the dialect's `overloaded_error`, and one
with nothing sent gets a retryable 503 or 529. Both settle with a ledger row
and count on `ixway_gateway_drain_cuts_total`.

:::standalone
The deadline is `IXWAY_DRAIN_TIMEOUT_MS`, default 25,000; 0 disables the wait.
The orchestrator's termination grace must cover any preStop sleep, the
deadline and about ten seconds. Probe readiness on `/readyz` and liveness on
`/healthz`. The deployment guide has a Kubernetes example.
:::

## Observation queue {: #observation-queue}
<!-- doc: summary="The settlement pipeline between the gateway and Postgres: degrade and drop watermarks, batching and storage writers." keys="observe.degrade_queue_envelopes observe.degrade_queue_bytes observe.max_queue_envelopes observe.max_queue_bytes observe.processor_concurrency observe.batch_size observe.batch_timeout_ms observe.write_concurrency" keywords="observation queue settlement envelope degrade drop watermark batch writer write concurrency postgres pool" access="operate_instance" -->

Each proxied request produces one settlement, queued in memory and written to
Postgres off the request path. The producer's internal queue has count and byte
watermarks and degrades before it drops. They do not bound the producer mailbox,
preparation, Writer storage work or durable derive debt. Request success does
not wait for a durable observation acknowledgement.

:::standalone
| Setting | Default | Effect |
|---|---|---|
| `observe.degrade_queue_envelopes` | 10,000 | Above this many queued, new settlements lose request bodies and chunk timings. Billing survives and the row is marked `request_body_shed`; blocks and capture do not. |
| `observe.degrade_queue_bytes` | 256 MiB | The same, by bytes. |
| `observe.max_queue_envelopes` | 50,000 | Above this, a new settlement is dropped and counted. |
| `observe.max_queue_bytes` | 1 GiB | The same, by bytes. |
| `observe.processor_concurrency` | half the schedulers, at least 1 | Preparation processors. After restart. |
| `observe.batch_size` | 20 | Settlements written together. After restart. |
| `observe.batch_timeout_ms` | 200 | Longest wait to fill a batch. After restart. |
| `observe.write_concurrency` | 4 | Connections a batch's blocks and captures are stored across. Read per batch. |

Any `envelope_dropped` with reason `queue_full` is lost billing data; treat it
as an incident.

A saved `observe.write_concurrency` does not resize the Postgres pool; raise
`POOL_SIZE` with it. Compression of stored captures,
`observe.capture_compression`, is on [data and privacy](data-and-privacy.md).
:::

## Background jobs {: #background-jobs}
<!-- doc: summary="Oban queue concurrency per node: what each queue runs, the shipped limits, and how a change reaches running nodes." keys="jobs.default_concurrency jobs.derive_concurrency jobs.extract_concurrency jobs.intel_concurrency jobs.inference_batch_concurrency" keywords="oban jobs queue concurrency workers derive extract intel inference batch default pool_size backlog" access="operate_instance" -->

Background work runs as Oban jobs in Postgres. Each setting is how many jobs
one queue runs at once on each node. A saved change rescales the queue on
every node that runs it, without a restart; a node that does not run a queue
does not start it.

:::standalone
| Setting | Queue runs | Default |
|---|---|---|
| `jobs.default_concurrency` | Maintenance, including operations | 10 |
| `jobs.derive_concurrency` | Deriving each settled request | 20 in production, 10 in development |
| `jobs.extract_concurrency` | Labeling calls | 1 |
| `jobs.intel_concurrency` | Local fingerprinting | 2 |
| `jobs.inference_batch_concurrency` | Durable batch jobs | 2 |

- **Derive** is one job per settled request. Raise it when the backlog grows
  under sustained traffic.
- **Extract** is one slot on purpose, the pacing local engines want. More can
  mean more provider spend. The queue starts paused when no labeling backend
  is named; saving `extract.backend` resumes or pauses it at runtime. The
  environment may override that setting. See [intelligence](intelligence.md).
- **Intel** has two slots so local model serving can form a batch.
- **Inference batch** changes do not interrupt running calls.


Every running job can hold a Postgres connection. Production's default
`POOL_SIZE` is the queue limits, plus write concurrency and two, plus ten,
computed from the environment at boot. A limit saved in the store does not
resize it, so raise `POOL_SIZE` too. An undersized pool shows as observation
falling behind, not as a job error.
:::

## Egress pools {: #egress-pools}
<!-- doc: summary="Upstream connection capacity: streams per origin equal pool size times count, and a full pool answers 529 without cooling a backend." keys="egress.pool_size egress.pool_count egress.pool_timeout_ms" keywords="egress pool finch connections per origin streams pool saturated 529 checkout timeout translation pool http1 file descriptors" access="operate_instance" -->

A stream holds one HTTP/1 upstream connection for its whole generation, so
concurrent streams to one origin equal pool size times pool count.

:::standalone
| Setting | Default | Applies |
|---|---|---|
| `egress.pool_size` | 800 connections | after restart |
| `egress.pool_count` | 1 pool per origin | after restart |
| `egress.pool_timeout_ms` | 1,000 ms checkout | immediately |

These pools carry passthrough traffic. Translated traffic uses ReqLLM's pool,
128 × 1 with a 2-second checkout, set only by `IXWAY_TRANSLATION_POOL_SIZE`
and `_COUNT` at boot.

Prefer one large pool to several small ones: a request picks a pool at random
and pools never rebalance. Connections open lazily, so a high ceiling costs
nothing until used.

The Claude subscription relay uses a separate pool for `api.anthropic.com`,
with `egress.pool_size × egress.pool_count` total connections and the same
checkout timeout. A complete response can return its connection to that pool
for another subscription request.

A full pool answers 529 with `Retry-After` within the checkout timeout and
never cools the backend, which is healthy. Each stream also holds two file
descriptors; raise the open-file limit with the pool.
:::

## Live feed {: #tail}
<!-- doc: summary="How the dashboard's live request feed is coalesced: one update per interval, with a bounded buffer." keys="tail.flush_ms tail.max_events" keywords="tail live feed dashboard coalesce flush events buffer websocket liveview" access="operate_instance" -->

Live request views do not redraw per request. Each node buffers events and
publishes one update per interval to its own viewers.

:::standalone
`tail.flush_ms` defaults to 250 ms between updates. `tail.max_events`
defaults to 2,000 events per interval; beyond it events are left out of the
feed and the update reports how many. The ledger is unaffected. Both apply
live.
:::

## Metrics {: #metrics}
<!-- doc: summary="The /metrics endpoint, its scrape credential, the series cap, and optional OTLP metrics push." keys="metrics.enabled metrics.max_series metrics.scrape_token_secret metrics.otlp_endpoint metrics.otlp_service_name metrics.otlp_interval_ms metrics.otlp_timeout_ms metrics.otlp_bearer_secret" keywords="metrics prometheus openmetrics scrape token bearer otlp collector push series cardinality cap reverse proxy" access="operate_instance" -->

`/metrics` serves Prometheus text or OpenMetrics, by `Accept`. A scrape reads
in-memory counters and never Postgres. Counters are per node; sum them. Metric
names are a compatibility surface: renaming one breaks dashboards.

:::standalone
| Setting | Default | Effect |
|---|---|---|
| `metrics.enabled` | on; off in the container image | Off removes the endpoint. The image sets `IXWAY_METRICS_ENABLED=false`, which overrides this setting; set it to `true` in the environment to turn it on. |
| `metrics.scrape_token_secret` | unset | Vault reference to the scrape bearer token. |
| `metrics.max_series` | 5,000 | Label sets past this are dropped and counted in `ixway_metrics_dropped_series_total`. |
| `metrics.otlp_endpoint` | unset, push off | OTLP/HTTP collector for the same metrics. |
| `metrics.otlp_service_name` | `ixway` | Service name on pushed metrics. |
| `metrics.otlp_interval_ms` | 15,000 | Time between pushes. |
| `metrics.otlp_timeout_ms` | 10,000 | Longest wait for the collector. |
| `metrics.otlp_bearer_secret` | unset | Vault reference to the collector's bearer token. |

Without a scrape token only loopback and private-range peers are answered;
others get 404. Behind a reverse proxy every peer is the proxy, so set a
token. A wrong token gets 401. `IXWAY_METRICS_SCRAPE_TOKEN` wins over the
vault reference.

OTLP push carries metrics only. In production the endpoint's default also
reads `OTEL_EXPORTER_OTLP_ENDPOINT`. A set `metrics.otlp_bearer_secret`
replaces an authorization header configured at boot. It must name a vault
entry stored for the **trace export** purpose; an entry of another purpose is
refused when saved and sends nothing when read. A bearer token is sent only
over https or to this machine: saving an `http://` endpoint on another host
while a token is set is refused, and a push that would carry one is skipped.
Redirects are not followed.
:::

## Execution telemetry {: #execution}
<!-- doc: summary="Application trace ingest bounds, and the optional secondary export of structural spans to an OTLP collector." keys="execution.export_endpoint execution.export_bearer_secret execution.max_queue_batches execution.max_queue_bytes execution.admission_timeout_ms execution.persist_timeout_ms execution.processor_concurrency execution.batch_size" keywords="execution telemetry traces otlp spans ingest export collector queue admission persist timeout" access="operate_instance" -->

Applications send OTLP traces to ixway, which stores them as the
authoritative record. These settings bound that ingest and add an optional
copy elsewhere.

:::standalone
A batch is admitted to a bounded queue, and the sender waits until it is
stored. Per-project size and rate limits are checked first.

| Setting | Default | Effect |
|---|---|---|
| `execution.max_queue_batches` | 1,000 | Pending batches before new ones are refused as `queue_full`. |
| `execution.max_queue_bytes` | 64 MiB | The same, by bytes. |
| `execution.admission_timeout_ms` | 1,000 | Longest wait to admit a batch. |
| `execution.persist_timeout_ms` | 10,000 | Longest wait for storage before the sender is told it timed out. |
| `execution.processor_concurrency` | 2 | Ingest processors. After restart. |
| `execution.batch_size` | 20 | Records written together. After restart. |

`execution.export_endpoint` (unset by default) names a collector's base
OTLP/HTTP address. Each new structural span schedules an idempotent export to
`/v1/traces`, without content-bearing attributes. A failed export retries on
its own and never blocks ingest or proxying. `execution.export_bearer_secret`
is a vault reference to the collector's token; when set it replaces
`IXWAY_TRACE_EXPORT_BEARER_TOKEN`. It must name a **trace export** entry, and
the same https-or-local rule (for stored credentials) and no-redirect rule as the metrics push apply.
:::

## Mail {: #mail}
<!-- doc: summary="How sign-in links and account mail are delivered: the provider, the sender address, the domain and the provider credential." keys="mailer.adapter mailer.from mailer.domain mailer.api_key_secret" keywords="mail email sign-in link magic link resend brevo postmark sendgrid mailgun log sender from domain smtp" access="operate_instance" -->

Sign-in links and account notifications go by email. A change applies to the
next delivery.

**Sender address** (`mailer.from`) is a bare address or `Name <address>`,
verified with the provider. It defaults to the sender configured at boot, else
`Ixway <ixway@localhost>`.

:::standalone
**Email provider** (`mailer.adapter`) defaults to the adapter configured at
boot: `log` unless `MAILER_ADAPTER` names another.

- `log` keeps account email in the private operator mailbox for five minutes.
  A deployment operator can retrieve it once on the node that handled the request.
- `resend`, `brevo`, `postmark`, `sendgrid` and `mailgun` use that provider's
  HTTP API. There is no SMTP.
- `local` and `test` are for development and tests.

**Email domain** (`mailer.domain`) is read only by `mailgun`, which requires
it. **Email provider credential** (`mailer.api_key_secret`) is a vault
reference; `MAILER_API_KEY`, when set, wins over it.

After saving an external provider, an operator can use **Send test email** on
Instance › Integrations. Ixway sends a message without a sign-in link to the
operator's own verified address. The page reports whether the provider accepted
or rejected it. Check the inbox to confirm arrival. Operators can run three
mail tests in fifteen minutes. Changing a mail setting clears the displayed
result.

To read private mailbox mail, substitute the recipient’s address and run this
on the serving node. The command prints and removes that message.

```sh
docker compose exec ixway /opt/ixway/bin/ixway rpc \
  'Ixway.Release.take_local_mail("owner@example.com") |> IO.inspect()'
```
:::

## Operations {: #operations}
<!-- doc: summary="The maintenance jobs on Instance › Operations: what each does, its risk, and when to run it." keys="" keywords="operations maintenance backfill reingest audit verify chain pricing seed probe capabilities latency eval rollups rebuild extract fingerprints" access="operate_instance" -->

Operations are allowlisted maintenance jobs with typed inputs. One run per
safety group is active at a time, on the default queue, without retry. Those
that spend, change data or reach the network ask for confirmation. A queued
run can be cancelled; results persist.

| Operation | Risk | Does | Run it |
|---|---|---|---|
| Extract insights | spend | Queues labels for eligible turns and tool calls, or session summaries. | To cover history after enabling or widening labeling. |
| Backfill fingerprints | background | Queues missing fingerprints; can re-cluster after. | After enabling local intelligence or changing its model. |
| Re-derive requests | mutation | Queues derivation for `undelivered`, `stale`, `since` a time, one `session` or one `request`. No thread rewalk. | `stale` after an upgrade; `session` or `request` to repair one. |
| Audit recorded traffic | read | Checks observation, billing, compression and execution invariants on stored rows. | After an upgrade, and when numbers look wrong. |
| Verify ledger chain | read | Verifies the tamper-evident request chains. | To show the ledger is unaltered, such as after a restore. |
| Refresh provider pricing | mutation | Applies catalogue price changes, retires unsupported prices, reloads flat rates. Has a dry run. | After adding or changing a provider. |
| Probe local capabilities | network | Asks local engines which models they serve and what each supports. | After pulling or removing local models. |
| Evaluate latency models | background | Trains held-out latency candidates; activates only strict winners. | After new traffic has settled. |
| Evaluate local intelligence | read | Runs the held-out classification report. | Before relying on local classification. |
| Rebuild rollups | mutation | Re-derives hourly ledger and spend rollups from request rows. | Once after an upgrade that adds a rollup counter or column; until then Input reads `—` over hours recorded earlier. |

The probe reaches Ollama backends only today (see
[providers and models](providers-and-models.md)). Re-derive work runs on the
derive queue. On a managed install a customer may run only the audit and the
chain check.

## Topology import and export {: #topology}
<!-- doc: summary="The gateway topology document: where it is stored, how a whole document is exported, imported or discarded, and how saves publish." keys="gateway.topology" keywords="topology document json import export backends aliases intents catalog defaults declared capabilities policies holdout baseline revision stale_revision config files bootstrap" access="configure_gateway" -->

`gateway.topology` is one JSON document with the fields `backends`,
`aliases`, `intents`, `catalog_defaults`, `declared_capabilities`,
`intent_mappings`, `policies`, `default_policy`, `holdout` and `baseline`. An
unknown field is refused. Providers, models, routing profiles, routing policy
and the savings baseline all live in it; the editors on
[providers and models](providers-and-models.md) and
[routing profiles](routing-profiles.md) write to it.

The document is validated whole before it is published, so a request sees the
old topology or the new one, never half an edit. A save reaches every node.

**Export and import.** Instance › Topology & Activity shows the document as
JSON; saving an edited copy replaces it entirely. Through the admin API,
`GET /api/admin/settings` returns it with its `revision`, and
`PUT /api/admin/settings/gateway.topology` takes `value` with that revision.
A missing or stale revision is refused with `stale_revision` (409), so two
editors cannot overwrite each other. Credentials are stored only as vault or
environment variable names.

Catalogue warnings do not block a save. After adding or changing providers,
run Refresh provider pricing under [Operations](#operations). History keeps
each save with its author, with Restore.

:::standalone
**Config files are a bootstrap.** The default is empty, which means "use
`config :ixway, Ixway.Gateway`". The first save copies that into the store and
takes over; the files are not read again, even after a restart. Discard saved
topology returns to the files, discarding every saved provider, model,
profile and baseline but keeping stored credentials and ChatGPT accounts.
:::

**On a managed install** the document is the customer's, field by field. Backends of a shipped provider type, routing profiles, aliases,
catalogue defaults, capability declarations, model cards, policies, the
holdout and the savings baseline are customer-owned. These stay the host's:

- a strategy module the build does not ship, and a strategy's `client`
  option, which names a module;
- host credentials: an `env` reference or `auth: provider`. A customer
  credential is a stored secret;
- a backend's `telemetry`, `resource_group` and `replica_group`;
- a `base_url`, or a URL in `provider_options`, that fails the
  [egress check](providers-and-models.md#managed).

A field that still holds the host's own value passes, so a document that
keeps a backend the host seeded saves. Any other save carrying a host value
is refused whole, naming each field; that holds for the JSON editor, the
admin API and every editor that writes the document. A topology import
applies only the customer-owned fields: it puts back the host's value or
drops the field, drops a backend of an unshipped type with its targets, and
reports each refusal. A stored document that fails the
check, such as one saved before the install was managed, is ignored in
favour of the host's.

## Environment variables and precedence {: #environment}
<!-- doc: summary="Which layer wins for an Instance setting, which settings need a restart, and the variables that have no setting." keys="" keywords="environment variable env precedence override restart environment locked invalid POOL_SIZE IXWAY_DRAIN_TIMEOUT_MS translation pool PORT IXWAY_PUBLIC_URL PHX_HOST public origin https links" access="operate_instance" -->

A setting resolves from the environment, then the store, then its default
(see [how ixway is configured](how-ixway-is-configured.md)):

- A setting whose variable is set cannot be saved; the write is refused as
  environment-locked.
- A variable the setting cannot read is ignored, the layer below applies, and
  the setting is flagged invalid with the reason.
- "Applies after restart" settings are read when their process starts: the
  observation and execution processors and batch sizes, and the egress pool
  size and count.

Each setting's variable is on the [settings reference](settings-reference.md).

:::standalone
These deployment inputs have no setting, besides the credential variables
named under [Metrics](#metrics), [Execution telemetry](#execution) and
[Mail](#mail):

| Variable | Default | Effect |
|---|---|---|
| `IXWAY_DRAIN_TIMEOUT_MS` | 25,000 | Drain deadline; 0 disables the wait. |
| `IXWAY_TRANSLATION_POOL_SIZE`, `_COUNT` | 128, 1 | Translated-traffic pool. |
| `POOL_SIZE` | computed | Postgres connections per node. |
| `IXWAY_MIN_FDS` | 8,192 | The release warns at start below this open-file limit. |
| `PORT` | 4000 | Listen port. |
| `IXWAY_PUBLIC_URL` | `https://PHX_HOST` | Origin (scheme, host, port) in generated links, such as sign-in links. Use HTTPS except on loopback; any other plain-HTTP origin draws a boot warning. |

Database, distribution, release material and the encryption root also stay
outside the store.
:::

## What a managed host owns {: #managed-host}
<!-- doc: summary="On a managed install, which Instance settings a customer sees locked and which are absent." keys="" keywords="managed hosted host owned locked hidden shown managed by your host customer deployment" access="operate_instance" -->

On a managed install every setting on this page belongs to the host, and stored overrides are ignored. Each host-owned setting declares
what a customer sees:

- **Shown, locked** as "managed by your host": the request size, capture and
  keepalive limits, both admission limits, and the sender address.
- **Absent**: the observation copy limit, the observation queue, jobs, egress
  pools, the live feed, metrics, execution export, and the mail provider,
  domain and credential. Settings search does not find them, and the
  [settings reference](settings-reference.md) omits them.

The same split runs through every area: retention, query and Ask caps,
labeling, routing and tuning settings elsewhere are shown or absent the same
way. A setting added without a decision is absent, and a test fails until it
gets one.

## Expert {: #expert}
<!-- doc: summary="On a standalone install, the deployment tuning a managed host would own sits under Expert on each Instance tab." keys="" keywords="expert deployment tuning queues pools batching job concurrency advanced standalone hidden" access="operate_instance" -->

On a standalone install, each Instance tab puts its deployment tuning under
**Expert: Deployment Tuning**: the settings a managed host would hide, such
as the observation queue, jobs, egress pools, the live feed, the observation
copy limit, and the metrics, execution export and mail provider settings.
The limits a hosted customer would see stay on the tab itself. Nothing else
changes: the rows save and lock as they always have. On a managed install
Expert is absent, with the settings it holds.
