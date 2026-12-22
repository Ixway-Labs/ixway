# Application execution observability

The application execution plane joins application-reported work to ixway's authoritative gateway
ledger. Instrumentation is optional: clients that only proxy model traffic keep
the complete request, session, cost, routing, and waste experience they had
before this plane existed.

## 1. Create the project boundary

The migration creates a `default` project and binds existing virtual keys to
it. Create explicit projects through the authenticated admin API when retention
or ingest policy differs:

```console
curl -sS https://ixway.example/api/admin/projects \
  -H "authorization: Bearer $IXWAY_ADMIN_TOKEN" \
  -H 'content-type: application/json' \
  -d '{
    "slug":"support",
    "name":"Support agents",
    "content_tier":"metadata_only",
    "detail_sample_rate":1.0,
    "content_sample_rate":0.0,
    "tail_keep_errors":true,
    "tail_keep_slow_ms":5000,
    "max_batch_bytes":2097152,
    "max_spans_per_batch":1000,
    "max_attribute_bytes":65536,
    "spans_per_second":5000
  }'
```

The supported content tiers are `persistent`, `time_boxed` (also set
`content_days`), `ephemeral`, and `metadata_only`. Metadata-only is the default.
Content-bearing GenAI/OpenInference attributes are removed before the span row
is written; bounded byte counts and SHA-256 fingerprints remain so immutable
redelivery and data quality stay observable. Obvious secret-key attributes are
dropped entirely. Ephemeral content is not persisted. The daily retention sweep
deletes expired time-boxed content while preserving the structural span.

Sampling is subordinate to that tier. `detail_sample_rate` deterministically
selects traces for non-core structural attributes; identity, topology, timing,
status, links, adapter fields, and gateway correlation are always kept.
`content_sample_rate` independently selects content-bearing attributes only for
`persistent` and `time_boxed` projects. Error or slow-tail rules promote all
spans for one trace that arrive in the same OTLP batch to detail retention, but
do not override the content rate. ixway does not buffer an unbounded trace to
recover earlier batches, so configure the application processor or collector
to export completed traces together when whole-trace tail fidelity is required.

Change the volume policy without rotating credentials. First read
`GET /api/admin/projects` and use the selected project's current `revision`
(1 in this example); a missing or stale revision returns 409:

```console
curl -sS -X PATCH https://ixway.example/api/admin/projects/PROJECT_UUID \
  -H "authorization: Bearer $IXWAY_ADMIN_TOKEN" \
  -H 'content-type: application/json' \
  -d '{
    "revision":1,
    "detail_sample_rate":0.25,
    "content_sample_rate":0.05,
    "tail_keep_errors":true,
    "tail_keep_slow_ms":5000
  }'
```

Rates are in the closed interval `0..1`; the slow threshold is a positive
millisecond count or `null`.

Authorized operators can create, list, and revoke project telemetry
credentials from the **Telemetry credentials** panel on `/applications`;
the page and commands retain their current access checks. The
minted token is shown once; after it is dismissed, only the hashed credential
row remains.

The equivalent admin API creates a telemetry credential separately from the
model key:

```console
curl -sS https://ixway.example/api/admin/projects/PROJECT_UUID/telemetry-credentials \
  -H "authorization: Bearer $IXWAY_ADMIN_TOKEN" \
  -H 'content-type: application/json' \
  -d '{"name":"production-collector","scopes":["traces","annotations"]}'
```

The `ixt_...` token is returned once. It cannot proxy model traffic or mutate
gateway configuration. List and revoke it with `GET` and `DELETE` at
`/api/admin/projects/PROJECT_UUID/telemetry-credentials[/CREDENTIAL_UUID]`.
A model key can set `project_id` at creation so its ledger rows share the same
isolation boundary.

## 2. Send standard OTLP traces

`POST /v1/traces` accepts OTLP `ExportTraceServiceRequest` in
`application/x-protobuf` or proto-JSON `application/json`. `gzip` and `identity`
content encodings are accepted. Authentication is either `Authorization:
Bearer ixt_...` or `x-ixway-telemetry-key`.

An OpenTelemetry Collector exporter needs only the standard base endpoint:

```yaml
exporters:
  otlphttp/ixway:
    endpoint: https://ixway.example
    headers:
      authorization: Bearer ${env:IXWAY_TELEMETRY_TOKEN}
    compression: gzip

service:
  pipelines:
    traces:
      receivers: [otlp]
      exporters: [otlphttp/ixway]
```

The receiver derives the project only from the credential. It returns standard
OTLP partial-success bodies for malformed spans, `413` for project byte/span
limits, `429` for the per-project rate limit, and retryable `503` when the
bounded lane is full, unavailable, times out, or cannot durably persist the
batch. Its single-concurrency database batcher and admission queue are separate
from the privileged gateway ledger writer.

Resource attributes should carry `service.name`, and normally
`service.namespace`, `service.version`, and
`deployment.environment.name`. ixway accepts OpenTelemetry GenAI and
OpenInference span-kind attributes at the boundary while storing its own stable
kind vocabulary. Trace/span identity, timing, status, schema URL, links, scope,
bounded structural attributes, and at most 128 bounded span events are durable.
Malformed or overflow events increment the span's dropped-event count. Events
share the span's project isolation, sampling, secret removal, attribute byte
bound, content tier, idempotent redelivery, and conflict semantics. Time-boxed
event content is purged independently while its structural name, timestamp,
safe attributes, and dropped-attribute count remain. Duplicate identity with
the same canonical payload is ignored; materially different spans or events at
that identity are ingest conflicts.

### Claude Code traces

Claude Code exports nothing until `CLAUDE_CODE_ENABLE_TELEMETRY` is set, and its
spans are a beta that also needs `CLAUDE_CODE_ENHANCED_TELEMETRY_BETA` and
`OTEL_TRACES_EXPORTER`. For an `anthropic` bundle the harness wizard prints an
`env` block (`claude_code_telemetry`) for the user settings file,
`~/.claude/settings.json`:

```json
{
  "env": {
    "CLAUDE_CODE_ENABLE_TELEMETRY": "1",
    "CLAUDE_CODE_ENHANCED_TELEMETRY_BETA": "1",
    "CLAUDE_CODE_PROPAGATE_TRACEPARENT": "1",
    "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT": "https://ixway.example/v1/traces",
    "OTEL_EXPORTER_OTLP_TRACES_HEADERS": "x-ixway-telemetry-key=ixt_...",
    "OTEL_EXPORTER_OTLP_TRACES_PROTOCOL": "http/protobuf",
    "OTEL_TRACES_EXPORTER": "otlp"
  }
}
```

Merge it into the existing `env` object. Claude Code ignores OTel exporter
variables in a repository's `.claude/settings.json` and
`.claude/settings.local.json`. Only traces are exported. The credential and
protocol are set per signal, so a metrics or logs collector the user already
has never receives the telemetry credential. `CLAUDE_CODE_PROPAGATE_TRACEPARENT`
makes Claude Code send `traceparent` through a custom `ANTHROPIC_BASE_URL`.
Ixway joins each `claude_code.llm_request` span to its gateway row from that
header, then strips it before the provider.

The spans are stored as generic execution spans: `claude_code.interaction`,
`claude_code.llm_request`, `claude_code.tool` and its `blocked_on_user` and
`execution` children. Prompt text, tool input and tool content are redacted by
Claude Code unless the user sets its `OTEL_LOG_*` switches. The spans still
carry Claude Code's session id and anonymous `user.id`, and for a signed-in
user also its account attributes. Ixway does not interpret these spans or keep
Claude Code's log events or metrics yet. The options are in the design note
`docs/design/claude-code-telemetry.md`.

### Codex tool outcomes over OTLP logs

Codex CLI ignores the `OTEL_EXPORTER_OTLP_*` variables. It reads its own
`[otel]` table in `~/.codex/config.toml`, and the harness wizard generates one
next to the shell snippet (`codex_telemetry`):

```toml
[otel]
log_user_prompt = false
exporter = { otlp-http = { endpoint = "https://ixway.example/v1/logs", protocol = "binary", headers = { "x-ixway-telemetry-key" = "ixt_..." } } }
trace_exporter = { otlp-http = { endpoint = "https://ixway.example/v1/traces", protocol = "binary", headers = { "x-ixway-telemetry-key" = "ixt_..." } } }
```

`POST /v1/logs` takes the same credential (the `traces` scope), encodings,
byte, record-count and per-second limits, and partial-success responses as
`/v1/traces`. It keeps only the outcome of each `codex.tool_result` event: the
tool name, call id, trace and span ids, conversation id, `success`, duration,
truncation, the exit code parsed from the output, and a digest of the
arguments. For an MCP call it also keeps the server's name and its transport
origin: `stdio`, or the configured URL rebuilt from scheme, host and port. Argument text, output, `user.email` and `user.account_id` are dropped
at the boundary and never stored or logged. Every other event is counted and
dropped.

Codex's code mode sends a single `exec` call whose JavaScript program makes the
real tool calls. Spans place each reported call under the `exec` call that made
it. From Codex 0.169 a program's calls run under a `code_mode.grpc.callback`
span that starts a new trace; placement follows its `execution.id` to the
program's `code_mode.grpc.execute` span. Ixway then marks the matching nested call failed or succeeded
([ADR-0286](adr/architecture-decisions.md#adr-0286)). Without
the logs, a program that prints only a command's output leaves that command's
outcome unknown. Codex reports a command that exited non-zero as
`success: true`, so the exit code decides. A refused MCP call is
`success: false`.

A direct call is one Codex made outside a code-mode program. For these,
whatever the wire says about the outcome is used first. The report fills the
outcome only when the wire does not state one. The call detail shows what
Codex reported (exit code, duration, truncation) and marks the call when the
report and the wire disagree.

## 3. Use a framework adapter

The owned contract keeps framework spelling out of queries. Every stored span
records the detected adapter and its convention version, while normalized
workflow, node, branch, retry, experiment, cohort, and conversation fields feed
the same maps and comparisons.

### First-party Elixir client

The standalone [`ixway_client`](https://github.com/Ixway-Labs/ixway/blob/main/sdk/elixir/README.md) Mix package is the
first-party BEAM client. It keeps the application's existing model transport
and OpenTelemetry SDK, while adding ixway's stable span attributes, W3C model
call propagation, gateway request-ID correlation, typed intent construction,
routing-disclosure parsing, and bounded annotation delivery:

```elixir
alias Ixway.Client.{Disclosure, Observe}

intent = Ixway.Client.intent!(capability: :frontier, latency: :interactive)

Observe.with_span(:model, "draft-answer", fn ->
  headers =
    intent.headers
    |> Map.merge(Observe.model_headers("support-orchestrator",
      environment: "production",
      conversation_id: "ticket-4242"
    ))

  {:ok, response} =
    Req.post("https://ixway.example/v1/chat/completions",
      headers: Map.put(headers, "authorization", "Bearer #{model_key}"),
      json: %{"model" => intent.model, "messages" => messages}
    )

  :ok = Observe.record_gateway_response(response)
  {:ok, disclosure} = Disclosure.parse(response)
  disclosure
end)
```

The package's OpenTelemetry dependency is API-only. Configure the standard SDK
and OTLP/HTTP exporter in the application, and call `Observe.flush/0` plus
`Ixway.Client.Annotations.flush/2` before a short-lived process exits.

### OpenAI Agents

The source processors in [`sdk/python/ixway_openai_agents.py`](https://github.com/Ixway-Labs/ixway/blob/main/sdk/python/ixway_openai_agents.py)
and [`sdk/typescript/ixway-openai-agents.ts`](https://github.com/Ixway-Labs/ixway/blob/main/sdk/typescript/ixway-openai-agents.ts)
implement the Agents SDK's native tracing-processor interface. Adding one does
not replace the SDK's default OpenAI processor:

```python
from ixway_openai_agents import install_openai_agents_processor

processor = install_openai_agents_processor(
    endpoint="https://ixway.example",
    credential=telemetry_token,
    service_name="support-orchestrator",
    service_version="2026.08.23",
    environment="production",
)

# Before a short-lived process exits:
processor.force_flush()
```

The TypeScript equivalent is `installOpenAIAgentsProcessor(options)` followed
by `await processor.forceFlush()`. Both omit prompt, response, handoff payload,
and tool input/output fields by default. `include_content`/`includeContent` is
an explicit application-side choice and never bypasses the project tier or
content sampling rate.

### LangChain and LangGraph

Use LangSmith's OpenTelemetry mode and a standard OTLP/HTTP exporter directed
at ixway. Set `service.name`, `service.version`, and the deployment environment
as resource attributes; put stable workflow version, experiment, cohort,
branch, and retry assertions under the documented `langsmith.metadata.*`
namespace. `langsmith.span.kind`, `langsmith.trace.name`,
`langsmith.metadata.langgraph_node`, and the trace session ID normalize
automatically. A collector fan-out is preferable
when the same spans must also reach LangSmith.

### OpenInference

Send standard OpenInference spans through OTLP. Span kinds, sessions, workflow
and node definitions normalize into the owned contract. Flattened span- and
trace-scoped `annotations.*` or `evaluations.*` become append-only feedback
when the annotator kind is `HUMAN`, `CODE`, or `LLM`; the source remains human,
deterministic, or model-judge respectively. A post-hoc `EVALUATOR` carrier must
have exactly one span link, which becomes the target. Ambiguous or
session-scoped feedback remains structural provenance rather than being
silently assigned to the wrong run. Evaluation explanations/metadata and
text/JSON inline outcomes are content: metadata-only or unsampled projects do
not persist them. Numeric/boolean outcome facts and evaluation score/label
remain structural.

Committed source-specific fixtures under
`test/support/fixtures/execution/adapters/` prove that the three adapter inputs
normalize to the same owned workflow and explicit outcome semantics.

### Lemieux: three deliberately separate modes

Pointing Lemieux at ixway's model API never enables OTLP. The model route and
execution exporter are independent even when both terminate at the same ixway
release.

#### Gateway-only `lmx` TUI

Configure `lmx` with the ixway model base URL and an `ixk_` model credential.
It may send ordinary `x-ixway-application`, session, and conversation headers
for gateway-ledger analysis. Do **not** attach `Lemieux.OpenTelemetry`, install
an exporter, mint an `ixt_` credential, or synthesize `traceparent` merely
because the base URL is ixway. Requests, sessions, selected and resolved
models, providers/backends, tokens, cost, latency, cache behavior, routing,
failures, retries, and model-visible tool-call shapes remain available in the
gateway experience. Missing OTLP is normal, not an incomplete integration.

#### Instrumented application embedding Lemieux

The host application installs and configures its OpenTelemetry SDK, tracer
provider, processor, resource, sampling policy, ixway OTLP exporter, and
`ixt_` credential, then explicitly attaches Lemieux to that existing provider:

```elixir
:ok =
  Lemieux.OpenTelemetry.attach("my-app-lemieux-otel",
    agent_spans: :all,
    req_llm: true
  )

provider =
  Lemieux.Providers.ReqLLM.new(
    base_url: ixway_model_api_base,
    api_key: ixway_model_key,
    propagate_trace_context: true
  )
```

Use `agent_spans: :all` when Lemieux owns the root agent. If the host already
owns that root, use `agent_spans: :subagents` or `:none` with
`require_parent: true`. Set `req_llm: true` only when the host has not already
installed ReqLLM instrumentation. Enable `propagate_trace_context: true` only
for a trusted ixway model endpoint; it propagates an actually active context
and neither creates a context nor configures an exporter.

#### Orchestrator-hosted Lemieux

An orchestrator that hosts Lemieux owns its SDK/exporter, workflow and step
spans, retries, and outer agent. Attach Lemieux once from that host with:

```elixir
:ok =
  Lemieux.OpenTelemetry.attach({MyOrchestrator.Ixway.Telemetry, :lemieux},
    agent_spans: :subagents,
    require_parent: true,
    req_llm: false
  )
```

Person-owned interactive orchestrator sessions stay gateway-only because no
autonomous parent exists. Workflows and automations export Lemieux turns,
tools, admission waits, delegated agents, and compaction beneath the
orchestrator's parent span. The orchestrator must not separately convert
Lemieux tool events or attach a second ReqLLM bridge: those would duplicate tool or model spans.

In every mode, the `ixk_` model credential and `ixt_` telemetry credential are
separate authorities. Gateway routing does not imply OTLP; OTLP does not route
models. The gateway ledger is the only cost/routing authority, while
application spans add execution structure.

## 4. Correlate model calls

Propagate the active W3C `traceparent` into each model request through ixway and
add only the bounded assertions you have:

```text
x-ixway-application: support-orchestrator
x-ixway-environment: production
x-ixway-release: 2026.08.22
x-ixway-workflow: answer-ticket
x-ixway-workflow-version: 3
x-ixway-conversation-id: ticket-4242
```

Every gateway-owned response returns `x-ixway-request-id`. Attach that UUID as
`ixway.request.id` on the logical model/HTTP span. Exact request ID wins;
project + trace ID + caller span ID is the arrival-order-safe fallback. One
logical span can own several real gateway rows when retries spent several
times. Tokens, cost, routes, cache behavior, and gateway timing always come
from those ledger rows—SDK estimates never replace them.

Incoming `traceparent` and `tracestate` are captured but stripped before an
external provider by default. A backend inside the operator's trace trust
domain must opt in explicitly:

```elixir
%{
  id: "trusted-internal-model",
  # ...
  trace_context: :preserve
}
```

Malformed context degrades to an uncorrelated request and is recorded in
capture provenance; it never fails proxy traffic.

## 5. Report delayed facts

The same credential's `annotations` scope can write append-only facts:

```console
curl -sS https://ixway.example/api/telemetry/outcomes \
  -H "authorization: Bearer $IXWAY_TELEMETRY_TOKEN" \
  -H 'content-type: application/json' \
  -d '{
    "trace_id":"11111111111111111111111111111111",
    "name":"ticket_resolved",
    "value":true,
    "eligible":true,
    "source_kind":"business_system",
    "rubric_name":"support-resolution",
    "rubric_version":"1",
    "idempotency_key":"ticket-4242-resolved"
  }'
```

`POST /api/telemetry/feedback` accepts a name plus optional score, label, and
comment. `POST /api/telemetry/artifacts` stores artifact metadata, URI, and an
optional SHA-256—not an artifact payload. Outcomes require a typed value,
eligibility, source, rubric name/version, and idempotency key. Rates only group
compatible named rubrics, and the UI shows sample size and coverage; ixway does
not synthesize a universal agent score.

The thin helpers in [`sdk/`](https://github.com/Ixway-Labs/ixway/blob/main/sdk/README.md) name spans, propagate model-call
context, attach the response request ID, queue annotations on one background
worker, and expose explicit flush calls. The Elixir package also constructs
intent requests and parses the concrete resolution disclosure. All use the
application's selected OpenTelemetry SDK and do not define a private trace
transport.

## 6. Read workflow intelligence and operate the plane

Authenticated dashboard routes are:

- `/applications`: project picker, application catalog, exact gateway spend,
  detail/content/correlation/outcome coverage, orphan spans, and conflicts;
- `/applications/:app_id/runs`: environment/release filters and a
  normalized workflow map, release/workflow-version/experiment/cohort
  comparisons, exact cost per named outcome, efficiency findings, and
  recurring inference-debt candidates;
- `/applications/:app_id/runs/:trace_id`: execution waterfall, observed
  parent/link causal path, agent/harness/queue/approval/retrieval/tool/model
  decomposition, adapter, operation, definition, role, terminal and first-delta
  facts, exact gateway attempts with their correlation method and owned span
  identity, named outcomes, feedback, and artifact metadata.

Topology fingerprints exclude trace/span IDs and declared versions; revision
fingerprints include versions. Nested and parallel durations are never summed:
stage time is an interval union and causal active time is exclusive work on the
longest parent/link chain. `unattributed` is elapsed time outside retained child
spans, not automatically model time. An unpriced correlated gateway request
makes the aggregate visibly `UNPRICED`; a partial priced sum is not presented
as total cost.

Comparisons never blend outcome name, type, unit, rubric name, or rubric
version. Each row shows reported runs, denominator, eligibility, coverage, and
source. A recurring model or agent node is only an inference-debt candidate:
its exact observed cost and compatible outcome evidence are shown, while
replacement build/runtime cost and replacement quality remain unknown.

`mix ixway.audit` checks durable span counts, recomputed path fingerprints,
sampling/content consistency, orphaned parents, duplicate owned tool work,
Lemieux operation classification, event ownership/integrity, cross-project
joins, one-span-per-gateway-request correlation, and immutable-delivery
conflicts against the live corpus. It never reports gateway requests merely
because they lack OTLP. Relevant low-cardinality metrics are:

- `ixway_execution_spans_total{event}`;
- `ixway_execution_sampling_total{retention,content,reason}`;
- `ixway_execution_ingest_batches_total{outcome}`;
- `ixway_execution_exports_total{outcome}`.

Trace IDs, applications, workflows, and projects never become Prometheus
labels.

## 7. Optional secondary OTLP export

Set `IXWAY_TRACE_EXPORT_ENDPOINT` to a collector's base OTLP/HTTP endpoint. Set
`IXWAY_TRACE_EXPORT_BEARER_TOKEN` when it requires bearer authentication. Each
new structural span schedules an idempotent Oban export to `/v1/traces`.
Content-bearing attributes are never included. Safe retained span events are
included with the same content removed. The local ixway row is authoritative;
export failures retry independently and cannot block either application ingest
or model proxying.

Do not point this exporter back at the same ixway project: delivery is
idempotent by trace/span identity, but that loop has no operational value.
