# API and harness integration

The running release is the source of truth for its API.
After signing in, open `/api-docs` from the user menu at the bottom of
the sidebar. Machine clients can download the same contract from
`/openapi.json` without a browser session.

## Subscription usage

`GET /v1/ixway/subscription-usage` uses the existing model key and returns version
1 provider-neutral quota pools for its reachable subscriptions. It reads cached
Codex and generic observations without inference or token refresh. Exhausted
owners remain in the denominator; stale, missing and reset readings are unknown.
See the [wire contract and ownership configuration](subscription-usage.md).

## Current authority and administrative edits

OSS serves one organization with project scopes. Administrative API calls use
a scoped platform key (`ixa_`) or named automation bearer whose actions and
project IDs are explicitly provisioned, or the trusted deployment bearer
`IXWAY_ADMIN_TOKEN` for standalone operator maintenance. Managed installations
refuse that recovery bearer and use the [management contract](management.md).
Failed admin credentials are budgeted per client source (30 per five minutes,
the source resolved as for sign-in, honouring `IXWAY_AUTH_TRUSTED_PROXIES`).
Beyond it the source receives `429 rate_limit_error` with `retry-after` before
any credential is checked, a valid one included. Successful calls spend nothing.
The Bearer scheme is case-insensitive on every surface.
The **Keys & connections** page (`/me/keys`) manages scoped platform keys (`ixa_`) separately from
person/app inference keys (`ixk_`). Neither type authenticates the other API;
the [API key guide](api-keys.md) covers ownership, permissions and rotation.
Account bootstrap/recovery use the deployment-shell release helpers. Every call
rechecks current authority. Browser commands also
require persisted password/TOTP assurance for privileged actions. See the
[admission and recovery runbook](deployment.md#accounts-and-project-access).

List responses include `revision`. Reuse that revision when editing:

| Operation | JSON request fields |
|---|---|
| `PUT /api/admin/settings/{key}` | `value` and `revision` |
| `DELETE /api/admin/settings/{key}` | `revision`, including the revision of a previous reset |
| `PATCH /api/admin/projects/{project_id}` | Updated project fields plus `revision` (or `expected_version`) |
| `PATCH /api/admin/keys/{name}` | Updated key fields plus `revision` (or `expected_version`) |

A setting with no stored revision starts at zero. Project/key revisions start at
one. Creation does not require a revision. Missing or stale settings revisions
return `stale_revision` (409); project/key edits return `stale_version` (409).
Fetch the current value and reconcile the intended change before retrying. Reset
creates a revision tombstone, so an old settings form cannot recreate the previous
stored layer.

Changing a project's `status`, content retention (`content_tier`, `content_days`)
or ingest limits (`max_batch_bytes`, `max_spans_per_batch`,
`max_attribute_bytes`, `spans_per_second`) needs `operator_manage`; a caller with
only `project_configure` receives `forbidden` (403). Resending a current value is
accepted.

A successful settings response includes the accepted `value`, its `source` and
new `revision`. PUT reports the validated stored edit (`source: store`); reset
reports the default layer (`source: default`) and retains the advanced revision.
These fields describe the accepted edit directly, rather than re-reading the
previous shared cache. Gateway caches, topology reloads and notifications publish
after the enclosing checked transaction commits; rollback discards publication.
Topology `catalogue` diagnostics are calculated from the accepted topology.
Complete checked HTTP responses, including one-time credentials, are also sent
after commit. A rollback cannot send a successful response; an uncommitted
command returns a retryable refusal.

For example, after reading a setting with revision 3, its PUT body is:

```json
{"value": true, "revision": 3}
```

The next reset sends its newly returned revision in a JSON DELETE body:

```json
{"revision": 4}
```

Personal credential owners are derived from the authenticated human; owner,
issuer, project and custody kind are immutable after issuance. Service credentials
require an active designated `service_custodian_user_id` and project administration.
Project policy bounds lifetime, RPM, TPM, an optional budget/window pair and allowed
routing intents. Allowed intents do not restrict every concrete provider/model
choice. The OpenAPI create and edit schemas describe the supported fields;
changing custody or project requires revocation and replacement.

### Restricted analytical queries

Named automation and browser readers use current project/disclosure authority.
Saved queries and CSV exports retain their selected project boundary even when
the viewer has access to other projects. Permission changes can narrow that
boundary; they cannot widen it.

Restricted `spend` queries require rollups with proven key/project ownership.
Historical combined model, user and backend rollups, including the default total,
lack project provenance and return an explicit refusal. Use the `requests` entity
for scoped totals and model/backend breakdowns; money aggregates include their
unpriced counts. This refusal does not mean zero spend. Trusted universal operator
reports retain the existing deployment-wide rollups.

Ask single-query and fallback prompts use the caller's permitted schema. Each
new model turn or retry checks current authority before sending held results.
Browser-requested offline System One jobs likewise retain their initiating
session and recheck it before each paid call; unbound legacy offline jobs are
refused. See [ADR-0150](adr/architecture-decisions.md#adr-0150).

## Discover before inference

For provider connections, routing profiles and observed latency, see the
configuration guide's [providers and models](configure/providers-and-models.md)
and [routing profiles](configure/routing-profiles.md). Request headers tighten profile
limits; they cannot lower its quality floor or relax residency, cost or latency.

For compiled economic routing, priority waiting and durable batch endpoints,
see [Economic routing and inference queues](routing-and-batches.md).
For explicitly owned subscription accounts, see [Subscription pools](subscription-pooling.md).

These reads do not call a provider or consume model budget:

| Path | Authentication | Purpose |
|---|---|---|
| `GET /.well-known/ixway` | none | release, contract, model, documentation, and telemetry links; ingress dialects, the embeddings endpoint and the control MCP URL |
| `GET /openapi.json` | none | version-matched OpenAPI 3.1 document |
| `GET /conformance/v1` | none | content hashes and URLs for language-neutral client contracts |
| `GET /healthz` | none | process liveness only |
| `GET /readyz` | none | local credential-authority freshness and routing-registry readiness |
| `GET /v1/models` | model key | intents, aliases, concrete models, compatibility, capability, and resilience metadata |

The descriptor carries three version numbers that answer three different
questions. `version` is the running release. `contract_version` is the
conformance major (`/conformance/v1`) and is the number an SDK checks for
compatibility. `schema_version` is the shape of the descriptor itself; because
the descriptor republishes sections of the client contract, it is the client
contract's `schema_version` (`1.1` today), not a separate count.

`/healthz` returns 200 while the process can answer. `/readyz` returns 503 when
managed identity/inference authority is unavailable, no backend is loaded, the local credential-authority lease is unavailable, or
the node is draining before shutdown. It does not query
Postgres or probe a provider: an upstream outage is not a reason for an
orchestrator to restart a healthy gateway, and a database round trip does not
belong in the request-plane readiness contract.

`/readyz?surface=application` checks drain and current managed identity authority
without requiring inference eligibility or a backend, allowing provider setup.
The default `surface=inference` retains the gateway checks. Unknown surfaces
return 503. Neither surface grants request authority or verifies a provider key.

`GET /v1/models` also returns `ixway_client`, authenticated with the same model
key. Its response is `private, no-store`; refresh it after a key/profile change
and on reconnect. The projection is local ETS state under the existing key and
organization coherence bounds, not a global instantaneous permission snapshot.
It includes only routes with a credential path this request can use. A request
carrying only an Ixway key does not list models whose backend needs client-supplied
provider auth. A client such as Claude Code can send its Ixway key in
`x-ixway-key` alongside its own `Authorization` or `x-api-key` provider
credential to see those models. Managed Codex models also require the key and
model in the account policy. Explicit gateway-owned credentials must be
configured. This check does not validate provider tokens or guarantee fresh
quota, capacity, or upstream availability.

```json
{
  "ixway_client": {
    "schema_version": "1.1",
    "access": "profiles",
    "allowed_profiles": ["ixway/standard", "ixway/frontier"],
    "limits": {
      "requests_per_minute": 40,
      "tokens_per_minute": null,
      "window": "utc_minute"
    },
    "default_profile": {
      "id": "ixway/standard",
      "source": "key_default_intent",
      "status": "available",
      "applies_to": "unmapped_non_alias_models"
    },
    "batches": {
      "enabled": true,
      "scheduling_enabled": true,
      "submit_url": "/v1/ixway/batches",
      "native_execution": {
        "configured": true,
        "key_policy_eligible": false,
        "restriction": "operator_enabled_direct_models_only"
      }
    }
  }
}
```

`limits` is the key's own per-minute limits in fixed UTC-minute windows
(`null` is no limit), published so a client can size its concurrency before
it starts rather than discover the limit as a steady trickle of 429s under
load. A refusal answers 429 with `retry-after` set to the seconds left in the
minute, and the message names the key and the limit. These are the key's
limits only; a pooled account's quota and a backend's dispatch capacity are
reported on their own refusals.

`allowed_profiles: null` has no routing-profile restriction; an empty array
denies routing profiles. This does not restrict every concrete provider/model
route. A missing default is `null`. A configured default that is missing or
outside the key's scope reports `status: unavailable` with `id: null`, without
revealing a forbidden profile or organization identifiers. The same function
resolves the key/principal/unit precedence for discovery and inference. Explicit
profiles, consented mappings and aliases still precede that default.

The public instance descriptor advertises protocol support, including durable
batches and authenticated client policy. **Enabled state** comes from the
key-authenticated catalogue. A listed route or enabled batch lane does not prove
provider entitlement, fresh quota or available capacity. Native execution reports
configuration presence and key-policy eligibility separately; the selected backend,
model and request must still pass admission.
The Connect harness wizard uses the same credential filter for a newly minted
key; client-passthrough and managed-account models require separate setup
before they can be offered there.

Each model entry carries:

- `ixway_model_kind`: `intent`, `alias`, or `concrete`;
- `ixway_ingress_dialects`: accepted `anthropic`, `openai_chat`, `responses`
  and/or `gemini` request grammars;
- `ixway_capabilities`: `supported`, `unsupported`, `partial`, or `unknown`,
  with `verified`, `declared`, or `unknown` provenance; and
- `ixway_resilience`: whether multiple configured targets make pre-first-byte
  failover possible, plus an explicit `mid_stream_failover: false`; and
- `ixway_release_date`: the underlying model's `YYYY-MM-DD` release date on
  concrete IDs, including bare and provider-qualified IDs, when every eligible
  target has the same known date. It is absent for unknown or conflicting dates,
  intents, and aliases. `created` and `created_at` are compatibility placeholders
  and are never used to derive this field; and
- `max_input_tokens` / `max_tokens`: the context window and output cap, in
  llm_db's numbers under the Anthropic Models API's own field names. A
  multi-target entry publishes the **smallest** ceiling among its resolvable
  targets, since it may route to any of them. Both keys are **absent, never
  null**, when nothing resolves to a provider model declaring them — a
  passthrough backend has no logical provider to look one up with, and null
  would claim the limit had been checked. A managed Codex target reads the
  OpenAI row for the same model id — llm_db carries no Codex catalogue and
  Codex serves OpenAI's ids — so the figures describe the model, never the
  account's quota (ADR-0170).
- `ixway_fast_modes`: optional map from logical `fast`/`ultrafast` modes to
  `service_tier` wire values. A mode appears only when every eligible target,
  including conditional fallbacks, declares the same mapping. An unknown
  candidate removes the mode. Older gateways omit this field. The map describes
  model capability; the upstream still checks subscription access and quota.
  Chat and Responses requests preserve `service_tier` through OpenAI/Codex
  translation, including explicit `default` to override a backend's fast default.
- `ixway_reasoning_effort`: the values this entry accepts as `reasoning_effort`,
  ordered least to most effort, in the routed target's provider catalogue's own
  vocabulary (the OpenAI row's, for a managed Codex target). A multi-target entry publishes the **intersection** across its
  resolvable targets, since a value outside it is one some candidate would
  refuse. The key is **absent, never empty**, when nothing resolves to a
  provider model declaring a vocabulary — `ixway_capabilities.thinking` is what
  separates unsupported from unknown. It is **advisory**: the gateway forwards
  whatever `reasoning_effort` a client sends, listed or not, and the upstream
  stays the authority.

The array is deterministic by kind and ID, but array position is not a default.
For a model served by both an OpenAI API connection and a managed Codex account,
`openai:<model>` pins the API connection, `openai_codex:<model>` pins Codex, and
the bare `<model>` lets Ixway select from its eligible targets. The Ixway key
controls access to these routes; a key stored only in a client's local provider
configuration does not grant Ixway a provider credential.
Selection order is:

1. use the model the caller explicitly chose;
2. otherwise use the available `ixway_client.default_profile.id`, if compatible;
3. otherwise use the single entry whose `ixway_default_for` contains the
   caller's ingress dialect;
4. otherwise require a choice—prefer an intent for a constraint-addressed
   request or an alias for an operator-curated target set; and
5. use a concrete model only when pinning that exact served model is intended.

An unavailable configured default requires an explicit choice; never silently
replace it with an instance-wide recommendation. Clients still send a `model`
field. Class names (`light`, `standard`, `frontier`) are standardized; profile
names are operator-configured and must be discovered rather than assumed to exist.

`ixway_recommended` is true when `ixway_default_for` is non-empty. Operators
declare at most one default per dialect in `catalog_defaults`, and each value
must name an alias or intent. No default is inferred from priority, name,
provider prefix, local/experimental naming, or ETS iteration order.

What a backend serves is what it publishes: the model IDs it declares, or its
logical provider's llm_db catalogue when it declares none (ADR-0111). Model
patterns are refused at topology load, so there is no longer a set of models
the router accepts and this endpoint cannot name. A capability descriptor or an
alias target does not widen it — those describe a model, they do not declare
that a backend serves one. A legacy
dialect-only backend keeps `ixway_provider: null`; `ixway_transport_provider`
and `ixway_wire_dialect` state compatible transport and byte-faithful wire
facts without inventing provider accounting identity.

The first-party package doctors perform this sequence and may fail closed when
an expected model is absent. They never send an inference request.

Intent entries expose `ixway_intent`: the quality floor, residency, legacy
latency category, numeric `latency_slo_ms`, decimal-string `max_cost_per_mtok`,
`mode` (`shadow`/`enforce`), `session_pinning`, `requested_tier`, and a sanitized
`routing` description. Pool descriptions include `objective` and `quota_window`.
Private endpoints, strategy credentials, account quota and provider keys are not
published. Shadow mode and session affinity can intentionally prevent per-request
rotation; clients select profiles, while operators choose their strategies.

The existing Python, TypeScript and Elixir doctors retain complete compatible
`models`, `client_policy` and `default_model` (camelCase in TypeScript), alongside
the original model-ID list. Elixir provides `Ixway.Client.Intent`,
`Ixway.Client.Disclosure` and `Ixway.Client.Batches`. See the
[Elixir SDK](https://github.com/Ixway-Labs/ixway/blob/main/sdk/elixir/README.md) for the transport-independent handoff.

## Tell ixway who is asking: sessions, agents, and subagents

Everything in this section is an **assertion**, never a credential.
Authentication, budget and rate limits resolve from the key before any of it is
read, and nothing downstream of it can widen what that key may do. Unless noted
otherwise, each value is bounded at 255 bytes and recorded with its provenance,
so a later reader can tell what the client stated from what ixway derived.

| Header | What it asserts | Also accepted as |
|---|---|---|
| `x-ixway-session-id` | the conversation this request belongs to | `x-claude-code-session-id`, Codex `thread-id` / `session-id` |
| `x-ixway-task-id` | optional outcome unit inside an asserted session for System One experiments; 1–128 bytes, hashed with owner/session, never widens judgment reuse | none |
| `x-ixway-agent-id` | which actor within that conversation sent it | `x-claude-code-agent-id`, a Codex subagent's `thread-id` |
| `x-ixway-parent-agent-id` | which actor spawned this one | `x-claude-code-parent-agent-id`, `x-codex-parent-thread-id` |
| `x-ixway-user` | who is behind the request | body `user` (OpenAI's own field) |
| `x-ixway-harness` | originating client: exactly one of `codex`, `claude-code`, `cursor`, `opencode`, `pi`, `lemieux`, `aider`, `cline`, `roo-code`, `kilo-code`, `continue`, `zed`, `goose`, `copilot-vscode`, `copilot-cli`, `crush`, `droid`, `qwen-code`, `junie`, `oh-my-pi` | none |
| `x-ixway-work-context` | descriptive project/repository/workspace as one JSON object, at most 1024 UTF-8 bytes | body `metadata.work_context` is a lower-precedence fallback |
| `x-ixway-task` | the kind of work this request does, as a task name a Task intent routing profile defines (`ui`, `architecture`, …); at most 64 bytes, trimmed and lowercased | none |

A Codex subagent (`spawn_agent`) sends its own `thread-id` beside the root's
`session-id` and `x-codex-parent-thread-id`. Ixway files it in the root's
session as an agent keyed by its thread, under the thread that spawned it; a
child of the root itself has no parent key, as the root sends no agent id.

`x-ixway-harness` is client-reported metadata, independent of the application,
project and person. Invalid or duplicate values are ignored; inference continues.
Ixway records the declaration with its provenance and strips it before forwarding
upstream. A newly opened session prefers that declaration over dialect-based
inference and displays “client-reported” in its harness badge. The opening
request defines the session origin; later declarations do not rewrite it.
Existing unclassified sessions remain unknown unless an explicit backfill has
supporting opening-request evidence. No raw capture is required.

`x-ixway-task` is read only by a profile using the
[Task intent strategy](configure/routing-strategy-task-intent.md), and is
unrelated to `x-ixway-task-id`. It is a preference: it can move that task's
models to the front of the ones the key and profile already allow, and never
adds, re-admits or requires one. A name the profile does not define, or a
value that is not a task name, is ignored and never refused; the decision
records that an unknown task was stated, not the value. It overrides the
sub-agent signal and the profile's judge, and like every `x-ixway-*` header it
is stripped before provider egress.

`x-ixway-work-context` keeps work attribution independent of a CLI's instruction
roles and provider-specific metadata restrictions. For example:

```http
x-ixway-work-context: {"name":"Notes","repository":"forge.example/team/notes","workspace":"/workspace"}
```

At least one of `name`, `repository` and `workspace` must be present; other keys
are refused. Each value must be a nonempty string without controls or `<` / `>`,
bounded at 120, 240 and 400 UTF-8 bytes respectively. Repository is a credential-free
canonical `host/owner/repository`, and workspace is an absolute path or starts
with `~/`. The complete JSON header, including escapes and whitespace, cannot
exceed 1024 UTF-8 bytes. Ordinary JSON Unicode escapes are accepted; emitting
ASCII JSON avoids header-string restrictions in browser-compatible clients.
Duplicate headers or JSON fields, malformed JSON, unknown keys and invalid
values discard the whole declaration quietly; inference continues and invalid
provenance records no supplied values. Home prefixes are scrubbed before
immutable provenance is stored. Ixway strips the header before provider egress.

The request that opens a turn supplies its work context. Its valid captured
header precedes body metadata, observed environment and inferred names, even
after raw captures have been disabled or removed. Ephemeral extraction consumes
the declaration from the current request without retaining prompt bytes.
Extraction, session extraction and content-read disclosure keep their existing
independent permissions. This context never assigns an authorization project,
grants access or changes the API key's custody. How labeling resolves a
session's project and which readers see it is described in
[work projects](configure/intelligence.md#work-projects).

Where the client's request dialect supports metadata, a body declaration is a
fallback to the header, with the same fields:

```json
{"metadata": {"work_context": {"name": "Notes", "repository": "forge.example/team/notes", "workspace": "~/projects/notes"}}}
```

A string `metadata.project` is also accepted as a reported display name.
Provider-specific metadata restrictions still apply, and neither form sets
ixway's authorization project or grants access.

The query explorer and reporting API expose `work_project`, `work_repository`
and `work_workspace` on requests, turns, sessions and work products. These
fields require content-read permission, including in filters and grouping. For
example, request spend over seven days:

```json
{
  "from": "requests",
  "time_range": {"last": "7d"},
  "group_by": ["work_repository", "work_workspace"],
  "aggregate": [{"sum": "cost_usd", "as": "spend"}, {"count": true}]
}
```

Request fields come from the labeled serving turn, covering later requests in
the same tool loop. Requests without a retained turn label have no context;
keep that unknown bucket visible when reporting coverage. Session fields need
session extraction, with its separate consent. A session can hold several
contexts: its fields contain the sorted, comma-separated combination, so a row
for `alpha, beta` stays one row and its cost is not split between them. Names
can collide; the repository and workspace fields group more precisely.

**A session id is worth sending even though ixway can work without one.**
Absent a header, identity falls back to body metadata and then to a generated
id, and the conversation is reconstructed from content — which holds *within* a
prefix chain and cannot survive a break (a compaction, a toolset change, a
subagent). One header removes that whole class of uncertainty.

### Subagents

A subagent is an actor **inside** a conversation, not a conversation of its own.
Keep the parent's session id on the child and identify the actor separately:
that is what makes the child's spend roll up into the session, its turns appear
as a nested lane under the parent's, and its work reachable from the call that
briefed it. Giving a child its own session id instead produces two unrelated
sessions with no edge between them.

There are two coherent ways to identify the actors, and mixing them is the one
thing to avoid.

**Every actor has an id, and children name their parent.** Recommended: the
edge is exact, and it does not depend on ixway recognizing your spawn tool.

```text
# the root's turns
x-ixway-session-id: 01M2RSQQAZT7XVWCDJCCKE3YXZ
x-ixway-agent-id: 01M2RSQQB4YHVN8K3W1PZ0QDRT

# a child's turns, same session
x-ixway-session-id: 01M2RSQQAZT7XVWCDJCCKE3YXZ
x-ixway-agent-id: 01M2RSTPPXDRP0J5XNVSTK1PB6
x-ixway-parent-agent-id: 01M2RSQQB4YHVN8K3W1PZ0QDRT
```

ixway then settles the root from the edges — the actor others claim as their
parent, and which claims no parent itself — rather than from the absence of a
header.

**Only children have ids.** This is Claude Code's shape: the main loop sends no
`x-ixway-agent-id`, and that absence is what marks it as the root. Children send
their own id and no parent, so lineage comes from matching a spawn tool call
instead — see the next section. A
[Task intent](configure/routing-strategy-task-intent.md) profile's `subagent`
lane reads this shape only from `x-claude-code-agent-id`; with
`x-ixway-agent-id`, send the parent id too, since an id without one is read
as the root.

**Do not half-do the first one.** A child naming a parent that never sends an
agent id of its own leaves an edge pointing at nothing: the assertion is kept,
`parent_agent_id` stays null, and `mix ixway.audit`'s `agent-graph` check counts
it. Nothing breaks, and nothing nests either.

### Lineage from your spawn tool, when the child names no parent

A child that sends its own `x-ixway-agent-id` and no parent is already a
separate actor with its own lane; what is missing is only the edge. ixway
recovers that by matching the spawn tool call in the parent's history against
the child's opening message.

**Two harnesses need no configuration for this.** Claude Code's `Agent` and
`Task`, whose brief is `input.prompt`, and Lemieux's `delegate`, whose briefs
are `tasks[].objective` (one per task), are in the shipped defaults. A third
harness names its own:

| Setting | Ships with | What to set it to |
|---|---|---|
| `classify.spawn_tools` | `Agent`, `Task`, `delegate`, `spawn_agent` | every spawn tool name you serve |
| `classify.spawn_prompt_paths` | `prompt`, `tasks[].objective` | where the child's brief sits in each call's arguments |
| `classify.skill_tools` | `Skill:skill` | each tool that loads a skill, as `Tool:path` to the skill's name |

All three **replace** the shipped list rather than extending it, so an override
that means to add one name has to restate the names it still wants. A path is
dot-separated and a `[]` segment fans out over an array, so one call that briefs
three children yields three briefs and can link all three; every configured path
is tried against every call, and one that matches nothing costs nothing.

The link carries the evidence behind it: `verified` when a brief's hash equals
the child's opening text, `inferred` when the brief appears within it (the
normal case if you build the child's opening message from the brief rather than
sending it verbatim), and `temporal` when only the ordering supports it. A
`temporal` link can be wrong and is labelled so on purpose.

**Send at least the child's agent id.** With no agent assertion at all there is
no second actor to link *to*: those requests are the session's one agent, their
turns sit in the main thread, and no amount of tool configuration recovers the
distinction. One header per child is the floor; naming the parent as well makes
the edge exact and the configuration unnecessary.

### For a real agent tree, consider the execution plane instead

The headers above give a flat parent/child edge per request, which is what the
gateway ledger can hold. An application with workflows, steps, retries, handoffs
and compaction has more structure than that, and it has a designed home: OTLP
spans against a telemetry credential, correlated to ledger rows by
`traceparent` and `x-ixway-request-id`. See
[Application execution observability](execution-observability.md) — it carries
adapters for OpenAI Agents, LangChain/LangGraph, OpenInference and Lemieux,
whose `agent_spans: :subagents` mode exports exactly the delegated-agent tree
this section approximates. The gateway ledger stays the only authority on
tokens, cost and routing.

## Auto routing: by client or by operator

An `auto` pool is an ordinary intent. There are two ways into it, and both
need the operator to declare the intent first.

**Where intents are declared.** The `gateway.topology` settings document is
the primary surface: `GET /api/admin/settings` reads it and
`PUT /api/admin/settings/gateway.topology` writes `value` with the listed
`revision`, validated atomically
and reloaded into the registry the moment it is saved, so
editing an intent's targets, strategy, mode, pin or `requested_tier` there
changes every key, principal and unit addressed at that intent at once, with
no restart. A `config :ixway, Ixway.Gateway` block in the config file
**bootstraps** a fresh deployment and is overridden the moment the document
exists. The Elixir maps below are written in the file's spelling because it
reads more clearly; every field in them is a field of the document, and a
test holds the two field sets together so neither can gain one the other
lacks.

**By client.** The client names it as the model: `"model": "ixway/auto"`.
Harness users set it through `ANTHROPIC_MODEL` or the Codex model setting.
An intent name is literal — `ixway/auto` and `claude-ixway-auto` are two
different intents — so declare the Claude-compatible spelling as its own
entry (same targets, same strategy) when a harness needs a `claude-` prefixed
name. Nothing else changes — the `x-ixway-*` request headers apply as they do
to any intent.

**By operator.** Set `default_intent` when minting a key in Settings › Access ›
Credentials, or with `mix ixway.gen.key --name laptop --default-intent ixway/auto`.
A client-named profile, consented mapping or declared alias precedes defaults.
Ordinary defaults descend key → bound principal → nearest team → project →
organization. Project/organization reach, locks, unknown model classes and
missing defaults follow the [routing policy contract](configure/routing-policy.md),
which owns the full resolution rules. A dangling default cannot let a
profile-restricted key escape its allowlist.

The response's `x-ixway-resolution-reason` identifies `key_default_intent`,
`principal_default_intent`, `unit_default_intent` or `project_default_intent`.
`x-ixway-resolved-model` names the selected model; the decision retains the
original `requested_model`. `POST /v1/messages/count_tokens` uses the same
resolution rules.

The policy-tree editor sets person/team defaults and whether each is
enforced. Their API fields
are `default_intent` and `default_intent_override` on
`PATCH /api/admin/org/principals/:principal_id` and
`PATCH /api/admin/org/units/:unit_id`, returned in principal/unit list responses.
Projects carry `default_intent` and cannot enforce it. Routing follows the principal
bound to the key, never a client-asserted user. Decisions record policy IDs and
paths; later policy edits do not rewrite historical decisions.

### An org default may override the keys beneath it

`default_intent_override` is false by default; true makes the default
enforced. Within the default descent, the least specific active enforced
organization/team default wins, then an enforced principal default, then
ordinary defaults. A project default cannot be enforced. Unbound keys reach
only their project default. Enforced defaults do not override client-named
profiles or aliases; the key's profile allowlist remains a separate
enforcement gate. See
[enforced defaults](configure/routing-policy.md#locked-defaults).

A decision an override made records `constraints.policy.override: true`, and
`constraints.policy.displaced` — `{"level": "key_default", "intent": "..."}` —
naming the intent it took the request away from. An override that displaced
nothing (the key carried no default) records `override` alone, and an
ordinary default records neither key, so a deployment that sets no override
produces byte-identical decisions. `resolved_via` and the
`x-ixway-resolution-reason` header are unchanged: they still name the level
that supplied the intent. The ADR-0083 floor below applies to an overriding
default exactly as to any other.

`mix ixway.audit` reports two things about overrides: an overriding
`default_intent` that names no configured intent is listed as a dangling
default and says it is an override, because it fails open on keys that had a
working default of their own; and a note counts, per level and subject, the
requests in the window where an override displaced a key's own default.

### A default never routes below what was asked, unless you enforce a strategy

A default overrides the client's model, but not the *tier* it named. When a
request resolves through a `default_intent` — at whichever of the three
levels supplied it — the class declared for the model the client actually
asked for becomes a capability floor on the intent — exactly as an `x-ixway-capability` header would be, and the higher of
that and the intent's own `capability` wins. A `claude-opus-5` request against
a `[sonnet, opus]` pool therefore sees only the opus tier, whatever the
declared order or the strategy would otherwise have picked. The decision
records where the floor came from as `constraints.capability_source`
(`requested_model`, `intent` or `header`).

That is the default and it is what an intent gets when it says nothing. The
one exception is an operator handing the tier to a router they have
*enforced*: an intent may declare `requested_tier: :hint`, and then the
requested model's class is recorded rather than merged, the whole pool
reaches the strategy, and the strategy's ranking decides the tier. That is
what makes a `[sonnet, opus]` pool able to answer a one-line change named
`claude-opus-5` with the efficient tier — the efficiency case a floor alone
can never serve, because a floor lets an enforced strategy escalate and
never save.

```elixir
%{
  name: "ixway/optimised",
  capability: :standard,
  mode: :enforce,
  requested_tier: :hint,
  targets: [
    %{backend: "cloud", model: "claude-sonnet-5"},
    %{backend: "cloud", model: "claude-opus-5"}
  ]
}
```

`requested_tier: :hint` is **legal only with `mode: :enforce`**, and the
refusal is at boot, naming both fields — and on the `gateway.topology`
document, with the same message, so a pair the file refuses cannot be saved
through the control plane either. Waiving the floor while every
strategy sits in shadow would dispatch declared order with nothing consulted
and no floor to stop it, which is the silent downgrade the floor exists to
prevent. `:floor` is the default, so a deployment that declares nothing keeps
today's behaviour exactly, and the same pool may back two intents — `:floor`
for traffic that must honour what the client asked, `:hint` for traffic you
have decided to optimise — with a principal or unit default selecting between
them.

Under `:hint` the decision records `constraints.requested_tier: hint` beside
`constraints.requested_class`, the class the client's model is declared at,
so the tier the strategy chose to move away from is readable without
re-deriving it from the catalogue. `capability_source` keeps its meaning and
is `intent` — or `header`, if `x-ixway-capability` was sent, which can tighten the intent's quality floor — but never
`requested_model`, because no floor was supplied. Nothing about disclosure
changes: `x-ixway-resolved-model` already names the target that served the
request and `x-ixway-decision-id` addresses the full record.

`mix ixway.audit`'s downgrade finding exempts exactly this and nothing else —
`requested_tier: hint`, a strategy in `enforce`, and `reason: strategy`,
meaning the strategy actually ranked the request. A hint intent whose
strategy declined and fell back to declared order is still reported, because
then the tier was lowered by nobody. What the exempted requests get instead
is a note per intent and strategy, counting how often your enforced router
chose down and over what window.

The floor needs the requested model to have a declared class. A model ixway
has never been told about is an *unknown*, and `routing.unknown_model` —
`IXWAY_ROUTING_UNKNOWN_MODEL`, over the settings store, over the default —
says what happens to it:

- `fail_open` (the default) — the default does not apply. The request
  routes as if the key carried none: explicit passthrough to whichever
  backend's `models:` pattern matches the name. ixway does not substitute a
  model it cannot reason about for one it can. Recorded as
  `resolved_via: explicit` with `constraints.unknown_model: fail_open`.
- `known_only` — the request is refused, `404` with error class
  `unknown_model`, naming the model and the setting. The allowlist posture:
  exactly the models you declared, and nothing else.

Only the default-intent path reads this setting, at whichever level supplied
the default; the recorded `constraints.policy` names the level that declined. A plain request with no key
default still passes through, and a backend that declares no `models` follows
its provider's catalogue — so a model that shipped this morning is served, and
published, without an announcement.

The Providers & Models editor exposes this as an empty **Served model IDs** field. A
comma-separated list fixes the connection to those exact IDs; clear the field
and save to follow the installed `llm_db` catalogue instead. A stored topology
with an older expanded list stays fixed even after `llm_db` updates. The key
editor controls profile-only versus unrestricted access; unrestricted keys can
see every model with a usable credential path for that request. Providers with
no bundled model catalogue, including Codex subscription and local engines,
require explicit IDs. A managed Codex account also has its own model and key
policy.

**A default-intent pool must declare a class for every model its clients
send.** Under `fail_open` an omission costs you the routing you configured for
that model; under `known_only` it costs the client the request. Both are
visible, and neither is a silent downgrade — which is what an undeclared
model got before this rule existed.

Two things make the gap findable. `mix ixway.models.observed` lists every
`(backend, model)` a `fail_open` default actually served, with when it was
first and last seen, how often, and whether a declaration has since appeared —
these are recorded off-path at settlement and are a log of what clients sent,
never a capability claim, so `/v1/models` is unchanged. And `mix ixway.audit`
gains a **key default downgrade** finding: a request resolved through a key
default whose requested model's declared class sits above its dispatched
target's. A requested model with no declared class contributes nothing there —
it is an unknown, reported by the listing instead.

**Every target needs a class declaration, and the intent's class is a
floor.** `declared_capabilities` is load-bearing, not decoration: the
capability-class check is fail-closed, so a target with no descriptor
carrying a class is excluded, and an intent whose targets are all excluded
answers `404 intent_constraints`. The classes are ordered `light < standard
< frontier`, and an intent's `capability` — or an `x-ixway-capability`
header — names the *least* capable class the client accepts. A `:standard`
intent therefore admits a `:frontier` target and refuses a `:light` one, so
one intent can hold a two-tier pool. The filter still only filters; what
orders the tiers is the target list, in the order the router walks it, or a
routing strategy.

```elixir
config :ixway, Ixway.Gateway,
  intents: [
    %{
      name: "ixway/auto",
      capability: :standard,
      targets: [
        # Tried first: the cheap local tier.
        %{backend: "local-ollama", model: "qwen3-coder:30b"},
        # Above the floor, so it is a candidate too: the frontier tier.
        %{backend: "cloud-anthropic", model: "claude-opus-4-1"}
      ],
      # Score each turn from its tool-result history and rank the two tiers.
      # Shadow is the default: the ranking is recorded on every decision and
      # declared order is still dispatched, so an operator can read the
      # disagreement before acting on it.
      strategy: {Ixway.Gateway.Routing.Stage, [capable: :frontier, efficient: :standard]},
      mode: :shadow,
      # A per-turn strategy needs the session pin off to act on anything but
      # a session's first request. Leaving it on costs prompt-cache hits
      # nothing; turning it off is a cost decision made deliberately.
      pin: false
    }
  ],
  declared_capabilities: [
    %{backend: "local-ollama", model: "qwen3-coder:30b",
      class: :standard, capabilities: [:completion, :tools]},
    %{backend: "cloud-anthropic", model: "claude-opus-4-1",
      class: :frontier, capabilities: [:completion, :tools, :vision]}
  ]
```

Read `x-ixway-resolved-model` and the recorded decision until the ranking
looks right, then change one line — `mode: :enforce` — and the strategy's
choice is what gets dispatched, recorded as `reason: :strategy`. Its two
tunables are also settings, so they change without a rebuild:
`IXWAY_ROUTING_STAGE_THRESHOLD` (default `0.5`) and
`IXWAY_ROUTING_STAGE_PICKER` (`efficient_first` or `capable_first`).

### Capability: gating declared order by benchmark evidence

`Stage` ranks on what the request carries. `Ixway.Gateway.Routing.Capability`
ranks on what is known about the *models* — a table of published benchmark
scores, seeded by the operator, each normalized to a percentile within its own
cohort (ADR-0084).

It does not rank on score. For every candidate it reads one ETS entry and asks
a yes/no question — is this model at or above the floor for this kind of work?
— then puts the candidates the evidence calls adequate first, **in the
operator's declared order**, with the rest following in declared order. Since a
target list is already a cost ordering, what gets dispatched is *the cheapest
declared target the evidence calls adequate*, and a turn on which only the
frontier tier clears the floor is an escalation the table caused.

```elixir
strategy:
  {Ixway.Gateway.Routing.Capability,
   [
     task_class: :code_repair,
     complexity_level: :involved,
     min_score_pct: 0.6,
     min_confidence: :medium
   ]},
mode: :shadow
```

  * `task_class` — required. One of `:code_synthesis`, `:code_repair`,
    `:code_edit`, `:agentic_tool_use`, `:reasoning_analysis`, `:prose_docs`.
    `:instruction_following` is stored as a class and **refused here**: it is
    the property that decides whether an answer applies cleanly at all, a gate
    rather than a kind of work.
  * `complexity_level` — `:trivial | :routine | :involved | :deep`, default
    `:routine`.
  * `min_score_pct` — `0.0..1.0`, default `0.5`, the cohort median.
  * `min_confidence` — `:unknown | :low | :medium | :high`, default `:low`.

#### Filling the table

Three tasks, and the first will not enable anything for you:

```
mix ixway.capabilities.seed --source epoch_ai --file benchmark_data.zip
mix ixway.capabilities.seed --source epoch_ai --fetch --enable
mix ixway.capabilities.alias epoch_ai "claude-fable-5-1_high" claude-fable-5-1
mix ixway.capabilities.propose
```

**Every source ships disabled, and `--enable` is you saying you read its
terms.** Rows land either way — stored, superseding, inert — because a source
has a licence and accepting it is the deployment's obligation, not the
project's. Epoch AI's CC-BY is the least burdensome licence of the sources
considered and is still an attribution requirement at the point of display:
the seed prints the licence, the terms URL and the attribution text every
time, and `capability_sources.attribution_text` is a column so it cannot
drift from the rows it belongs to. **Render it beside any score you publish.** Disabling a
source later removes its influence at the next rebuild without deleting a row.

A published spelling reaches a model id by one of four recorded methods and
only two of them route. A date-suffix strip (`claude-haiku-4-5-20251001` →
`claude-haiku-4-5`) is stored as `proposed_fuzzy` with its confidence and is
**never consumed** until `mix ixway.capabilities.alias` promotes it, because a
near-miss between a model and its `-codex` sibling routes coding traffic on
the wrong model's score and looks like the router being bad rather than a
string bug. The seed lists every unresolved label; that list is the worklist.

`mix ixway.capabilities.propose` prints the class each model's percentiles
*would* suggest, with its sources and cohort size. It writes nothing. A class
is your declaration; this is evidence to copy into `declared_capabilities`, or
to disagree with.

#### What it will not do, and how it fails

  * **One unscored candidate declines for the whole pool.** The strategy
    returns a fallback and declared order is dispatched. Ordering the models
    the table can speak for around the one it cannot is a silent downgrade of
    the unknown — so a single newly-released model in an intent's pool turns
    the strategy off for that intent until it is seeded, and
    `mix ixway.capabilities.propose` is where you find out which one.
  * **The level is static per intent.** Nothing on the request path estimates
    a turn's complexity, so an intent serving a mix of trivial and deep work is
    gated at whichever level you picked for all of it.
  * **A level nobody measured falls back to the aggregate.** Most publishers
    label no item by difficulty, so their rows are `unstratified`; a lookup at
    `:involved` with no `:involved` row reads that aggregate instead, with
    `stratified: false` on the replay and one notch less confidence. Setting
    `min_confidence: :medium` is how you refuse it.
  * **Every candidate below the floor still ranks**, in declared order, with
    `verdict: :none_adequate` on the replay — which is how you learn your floor
    is above your whole pool rather than that the strategy never ran.

A seed run from a `mix` task is a second node: it writes Postgres and exits.
The serving gateway reloads the table on a fifteen-minute cron, so a freshly
seeded source reaches routing within the quarter hour, not immediately.

With no source enabled — the default — the table is empty, every decision
falls back, and nothing about routing changes.

## External routing: Switchyard as a reference router

An intent can hand its ranking to an external router instead of `Stage`'s
native port. `Ixway.Gateway.Routing.External` speaks the decision contract
[NVIDIA-NeMo/Switchyard](https://github.com/NVIDIA-NeMo/Switchyard) exposes
at `POST /v1/decision` (ADR-0082):

```elixir
strategy:
  {Ixway.Gateway.Routing.External,
   [
     route_id: "ixway-auto",
     capable: :frontier,
     efficient: :standard,
     confidence_threshold: 0.5,
     picker: :efficient_first,
     call: :advisory
   ]}
```

- `client` is omitted: it names a module implementing
  `Ixway.Gateway.Routing.External.Client` and defaults to
  `Ixway.Gateway.Routing.External.Client.HTTP`, which posts to the
  `base_url` set in `config :ixway, Ixway.Gateway.Routing.External`. Any other
  value must be a loaded module exporting `decide/3`, or the intent is refused
  at load.
- `route_id` is the model name Switchyard's `routes.toml` names this
  intent's route as; `capable` / `efficient` are the two capability classes
  its `stage_router` ranks between (the same vocabulary `Stage` uses);
  `confidence_threshold` and `picker` are `stage_router`'s own tunables.
- `call: :advisory` (the default) asks Switchyard off-path, from the
  observation plane at settlement, and routes the *next* turn from a
  per-session cached verdict — a request-path ETS read, never a hop.
  `call: :inline` is a synchronous call inside `rank/3`, opt-in per intent,
  measured on its own bench lane.

`mix ixway.switchyard.routes` reads every intent whose strategy is
`External` and generates the `routes.toml` Switchyard needs to agree with
ixway's own candidate list — see `mix help ixway.switchyard.routes` for its
options. Mount the result and bring Switchyard up beside ixway with the
compose overlay:

```
mix ixway.switchyard.routes --out switchyard/routes.toml
SWITCHYARD_SOURCE_DIR=/path/to/Switchyard \
SWITCHYARD_ROUTES_TOML=$(pwd)/switchyard/routes.toml \
  docker compose -f deploy/compose.yaml -f deploy/compose.switchyard.yaml up
```

The default generator only ever produces `stage_router` routes and hands
Switchyard no credential — a judge algorithm (`llm_classifier`, `escalation`,
`advisor`, …) is a manually-authored `routes.toml`, not something this task
produces.

## Classifier routing: forecasting the ask rather than the trajectory

Every other routing signal ixway has is blind on the first turn. `Stage`
scores tool-result history, which is empty before the agent has run a tool;
`Capability` reads a complexity level declared per intent, identical for every
request that intent serves. `Ixway.Gateway.Routing.Classifier` reads what was
actually asked (ADR-0089):

```elixir
strategy:
  {Ixway.Gateway.Routing.Classifier,
   [
     model: "qwen3-coder:30b",
     prompt_file: "priv/routing/classifier/prompt.md",
     card_file: "priv/routing/classifier/card.md",
     capable: :frontier,
     efficient: :standard,
     threshold: 0.5,
     call: :deferred
   ]}
```

### What it reads

A judge model is prompted with three things: your forecasting prompt, your
**capability card**, and the task — the conversation's opening user
instruction and its latest user follow-up, each redacted and capped at 4,000
characters. Not the transcript: the judge is forecasting whether the efficient
tier can finish the task, and a whole conversation on a judge's prompt is
spend with no forecast in it.

The wrapper elements a harness injects around a user turn —
`<system-reminder>…</system-reminder>` for Claude Code — are stripped
**before** the cap, so a 38,000-character message whose ask is one sentence is
forecast from the sentence rather than from the first 4,000 characters of
scaffolding, a message that is scaffolding and nothing else is skipped for the
next one, and the revision of that projection (`ask_revision`) is recorded on
every decision and is part of a stored forecast's key.

It answers one number, `p_solve` — the probability that the *efficient* tier
completes the whole task correctly on a fresh run — plus a one-sentence
`crux`. It emits no route and no confidence. `p_solve >= threshold` puts the
efficient tier at the head of the ranking; below it, the capable tier. The
threshold is yours: `routing.classifier.threshold` overrides what the intent
declared.

**The prompt and the card are yours too.** ixway ships a documented starting
pair under `priv/routing/classifier/`, and the card in it is explicitly wrong
for your pool — it describes a generic mid-tier coding model, not the model
your intent names as its efficient tier. Rewrite both. Their SHA-256 is
recorded on every decision as `prompt_revision` and `card_revision`, so a
rewrite is a visible change in the evidence rather than a silent one.

### The three modes, and what each costs

| `call:` | When the judge runs | Request-path cost | Judge calls |
| --- | --- | --- | --- |
| `:deferred` (default) | At settlement, on the `route_advisory` queue | One ETS read | One per session |
| `:blocking` | Inside `rank/3`, on a session's first request | One judge call, then one ETS read per turn | One per session |
| `:off` | Never | None — the strategy declines | None |

`:deferred` cannot help a one-turn session. A session that ends before its
second request is never classified, and a great deal of the traffic this
feature targets is exactly one turn — that is not hidden behind an average,
it is why `:blocking` exists. `:off` stands the strategy aside without editing
the intent's target list.

Either mode changes tier mid-session, which costs the provider's prefix
cache. `pin: true` keeps the first tier and leaves the verdict advisory in
practice; `pin: false` acts on it and pays the miss. Neither is chosen for
you.

### Blocking needs your consent, twice

`routing.classifier.on_path` (`IXWAY_ROUTING_CLASSIFIER_ON_PATH`) defaults to
**false**, and a model call inside a proxied request is a decision only you
can make. While it is false, an intent declaring `call: :blocking` is refused
at boot, naming the setting. And `rank/3` re-reads it on every request: turn
it off and live sessions stand the strategy aside at once, because a setting
is live and an intent load is not.

`routing.classifier.timeout_blocking_ms` (default 2,000) and
`routing.classifier.timeout_deferred_ms` (default 10,000) bound the judge
call. A timeout is a recorded fallback, never a raised request.

### What is recorded, and what it costs you

Every decision carries `p_solve`, `threshold`, `verdict`, `call`, `model`,
`prompt_revision`, `card_revision` and `decision_source` — enough that
`mix ixway.routing.eval` replays the verdict offline from the record alone,
and `POST /v1/ixway/feedback` scores it exactly as it scores `Stage`. A
fallback records its reason instead: a cold cache, a client error, a timeout,
an unparseable forecast, or a chosen tier that is not in this request's
candidate list.

**The judge's spend is yours and it is visible.** The call rides ixway's own
front door on a `role: routing` virtual key
(`mix ixway.gen.key --role routing`), settles as a ledger row classified
`ixway_routing`, and is netted as ixway-consumed spend before any saving is
computed. A classifier that saves less than it costs shows up as exactly
that. Nothing here is evidence yet: the strategy ships shadow-first, and the
claim that it beats `Stage` on your traffic has to be earned against your own
recorded decisions before you enforce it.

## Answer-aware escalation

`Ixway.Gateway.Routing.Escalation` (ADR-0092) judges a completed answer after
settlement and can select the capable tier on later requests. It never retries
an answer already delivered or replays tool side effects. Configure an intent
through `gateway.topology`, keeping `mode: "shadow"` for the initial read:

```json
{
  "module": "Ixway.Gateway.Routing.Escalation",
  "opts": {
    "model": "your-explicit-judge-model",
    "prompt_file": "priv/routing/escalation/prompt.md",
    "call": "deferred",
    "efficient": "standard",
    "capable": "frontier",
    "timeout_ms": 10000,
    "epoch": "1"
  }
}
```

This is the intent's `strategy` object, not a complete topology document.
`call` defaults to `off`. The judge uses the existing same-node classifier
loopback and a `role: routing` key, so its usage settles as `ixway_routing`.
Completed captured Anthropic, OpenAI Chat and Responses text answers on the
actual efficient tier are eligible. Chat requires `finish_reason: stop`;
Responses requires completed final assistant output, not commentary or a
tool step. Tool calls, interrupted responses, missing capture, unsupported
dialects and oversized captures are excluded explicitly. Answer text is
capped at 8,000 characters. Chat assembly is routing-only until its tool-call
history shares observation block identity (ADR-0094). Four
recent tool-result excerpts provide bounded, redacted supporting evidence;
they are not independent verification of a claim that tests passed.

Set `pin: false` if escalation should affect subsequent dispatch. Requested
model floors still apply in shadow; `requested_tier: "hint"` is legal only
with enforcement. Missing state or tiers reinstate the requested floor.
Latches are isolated by credential, asserted session, intent and generation.
Prompt, judge, pool, mode or epoch changes start fresh evidence; switching
shadow to enforce does not activate old shadow latches. Peer convergence is
eventual, and a request arriving before the judge finishes will not wait.
Keep durable judgment rows as audit evidence. Deleting them does not reset
live nodes, whose monotonic ETS latches may remain until restart, and prevents
a later boot from rebuilding the same state. For a live reset, change the
intent's explicit `epoch`; it starts a new generation without discarding the
history.

`call: off` pauses participation; unchanged re-enable can reuse prior latches.
It is not a reset. Use `epoch` to start a new evidence generation.

Each node retains at most 100,000 latches without eviction. At capacity, existing
latches remain effective; missing entries return `state_unavailable` and use
ordinary routing with the requested-tier floor. Boot/manual repair reads durable
history; periodic repair reads up to 500 updated rows plus 500 cyclic history
rows every sixty seconds. Backlogs and late commits can require multiple sweeps.
See [ADR-0093](adr/architecture-decisions.md#adr-0093).

`mix ixway.escalation.eval --as ixway/escalation --source live --generation HASH`
reports live evidence without spending; the default source remains `offline`.
`--request-ids cohort.json` selects a unique canonical UUID array within
`--limit` (maximum 1000). Report-only `--since/--until` bound judgment insertion
time; `--observed-until` bounds later dispatch observations, and
`--decision-limit` bounds their count per judgment. Coverage names missing
judgments/sources, selected IDs/digest and truncation. Mixed generations are
refused by the CLI.

Later-decision observations share a 10,000-reference and 100-query report budget.
Empty queries still consume the query budget. Omitted observations are marked
`report_observation_limit`; split cohorts for complete coverage. In-process callers
may set `observation_budget` (1..10000) and `observation_query_budget` (1..1000).

Add `--forecast --intent ixway/auto --limit 20` only with judge-spend authority.
Forecast `--since/--until` bound source request arrival, not judgment insertion;
the resulting report is scoped to those exact requests and the frozen
generation. The entire cohort is validated before spending and each evaluation
checks the expected generation. Live forecasting is refused. Offline rows
never latch live routing. Both CLI tasks disable incidental Oban queues/plugins.

`--labels labels.json` accepts [versioned independent three-way labels](routing-qualification.md#independent-labels).
Legacy request-ID maps remain descriptive only. Reports include held-out
session-grain uncertainty, all-nine confusion cells, false/missed escalation,
abstention errors and explicit pending/error/excluded coverage. They never
substitute session delivery for independent quality. No default acceptance
threshold is invented.

`dispatch_consumption` joins exact judgment/source/generation identities to
actual enforced dispatch targets. The legacy `between_turns` field and its
`timing_opportunity` alias are only timing estimates. Missing visibility and
publication latency remain unknown. Cost details separate recorded judge,
source and bounded consumed-request spend; overlapping sections cannot be added
blindly. `--candidate-model` plus `--candidate-backend` adds explicitly
hypothetical same-token repricing, not alternate task cost. Complete totals
remain null when required accounting inputs are missing.

Prefer in-process `Report.run/2` and `Ixway.Audit.run/2` when a dev server is
running; do not compile beneath its VM. `mix ixway.audit --output audit.json`
provides per-check scope, SQL/check/run deadlines and incremental checkpoints.
`--resume` preserves historical check intervals, never a fresh green audit.
Global checks remain global under `--since`; selected-check diagnostics leave
omissions visible. See the [controlled readiness protocol](routing-qualification.md)
for exact APIs, clocks, rollback and three separate acceptance verdicts.
Enforcement still requires deployed safety, held-out quality and net-cost
evidence, not merely green routing tests.

## Decision feedback and offline evaluation

Every response to an intent-routed request discloses the routing decision's
identity in `x-ixway-decision-id`. `POST /v1/ixway/feedback` records an
outcome against it (ADR-0085):

```http
POST /v1/ixway/feedback
x-ixway-key: $IXWAY_API_KEY
Content-Type: application/json

{
  "decision_id": "9f2c1e34-...",
  "outcome": "success",
  "label": "tests green",
  "comment": "landed the edit and the suite passed",
  "source": "human",
  "idempotency_key": "turn-17"
}
```

- Authentication is the gateway's own — `x-ixway-key`, `x-api-key`, or
  `Authorization: Bearer`, the same credential that made the request.
  Missing or unknown: `401` with error type `unauthorized`.
- `outcome` is one of `success`, `failure`, `partial`. `source` is one of
  `human` (the default), `deterministic`, `model_judge`. `label` is at most
  128 bytes and `comment` at most 2 KB; both are optional, and an
  over-length value is **refused, not truncated**.
- `202 {"data":{"status":"recorded"}}` wrote a row. A repeated
  `idempotency_key` under the same key answers
  `200 {"data":{"status":"duplicate"}}`. A body whose fields fail
  validation answers `422` `invalid_request` and names **every** field that
  failed at once, in `error.details.fields`; a body that is not JSON at all
  answers `400` `malformed_request`.
- Feedback has its own per-key fixed-minute RPM bucket, independent of model
  traffic. Its limit is 60 requests per minute, or the key's lower configured
  RPM limit. An exhausted bucket writes no row and answers `429` with a
  `Retry-After` header and error type `rate_limit_error`.

Every error on this endpoint uses the [error envelope](#errors-from-ixway-owned-endpoints).

To read a decision rather than record one, open `/routing` in the dashboard.
Each row leads with a one-line verdict built from the recorded decision: which
strategy decided and what it chose, whether it declined or fell back to
declared order (and whether the requested-tier floor was put back), what shadow
mode would have sent, and whether a unit or person policy override chose the
routing profile. `/routing?profile=<name>` narrows the page to one routing
profile's decisions; each profile on **Gateway › Routing** links there. A request's
**Routing** tab shows the same verdict with the profile, strategy, mode,
reason, fallback and constraints, and keeps the stored decision behind a
**Raw decision** disclosure.

**The decision is matched when the report is read, not when the feedback is
written.** Settlement batches, so a client posting an outcome a moment after
the response may name a request that has not committed yet; refusing it
would refuse legitimate feedback for a reason the client cannot see or fix.
The match is `(decision_id, virtual_key_id)` — both halves — so a key's
feedback about another key's decision is inert rather than an error, and the
evaluator counts it as unmatched. Nothing a client sends can move a decision
it did not make, and nothing on the request path reads this table.

`/v1/ixway/` is a **reserved prefix**. It is the one path root under `/v1`
the gateway does not claim, and the first answered by a controller rather
than by the proxy plug. Everything beneath it still answers JSON — including
paths nothing serves, which answer `404` with error type `not_found` in the
[error envelope](#errors-from-ixway-owned-endpoints) — so a client configured
against this base URL never parses an HTML error page. Do not configure a
model base URL that would collide with it.

### Replaying decisions offline

`mix ixway.routing.eval` re-runs a window of recorded decisions through a
strategy and reports what would have changed:

```
mix ixway.routing.eval --intent ixway/auto \
  --opt confidence_threshold=0.3 --since 30d
```

`--strategy` names a module other than the one the intent is configured
with; `--opt key=value` repeats and is merged over the intent's configured
options (values are read as an integer, a float, `true`/`false`, an existing
atom, or a string, in that order); `--since` takes `7d`/`12h`/`90m` or an
ISO 8601 instant; `--json` prints the report as JSON.

`--waive-floor` re-admits the candidates ADR-0083's floor excluded — and only
those: an exclusion whose reason is `capability_class` and whose detail is the
requested model's own class goes back into the pool, in the intent's declared
order, before either strategy ranks. A residency, cost or missing-capability
exclusion stands. Without it, a frontier request whose pool was filtered down
to one target measures the floor rather than the strategy; with it, the
comparison is over the pool ADR-0088's `requested_tier: :hint` would offer.
The report says how many decisions were widened, and the default is the
recorded list, so a run that does not ask for this measures what actually ran.

`--as <intent>` reads one intent's decisions under **another** intent's
strategy: the module and its options base come from the named intent, the
window still comes from `--intent`, and `--opt` still merges over what `--as`
supplied. This is how you evaluate a configuration nothing has run yet.
`--strategy` alone cannot do it — the evaluated intent's own options belong to
its own strategy, and handing them across would be a misconfiguration, so a
strategy named without `--as` starts from an empty base. An `--as` naming no
configured intent is refused by name, and an `--as` and a `--strategy` that
name different modules are refused rather than one being silently preferred.

The report gives decisions seen and replayed, what was skipped and why,
agreement with the dispatched target and with the originally recorded head,
the target switches per session the replayed ranking would produce, the cost
of the replayed head at the request's own recorded usage and the rates in
force when it ran, and the outcome labels that exist — routing feedback and
the session tier's own `delivered`/`answered`/`partial`/`blocked`/
`inconclusive` — counted by value on each side of the agreement split.

Four caveats print above every run, and they bound what the numbers mean:

- **It is not causal.** Nothing was ever dispatched to the alternative
  target, so an outcome rate either side of a disagreement describes *where*
  a strategy differs, not what its choice would have produced. A causal
  saving needs a holdout.
- **Labels describe the dispatched target and the session it ran in**, never
  the replayed head.
- **`External` is not replayable, in either mode** — inline asked the router
  during the request and advisory read a verdict a settlement-time call had
  cached, and neither ranking is on the record. Those decisions are counted as
  `not_replayable`, never scored as declared order.
- **An unpriced target is excluded and counted**, never charged as zero.

No session or decision is ever assigned a single quality number.

### Forecasting the classifier over history

`Ixway.Gateway.Routing.Classifier` replays from a `p_solve` it recorded, so a
decision some other strategy ranked has nothing for it to re-derive and every
row would read `not_replayable`. `mix ixway.classifier.forecast` produces the
missing forecasts (ADR-0091):

```
mix ixway.classifier.forecast \
  --intent ixway/auto --as ixway/classified --since 7d
```

`--intent` is the intent whose recorded decisions you mean to evaluate.
`--as` is a configured intent running the classifier; its judge model, prompt
file, card file and client are what the forecast is made under, and the
prompt's and card's revisions are part of the row's identity — **a rewritten
card is a new forecast, not a changed one**. For each client-asserted session
in the window the task finds the earliest accreted user turn, projects the ask
with the follow-up bounded to that turn (what a blocking judge would have seen
on the first request, not the session's last word), calls the judge through
the same loopback the live strategy uses, and stores the result. It is
idempotent on the key, so a re-run forecasts only what is new, and `--dry-run`
calls no judge at all. `--limit` caps sessions.

**Every session's outcome is printed**, including the ones with nothing to
forecast — `no_turn` where the session accreted no user message, and
`content_unavailable` where the blocks that would carry the ask were never
stored. On a corpus of real agent traffic those are the majority, and the
evaluation has to be read against them rather than against its successes.

A forecast is a model call on your own `role: routing` key, settling as
`ixway_routing` like any other ixway spend. The task's summary sums what the
run cost, and `mix ixway.routing.eval` then prints the same bill beside the
saving it is claiming — nil, and stated as unpriced, the moment one judge call
has no price. `mix ixway.routing.eval` reports a session with no forecast as
`no_offline_forecast` and opens with the corpus; it never scores one as
agreement.

Read them back with the **same pair of intents**, because a forecast row is
keyed by the intent whose decisions were forecast:

```
mix ixway.routing.eval --intent ixway/auto --as ixway/classified --since 7d
mix ixway.routing.eval --intent ixway/auto --as ixway/classified --since 7d --waive-floor
```

`--as` is what supplies the judge model and the two document revisions the
forecast is keyed by. Without it the classifier is evaluated from an empty
options base, no key resolves, nothing is looked up, and every decision reads
`not_replayable` with no corpus printed at all — which is the signal that the
offline tier never ran, as distinct from a forecast that was sought and
missing.

## System One judges through the topology and settings APIs

The judge editor described in the configuration guide's
[System One section](configure/judges-and-experiments.md#system-one) writes
`routing.system_one.profiles`, a map keyed by connection name, through
`Ixway.Operator.SystemOneProfiles.save/2`. It locks the document and commits
encrypted credentials and settings together before publishing them.
`Ixway.Routing.Intelligence.Config.defaults/0` lists every field, and
`Ixway.Routing.Intelligence.Config.validate/1` refuses arbitrary fields, raw
credentials, moving latest or preview model suffixes, incomplete rates and
unsupported URLs. No judge connection exists until one is saved.

The topology API owns the routing profile that uses a judge. Merge an intent
like this into the existing topology, keeping its other fields and backends:

```json
{
  "name": "ixway/auto",
  "capability": "standard",
  "residency": "any",
  "mode": "shadow",
  "pin": false,
  "requested_tier": "floor",
  "targets": [
    {"backend": "local", "model": "small"},
    {"backend": "cloud", "model": "large"}
  ],
  "strategy": {
    "module": "Ixway.Gateway.Routing.SystemOne",
    "opts": {
      "profile": "my-judge",
      "purpose": "combined",
      "fallback": "stage",
      "efficient": "standard",
      "capable": "frontier"
    }
  }
}
```

Saving that intent authorizes paid background judgments even in shadow mode.
Imported model descriptions live in the topology's `model_cards` inventory as
`{"backend": "…", "model": "…", "card": {"description": "…", "evidence_ref":
"…", "revision": "…"}}`. Set an entry's `card` to null to remove it; omitting
`model_card` on later model-editor requests keeps that decision. Inventory
entries never create capability declarations or change eligibility
([ADR-0242](adr/architecture-decisions.md#adr-0242)).

### Offline evaluation, replay and exports

Report on recent judgments without inference, or explicitly reevaluate up to
100 retained requests (a JSON array of request UUIDs) under the current intent:

```sh
mix ixway.system_one.eval --intent ixway/auto --source live --limit 100
mix ixway.system_one.eval --intent ixway/auto --evaluate --request-ids cohort.json
```

Reevaluation is paid, and combined mode can make two calls per request. The
task freezes the configuration across its cohort and stops if it changes;
partial progress stays recorded and claims prevent duplicate spend. Offline
evidence never warms a live routing cache. `--labels labels.json` adds
descriptive calibration from independent binary outcomes keyed by request UUID
and question ID, reported as Brier scores per profile, model and question
revision. Labels must be independent of the judge, and the report estimates
neither causal savings nor counterfactual success.

Threshold-only replay uses `Ixway.Observe.Routing.Eval.run/1` or
`mix ixway.routing.eval` with `strategy_opts: [threshold: value]`. It reads
recorded probabilities and prices and calls no model.

```sh
mix ixway.system_one.export --dataset DATASET_UUID
mix ixway.system_one.export --campaign CAMPAIGN_UUID
mix ixway.system_one.probe --profile my-judge --evaluate
```

Exports contain partitions, labels, probabilities and evidence references,
without prompt or answer prose or credentials. The probe makes two synthetic
paid calls. These Mix tasks disable queues before boot but compile the
checkout they run from: against a running gateway, call
`Ixway.Routing.Intelligence.Worker.evaluate/3` and `Report.run/1` in process
instead.

## Bootstrap both authorities atomically

The dashboard's **Connect a harness** workflow (`/me/keys/connect`) creates an
integration bundle. Automation
can use the same operation:

```http
POST /api/admin/harness-bundles
Authorization: Bearer $IXWAY_ADMIN_TOKEN
Content-Type: application/json

{
  "name": "support-agent",
  "project_id": "00000000-0000-0000-0000-000000000001",
  "dialect": "responses",
  "model": "ixway/frontier",
  "base_url": "https://ixway.example"
}
```

Selecting an intent makes it the minted key's `default_intent` and, by default,
its only `allowed_intents` entry. An optional `allowed_intents` array can grant
additional profiles and must include the selected default. Selecting an alias or
concrete model retains ordinary proxy access. The UI explains this distinction;
Settings › Access › Credentials can change scope later. Existing keys are not
retroactively changed.

The 201 response contains `model_token`, `telemetry_token`, and copy-ready
configuration. This is the only response that can show either plaintext:

- the `ixk_` key authenticates model traffic and may spend provider budget;
- the `ixt_` credential submits OTLP traces and append-only annotations, and
  cannot invoke a model or administer Ixway.

Do not infer telemetry from model use. A model base URL, `ixk_` key,
`x-ixway-application`, client name, or session/conversation assertion never
creates an application trace or requires an `ixt_` credential. OTLP exists
only when an instrumented application explicitly exports it.

Both rows commit in one transaction. If either name conflicts, neither new
credential exists. Only after commit is the model key published to request-path
ETS.

## Errors from Ixway-owned endpoints

Every endpoint Ixway owns answers an error with one envelope:

```json
{
  "error": {
    "type": "invalid_request",
    "message": "Fix these fields and send the request again: name can't be blank.",
    "details": {"fields": {"name": ["can't be blank"]}}
  }
}
```

- `type` is a stable snake_case code. Branch on it.
- `message` says what was refused and what to do about it. It is written for
  the person reading it and may gain detail, so do not parse it.
- `details` is optional structured context and is absent when there is none.
  Validation failures put every failing field in `details.fields`, each with a
  list of messages; a query spec's problems are in `details.problems`.

This covers the admin API (`/api/admin/*`, including the org model, the query
surface, billing and allocations), annotations (`/api/telemetry/*`), the OTLP
receiver (`/v1/traces`), route economics, batches and feedback
(`/v1/ixway/*`), typed inference (`/v1/systemone`), the retrieval channel
(`/mcp`), and the answers to malformed JSON, missing fields or unknown paths
on any of them. OpenAPI describes it as the `Error` schema, which every one
of these operations references.

**The status follows the type.** Each type below is answered under exactly
one HTTP status, on every endpoint that uses it, so a client can branch on
either and reach the same case. OpenAPI publishes the same table as
`x-ixway-status-by-type` on the `Error` schema. A request body splits across
two types: `malformed_request` (400) is a body Ixway could not read, and
`invalid_request` (422) is one it read that failed the endpoint's own
validation.

| `error.type` | Status | What to do |
|---|---|---|
| `malformed_request` | 400 | The body could not be read: it is not valid JSON (for OTLP, not a valid export for its content type), not an object, not decompressible, or not the top-level shape the endpoint takes. Fix the encoding and send it again |
| `unauthorized` | 401 | The credential for this endpoint is missing or not recognised — the admin token, an ixway key, or a telemetry credential. Send a valid one |
| `forbidden` | 403 | The credential is valid but may not do this; for billing, the scope's grants name what it may do |
| `managed_pricing` | 403 | Prices on this hosted deployment change only through an approved pricing proposal |
| `managed_setting` | 403 | This setting is owned by the deployment operator and cannot be changed locally |
| `managed_secret` | 403 | This credential name or purpose is reserved for deployment management |
| `managed_operation` | 403 | This operation is unavailable to customers of an externally managed deployment |
| `externally_managed` | 403 | Membership, ownership or recovery must be changed through external management |
| `profile_forbidden` | 403 | The key may not use the model or routing profile it named |
| `native_batch_not_allowed` | 403 | Provider-native batch execution is not allowed for this key or target; submit without `execution` |
| `independent_approval_required` | 403 | A billing approval must come from someone other than the proposer |
| `not_found` | 404 | Nothing with that id belongs to these credentials, or nothing is served at that path |
| `unknown_operation` | 404 | No operation of that kind; `GET /api/admin/operations` lists them |
| `unknown_setting` | 404 | No setting of that name; `GET /api/admin/settings` lists them |
| `unknown_incarnation` | 404 | The backend has no allocation owner by that name; read the allocation to see its owners |
| `method_not_allowed` | 405 | Use the method named in the `allow` header |
| `not_acceptable` | 406 | Send `Accept: application/json`, or omit the header |
| `request_timeout` | 408 | The body did not arrive in time; send it again |
| `conflict` | 409 | The resource is not in the state the request assumed; read it again, then retry |
| `in_use` | 409 | Something still references it; point that elsewhere first |
| `not_cancellable` | 409 | Only a queued operation can be cancelled |
| `idempotency_conflict` | 409 | The idempotency key was used for a different batch; resend the identical batch or choose a new key |
| `environment_locked` | 409 | The server's environment fixes this setting; change it where the server is deployed |
| `stale_revision`, `stale_version` | 409 | The expected revision is missing or stale; read the current resource and reconcile before resending its revision |
| `invalid_transition` | 409 | That action does not apply to the document in its current state |
| `already_approved` | 409 | This approval has already been given |
| `approval_authority_changed` | 409 | The approver's authority changed after approving; approve again |
| `already_fenced`, `stale_fence` | 409 | The allocation fence is not in the state the request assumed; read the allocation for its current revision |
| `account_already_imported` | 409 | That ChatGPT account is already imported; replace its sign-in on the existing account |
| `account_limit` | 409 | The instance already holds the most Codex accounts it allows |
| `reimport_required` | 409 | The Codex account's state does not allow that; replace its sign-in first |
| `fresh_login_required` | 409 | The Codex sign-in is expired, expiring soon, or still carries the refresh token Ixway owns; obtain a fresh login |
| `contributor_inactive` | 409 | The recorded contributor is inactive; restore their current authority before deliberately reconnecting or resuming |
| `contribution_withdrawn` | 409 | The contributor permanently withdrew this identity; it cannot be restored on this gateway |
| `invalid_quote`, `quote_scope_changed`, `stale_quote` | 409 | The quote is missing, expired or another key's, or the routes and prices it bound have changed; request a new quote |
| `cost_cap_exceeded` | 409 | The request's worst case is above its cost cap; raise the cap or lower the output limit |
| `bound_unavailable` | 409 | A cost cap needs a quote with an upper bound; set `max_tokens` and quote again |
| `paid_preflight_not_supported` | 409 | The routing profile decides with an inline paid call, so it cannot be quoted; send the request without a quote |
| `payload_too_large` | 413 | The body is over the endpoint's limit; send a smaller one |
| `body_too_large` | 413 | The typed-inference body is over 128 KB |
| `document_too_large` | 413 | The billing document body is over 1 MiB |
| `uri_too_long` | 414 | The address or query string is too long |
| `unsupported_media_type` | 415 | Send the content type the endpoint documents |
| `invalid_request` | 422 | A readable body failed validation; `details.fields` names each field when there are some |
| `invalid_value` | 422 | The setting does not accept that value; `details` names the setting |
| `invalid_params` | 422 | The params do not fit the operation; `GET /api/admin/operations` describes them |
| `confirmation_required` | 422 | The operation spends money or changes data; send `"confirmation": "<kind>"` in params |
| `invalid_spec` | 422 | The query spec is invalid; `details.problems` lists each problem |
| `credential_policy_exceeded` | 422 | Credential expiry, budget, rate limits or routing intents exceed current project policy; submit values within that policy |
| `invalid_scope` | 422 | The billing scope must be a project id (a UUID) |
| `invalid_document`, `invalid_tariff`, `invalid_datetime`, `invalid_statement_period` | 422 | The billing document or its period is invalid; check it against the billing guide |
| `retired_document_kind` | 422 | Savings agreements, statements and adjustments can no longer be proposed, approved or activated; existing ones stay readable and retirable (ADR-0303) |
| `unqualified_pricing` | 422 | The route price is not qualified for billing use |
| `invalid_codex_import` | 422 | Not a Codex sign-in file Ixway can read; upload the `auth.json` Codex wrote |
| `invalid_contributor` | 422 | Choose the UUID of an active local human contributor; custody is immutable after import |
| `account_identity_changed` | 422 | The sign-in is for a different ChatGPT account; import it as a new account |
| `invalid_action` | 422 | A Codex account action is `pause`, `resume` or `revoke` |
| `invalid_account_policy`, `invalid_policy` | 422 | Send a Codex account policy object |
| `invalid_or_stale_observation`, `identity_and_observation_required` | 422 | Read the subscription allowance again and send its identity with a fresh observation |
| `external_fence_required` | 422 | Releasing an allocation needs `upstream_stopped: true` and `evidence` |
| `invalid_advice_request` | 422 | Send a valid quote with the token counts and costs compaction advice reads |
| `no_model` | 422 | Send a model, and tools and messages, if present, as lists |
| `no_route` | 422 | No routing profile, alias or backend serves that model |
| `cost_ceiling`, `intent_constraints` | 422 | No route fits the profile's cost ceiling, or its constraints with these headers; relax one |
| `rate_limit_error` | 429 | Over a per-minute limit, or (admin and management APIs) too many failed credentials from this client source; wait for `retry-after`, then retry |
| `busy` | 429 | A query is already running, or the database is busy; retry when it finishes |
| `queue_full` | 429 | The key has as many batches waiting as it may, or is submitting too fast; wait for `retry-after` |
| `capacity` | 429 | The typed-inference profile is answering as many requests as it allows at once; retry shortly |
| `budget_exhausted` | 429 | The key's budget is exhausted or cannot cover the preflight estimate in the current window; `retry-after` is the seconds until it resets, and `x-should-retry: false` marks it as not worth an automatic retry |
| `api_error` | 500 | Ixway failed while handling the request; retry, and check the server log if it persists |
| `upstream_unavailable` | 502 | The model behind the profile did not answer; retry shortly |
| `query_failed` | 502 | The database refused the query; retry, and check the server log if it persists |
| `unavailable` | 503 | Temporarily unavailable; wait for `retry-after`, then retry |
| `encryption_key_unavailable` | 503 | The current independent encryption key is unavailable; a deployment operator must restore the configured key material before encrypted writes or MFA enrollment can proceed |
| `disabled` | 503 | The surface is turned off on this instance; an operator can turn it on in Settings |
| `all_cooled` | 503 | Kept in the vocabulary for clients that match on it; no longer produced. A pool whose every backend is cooling down is dispatched to the one soonest to recover instead (ADR-0172) |
| `node_saturated`, `observe_backlog` | 503 | The gateway is at capacity; wait for `retry-after`, then retry |
| `timeout` | 504 | The work ran past its time limit and was stopped; narrow it, or retry later |

A status this table does not name can still reach a client from the web
framework itself — an exception raised before any endpoint ran. It arrives
typed `client_error` (4xx) or `server_error` (5xx), the only two types with
no fixed status. `/mcp` while retrieval is turned off answers `404`
`not_found`, because the channel does not exist until it is on.

The model routes are different on purpose. `/v1/messages`,
`/v1/chat/completions`, `/v1/responses`, `/v1/completions`, `/v1/embeddings`,
`/v1/models`, the Gemini routes under `/v1beta` and token counting answer in
the shape of the dialect the client speaks, because Claude Code, Codex, Gemini
CLI and every vendor SDK parse those bodies with their own error classes.
Gemini routes answer Google's envelope, `{"error": {"code", "message",
"status"}}`, with the canonical status (`INVALID_ARGUMENT`,
`UNAUTHENTICATED`, `PERMISSION_DENIED`, `NOT_FOUND`, `RESOURCE_EXHAUSTED`,
`INTERNAL`, `UNAVAILABLE`) beside the HTTP code. OpenAPI describes them as `ProviderError`, and the next
section lists the ones Ixway originates itself.

## Refusals the gateway originates

Some errors on the model routes never came from a provider: ixway answered
them itself, before or instead of dispatching. Each uses the error shape of
the dialect the client spoke (Anthropic's
`{"type": "error", "error": {...}, "request_id": ...}`, or OpenAI's
`{"error": {"message", "type", "param", "code"}}`) and carries
`x-ixway-request-id`. Match on the HTTP status and `error.type`; both are
stable. The message is written for the person reading it and may gain detail,
so do not parse it.

| Refusal | Status | `error.type` | The message says | Headers | Recorded |
|---|---|---|---|---|---|
| No key presented | 401 | `authentication_error` | no ixway key was sent, and the three headers that carry one: `x-ixway-key`, `x-api-key`, `Authorization: Bearer` | — | counted only |
| Key not recognised | 401 | `authentication_error` | the key may be mistyped or revoked | — | counted only |
| Budget reached | 429 | `rate_limit_error`; `insufficient_quota` (type and `code`) on the OpenAI routes; `RESOURCE_EXHAUSTED` on Gemini | the key's name, its budget and window, and when it resets | `retry-after` (seconds to the reset), `x-should-retry: false`, `x-ixway-budget-reset` | request row, counted |
| Budget would be exceeded | 429 | as above | what the key has spent of its budget, the request estimate, and when it resets | as above | request row, counted |
| Requests-per-minute limit | 429 | `rate_limit_error` | the key's name and limit, and how many seconds until the next UTC minute | `retry-after` | request row, counted |
| Tokens-per-minute limit | 429 | `rate_limit_error` | the key's name and limit; the check adds this request's estimate to what the minute has used | `retry-after` | request row, counted |
| Routing profile not allowed | 403 | `permission_error` | the key may not use the routing profile the request resolved to | — | counted only |
| Gateway at capacity | 529 | `overloaded_error` | retry shortly | `retry-after` | counted only |
| No dispatch slot right now | 429 | `rate_limit_error` | why: every dispatch slot for the backend is busy, the queue is full, or no slot freed in time | `retry-after: 1` | request row |
| No pooled account can take it | 503 (529 on Messages) | `overloaded_error` | which of the account's checks refused it: paused, being re-checked, sign-in expiring, key or model outside the account's policy, quota spent or not yet read. A request whose only candidate is an account in a transient state (being checked, between quota reads) first waits up to ten seconds, never past an `x-ixway-latency-slo-ms` it declared, before this refusal (ADR-0172) | `retry-after`: 5 when a check is seconds away, the seconds until a quota window resets, 60 when an operator has to act | request row |
| Passthrough-only route with no matching backend | 404 | `not_found_error` | that `/v1/completions` or `/v1/embeddings` is passthrough-only and no OpenAI Chat-dialect backend serves the model (for embeddings, at its default path); these routes are never translated | — | request row, as a gateway error |
| Passthrough-only Gemini request with no Google backend | 404 | `NOT_FOUND` | a Gemini `countTokens`, a stream without `alt=sse`, or a `cachedContent` request needs a provider-native Google backend for the model | — | request row, as a gateway error |
| Stored Responses state with no native Responses backend | 404 | `not_found_error` | that `previous_response_id`, `conversation` and `item_reference` continue context the provider stored, that no native Responses backend serves the model, and to send the full history in `input` (see [stored state](#stored-responses-state)) | — | request row, as a gateway error |
| Stored Responses state on a managed Codex pool alone | 400 | `invalid_request_error` | managed Codex pools need the full conversation in `input` | — | request row, as a gateway error |
| Stored Responses state another project created | 400 for a response id, 404 for an input item | `invalid_request_error` | that the id was not found; the recorded decision holds the real reason (see [stored state](#stored-responses-state)) | — | request row, as a gateway error, counted |
| Responses id from a translated route | 400 | `invalid_request_error` | `previous_response_id` or an `item_reference` names an id Ixway minted on a translated route (`resp_ixway_…`, `msg_ixway_…`); nothing stored it, so send the full history in `input` | — | no |
| Embeddings request with `stream: true` | 400 | `invalid_request_error` | `/v1/embeddings` does not stream | — | no |
| Model not served | 404 | `not_found_error` | names the model and what makes one routable: a backend's `models` list in `gateway.topology`, or an alias or routing profile that targets it; a managed Codex model must also be in its account's policy with the account active. On a gateway with no backends at all, that none is configured yet | — | no |

**Budgets.** A key's budget is checked before dispatch against what it has
spent this window plus a tokenizer-free preflight estimate: body bytes divided
by four for input, and the supplied output cap at available prices. An omitted
cap contributes no output estimate, and missing prices contribute no estimate.
This check reserves no money; concurrent requests, estimation error and delayed
peer spend can overshoot it. So a key with money left can still be refused a
large request, and the message says which case applies. A smaller output cap may pass at once;
otherwise nothing passes until the reset. `x-ixway-budget-reset` is that
reset instant in ISO 8601, UTC (for example `2026-10-01T00:00:00Z`): the next
midnight for a daily budget, the next Monday for a weekly one, the first of
the next month for a monthly one, and `retry-after` is the seconds until then.
`x-should-retry: false` tells the OpenAI and Anthropic SDKs (and so Claude Code
and Codex) not to retry it automatically; other clients should not retry it
blindly either.

*Why a 429.* A spent budget answers the way providers answer their own spend
caps: OpenAI with 429 `insufficient_quota`, Anthropic with 429
`rate_limit_error`, Gemini with 429 `RESOURCE_EXHAUSTED`. Cloudflare AI Gateway
and Kong's AI rate limiting also answer 429. ixway's own usage-allowance and
typed-inference budget refusals were already 429. Earlier releases sent 403
`permission_error` so SDKs would not retry it; `x-should-retry: false` now does
that without leaving the status every provider uses.

**Rate limits** are fixed UTC minutes, so `retry-after` is the number of
seconds until the next one begins.

**Typed inference** at `/v1/systemone` spends the same key's budget and rate
limit, but answers its refusals in the
[error envelope](#errors-from-ixway-owned-endpoints): `429` with type
`budget_exhausted` or `rate_limit_error` and a `retry-after` header. A
`budget_exhausted` refusal's `retry-after` is the seconds until the budget
resets, and it carries `x-ixway-budget-reset` and `x-should-retry: false`.

**What is recorded.** Budget and per-minute refusals retain at most one diagnostic
ledger row per key and reason per UTC minute on each node, including the limit
hit. These appear on the request list and live tail as *Refused*. An already
exhausted rate limit answers before reading the body, so its requested model
is unknown; admission still rechecks after decoding for concurrent depletion.
Repeated refusals contribute to metrics without creating further ledger rows.
Ledger refusal counts therefore describe retained diagnostics; use
`ixway_gateway_refusals_total` for the total number of denied requests.
A request no backend could take is written
too, as a gateway error. Authentication refusals are not
written, because the sender is not authenticated and a row per refusal would
let anyone write to the ledger; they, and the routing-profile and capacity
refusals, are counted on `/metrics` as `ixway_gateway_refusals_total{reason}`
and `ixway_gateway_shed_total`. See [metrics](metrics.md).

### Stored Responses state

A Responses request can lean on context the provider stored: a
`previous_response_id`, a `conversation`, or `item_reference` items in
`input` (the Vercel AI SDK's default with `store: true`). OpenAI lets a
reference leave out its `type`, so an item with an `id` and neither a `type`
nor a `role` is one too. Only a backend that
speaks the Responses API natively holds that context. Translated to Chat
Completions, Anthropic Messages or Gemini, the request would arrive as its new
turn alone and the reply would read as a success.

So such a request is routed only to native Responses backends: one whose
dialect is `responses` (it gets the client's bytes), or an OpenAI-provider
backend whose model Ixway resolves to OpenAI's Responses API. Any other
candidate in its route is passed over, without a cooldown and without counting
as a failure, and a fallback never moves it to one. When no native candidate
is left, the answer is the 404 above. A managed Codex pool stores nothing
(`store: false`), so it is passed over too. If the pool was the only candidate,
the answer is its own 400. A native backend that fails before the first byte
answers with its own error. Ixway does not turn that into a translated
success.

#### Projects that share a credential {: #stored-state-between-projects}

Projects whose requests use one provider credential also share what that
provider stores for it. Ixway keeps one project from continuing another's
response. Each node remembers which project created each response and output
item it relayed, and refuses a request when another project created an id in:

- `previous_response_id`;
- `prompt_cache_options.comparison_response_id`;
- the `id` or `approval_request_id` of any input item.

An item sent with its content counts too. When we tried it in December 2026 with
messages and tool calls, OpenAI used the copy it had stored under the id and
ignored the content in the request.

Nothing is sent to the provider. For `previous_response_id` and input items the
client gets the answer OpenAI gives for an id that does not exist. The request's
routing decision shows the real reason under **Stored response**. A model that
would not look the ids up, such as one Ixway translates to, serves the request
as usual.

Ids from the same project, and ids Ixway does not know, are relayed as before.
So are the ids of a reply that was not stored, because the request or the reply
said `store: false`. Requests from before this check was added count as stored
whatever they said, until they leave the record. A key issued without a project
belongs to the default project, so such keys can continue each other's
responses. Rotating a key changes nothing. A native batch that names another
project's state is refused whole.

To carry a conversation into another project, send its messages and tool calls
without their `id`s, and leave out `previous_response_id` and reasoning items.

This is a safeguard, not full separation. The refusal has OpenAI's status and
error, but not its response headers, and a native batch that names an unknown id
is accepted. Someone who already holds an id could tell that it exists. The
check does not cover:

- `conversation` ids;
- responses created outside Ixway, or by a backend with `client_passthrough`
  or no credential;
- ids older than the record or not yet in it. Each node holds up to 200,000
  ids from the last 30 days, forgetting the oldest first
  (`IXWAY_STORED_RESPONSE_MAX_IDS`, `IXWAY_STORED_RESPONSE_WINDOW_DAYS`). It
  loads them from the ledger after it starts, so a shorter
  `retention.ledger_days` leaves it fewer after a restart. It learns of
  another node's replies within about a minute of their being recorded, and of
  native batch results settled there within about an hour;
- a reply whose node stopped before the reply was recorded, the output items of
  a reply whose ledger row was lost, output items past the 128th of one reply,
  and ids longer than 255 bytes;
- a reply the provider sends compressed, although Ixway asks for it
  uncompressed. Ixway relays it but cannot read its ids;
- files, vector stores, containers and other objects on the same provider
  account.

To separate projects at the provider, give each Ixway project a credential from
its own OpenAI project, on its own backend. OpenAI's documentation does not say
how stored responses are scoped. When we tried it in December 2026, a key from
another project in the same organization could not continue a response or name
its items. Check this for your account before you rely on it.

A translated Responses reply reports `store: false`, and its ids (`resp_ixway_…`)
belong to Ixway, not the provider. Chaining from one is refused, as the table
says. To continue a conversation across backends that are not all native
Responses, send the full history in `input` with `store: false`.

Continuations are not pinned to the credential that served the earlier turn.
With two native backends on different OpenAI organizations, a failover can
reach one that does not hold the response, and the provider answers
`previous_response_not_found`.

## Provider schemas and streaming errors

OpenAPI owns Ixway's routes, authentication, response headers, extension
fields, and control-plane objects. Every route the router serves under `/api/`
and `/v1/ixway/` has an operation in `/openapi.json`, and every operation there
is routed; a test compares the two in both directions, so the document cannot
describe a smaller API than the one running. `/api-docs` lists the same
operations, each linkable and opening onto its OpenAPI entry. Provider request bodies require `model` but
remain open so matching-dialect fields can pass byte-faithfully and translated
providers can follow ReqLLM's current encoder. Use the vendor's schema for
Anthropic Messages, OpenAI Chat, or Responses request fields.

On translated routes, Ixway drops hosted tools such as web search and
provider-defined client tools whose schemas are implicit. Each dropped tool
records a `:tool_definition` translation loss. A `tool_choice` naming a
dropped tool is omitted, as is a required choice when there are no remaining
tools. Use a matching-dialect route to retain the provider's tool definitions
and choices on the wire.

A provider can emit a terminal SSE error after HTTP 200 and partial content.
The wire status remains 200 because headers already reached the client; the
ledger settles `upstream_error` with structured error information. Ixway never
retries or fails over after response content was delivered. The exact per-wire
terminal rules are downloadable from
`/conformance/v1/streaming-contract.json`.

A streamed response that has nothing to send yet — the model is reasoning, or
the upstream has queued the request — sends an SSE comment line,
`: keepalive`, every `gateway.stream_keepalive_ms` (20 s by default) until it
does, so a proxy in between does not close it (ADR-0175). SSE parsers ignore
comments by specification; if you read the stream by hand, skip lines that
start with `:`. The first comment commits the `200`, so a failure after it —
even one before any content, even one ixway then fails over from and later
gives up on — arrives as the dialect's in-band error event, not as an HTTP
status, and carries no `retry-after` header.

A node that is stopping ends a request still running at its drain deadline in
a form the client retries: a stream already under way gets the dialect's
`overloaded_error` event, and a request with nothing sent yet is refused with
the dialect's overloaded status (529 for Anthropic, 503 for the OpenAI shapes)
and a `retry-after` (ADR-0196).

When a request is translated to another provider's wire, the upstream's
reasoning arrives in your dialect's own place for it, if you asked to see it
(ADR-0197). OpenAI Chat responses carry it as `reasoning_content`. Anthropic
responses carry a `thinking` block when the request set `thinking.type` to
`enabled` or `adaptive`. Responses carry a `reasoning` item whose summary
holds the text when the request asked for `reasoning.summary`. Ixway cannot
mint the provider credential such a block normally carries, so its
`signature` or `encrypted_content` is the literal
`ixway-translated-reasoning`. Send the block back as you would any other:
Ixway removes it before relaying a later turn to a provider that would
reject it.

## Credential-safe failures

Gateway and telemetry exceptions return a generic JSON 500 and are logged
without the connection, request headers, or stack arguments. On a model route
the 500 is in the dialect's shape with type `api_error`; everywhere else it is
the [error envelope](#errors-from-ixway-owned-endpoints) with the same type.
Development keeps Phoenix detailed exception responses off because
Plug.Debugger renders the entire connection and can reflect credentials even on
loopback.

Ixway treats model keys, telemetry keys, provider API keys, bearer values,
cookies, session headers, internal tokens, and configured provider HTTP headers
as sensitive. Raw captures retain fingerprints for sensitive headers and
remove exact known credential values from captured bodies. Structured gateway
errors and OTLP status/error metadata are redacted before persistence.

Rotate any development credential that has appeared in a prior debugger
response or log; redaction prevents future disclosure but cannot retract a
secret already observed or copied.

## Route economics and typed inference

The [route economics contract](route-economics.md) documents request-bound quotes, conditional route prices, same-key settlement receipts, optional compaction advice, and the opt-in `/v1/systemone` API. OpenAPI and `/conformance/v1/economics-contract.json` ship with each instance.

A quote the gateway refuses as malformed answers
`422 {"error":{"type":"invalid_request","message":"…"}}`, the
[error envelope](#errors-from-ixway-owned-endpoints) every economics refusal
uses. Branch on `type`, which does not change; `message` names the cause for
a person to read — an unknown dialect and the supported ones, more than 24
routing headers, a header a quote cannot bind, or a missing `request` object.
A quote body over 512 KiB is `413 payload_too_large`. A quote token the
gateway no longer honours — `invalid_quote`, `quote_scope_changed` or
`stale_quote` — is a `409` wherever it is presented, as it is at dispatch.
Compaction advice types one case differently: a signed quote whose own
`expires_at` has passed, or that was issued for another key or route, answers
`422 invalid_request`.
