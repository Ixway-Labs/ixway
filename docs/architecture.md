# Architecture and engineering contracts

This is the current architecture of the open-source core. Read the section for
the code you are changing; module docs and tests own the mechanism. Operator
procedures belong in the [guides](documentation-map.md), and incomplete work
belongs in the [roadmap](roadmap.md). The [decision registry](adr/architecture-decisions.md)
explains the trade-offs by topic and resolves numbered references in the source.

## Purpose and audiences {: #purpose-and-audiences}

Ixway is an open-source LLM gateway on the BEAM. Clients change a base URL and
credential; Ixway authenticates, applies policy, selects an eligible target,
relays the request and records usage. Phoenix provides the gateway and
LiveView dashboard. Elixir's concurrency and native distribution are central
to the design.

The product serves three needs:

1. **Insight:** explain spend and usage by person, project, model, agent and
   session, including what work produced it and how certain the attribution is.
2. **Efficiency:** choose appropriate models and available capacity, expose
   waste, and evaluate optimizations against completed work and total cost.
3. **Customizability:** operate on a small self-hosted installation or shared
   infrastructure without requiring a proprietary service.

The first adopter is the engineer operating the gateway. Installation, faithful
streaming, provider/client compatibility and useful first-run evidence must
work without a sales conversation. Engineers also need to understand their own
sessions and maintain control over captured content.

Leadership needs adoption, work and cost insight; finance needs explainable,
reconcilable spend; operators need reliable policy and capacity controls.
Capabilities, data scope and disclosure are independent so these readers can
use the same deployment with different authority. A view names its primary
reader in its title, tabs and labels.

The useful efficiency measure is **cost per successfully completed task**.
Token reductions or same-token repricing cannot establish preserved quality,
caused savings or the cost of retries, cache changes and analysis overhead.
Independent labels, held-out tasks and real deployment/provider evidence bound
claims. Coding benchmarks are evidence for their workload, not every customer.
A savings figure compares against a declared, effective-dated baseline: by
default the model a request asked for, which the request records; a declared
model is the fallback, or an override for every request
([ADR-0270](adr/architecture-decisions.md#adr-0270)). Mechanism-level savings
explain a total and never add into a second figure. Local UNPRICED cost and
unallocated subscription fees are unknown, not zero, and API-equivalent value
is not an invoice.

## Open-source and hosted boundary {: #open-source-and-hosted-boundary}

Everything in this repository is open source. Within-organization
authorization and reusable enforcement of tenant boundaries belong here.
Hosted organization provisioning, selection and placement belong to a hosted
control plane outside this repository. The standalone distribution serves
without a hosted deployment adapter.

Basic Efficiency findings, evidence, review primitives and their UI belong in
OSS. An optional private service may provide advanced analysis and a trained
efficacy model. Proprietary models, datasets and methodology do not belong in
this repository, and no core feature assumes that service exists.

Efficiency detection works for the organization and reading works for the
reader ([ADR-0304](adr/architecture-decisions.md#adr-0304)).
`Ixway.Efficiency.Detection` decides which projects may be analyzed and
`Ixway.Efficiency.Scope` is the one custody filter every findings read passes
through. A new list, export, tool or count must start from it.
`Ixway.Efficiency.Rollup` is the only read that crosses custody, for
organization-wide readers and above a minimum group.

Fingerprint generation, retention, session/ephemeral extraction, contribution
and external analysis have explicit consent boundaries. A fingerprint is not a
blanket privacy guarantee or permission to export content. Recommendations do
not automatically change routing, models or tools.

## Product and trust boundaries

An OSS installation serves **one organization**, with multiple users, service
identities, units, projects and roles. The core owns reusable tenant boundary
enforcement for trusted composed releases. A deployment adapter owns hosted
organization selection and placement. Full shared application admission is closed while the
[shared-runtime contract](adr/architecture-decisions.md#adr-0291)
is qualified. Standalone operation has no dependency on hosted services,
proprietary efficacy models or advanced private analysis.

Account capabilities, data scope and content/identity disclosure are separate.
Attribution identities never grant access; they only place a row inside a
scope a grant already covers. Request, session and output pages admit row by
row through `Ixway.MyUsage.admit/2` and `admitted/2`: by key custody, or by a
leader's org-wide or unit reach
([ADR-0301](adr/architecture-decisions.md#adr-0301)). `Ixway.Access` reloads current
authority for context operations; gateway keys use revision-fenced, expiring
local projections. Recheck authority before dispatch and before disclosing
results. Mutations report success after commit. UI visibility, an old scope
or an asserted principal grants no authority. A restored database contains
historical access state: managed storage recovery needs the
[offline authority fence](management.md#managed-storage-restore), and standalone
recovery must reconcile accounts, grants and credentials before reopening access.

Codex credential custody is an explicit, immutable contributor binding, not
provider-identity proof or a routing grant. `Ixway.Codex.Accounts` serializes
custody mutations and offboarding under the access lock before account locks.
Suspension/closure and external offboarding pause contributions and fence workers
in the same transaction; committed notifications repair off-path projections.
Reactivation never resumes them. Contributor withdrawal permanently erases live
credentials and prevents restoring that identity, not provider sessions,
backups or already accepted work. Legacy unbound accounts stay deployment-managed.

Platform API keys and inference keys have different capabilities and custody.
Keep project/source provenance through queries, rollups and retained evidence.
If an aggregate lacks the provenance needed for a restricted read, refuse it.
See [Access](configure/access.md), [API keys](api-keys.md) and
[external management](management.md).

### Tenant boundary inventory

The default application starts a single-organization tree. A trusted
composition can use `IxwayWeb.SharedRuntimeIngress` to verify the original HTTP
transport with its adapter and enter an exact process binding before dispatch.
The endpoint refuses a bound tenant on installation-local HTTP and socket
routes before consuming their credentials or settings. An expired binding
still holds that boundary. The SQL conformance fixture exercises the context with separate
authenticated writer and query logins on one schema. The fixture exchanges the
opaque credential for a signed ticket tied to the database backend and its
current virtual transaction. A copied setting has no authority in a later
transaction, even on the same backend. Readers use the virtual transaction
without allocating a permanent transaction ID.
The versioned authority SQL in `priv/shared_runtime/authority-v1.sql` owns
the assignment fence and protected binding lookup. Installation runs under
separate migration authority. A generation or epoch change fences previous
bindings, and accepted write scopes hold row locks on both their binding and
assignment until commit. Read scopes observe a changed fence on their next
statement.

The routing-state slice packages an offline conversion of the existing
`routing_control_state` and `routing_tariff_imports` relations in
`priv/shared_runtime/routing-state-v1.sql`. On a closed candidate database with
legacy logins fenced, migration authority maps the known installation to one
tenant and preserves stored IDs and documents. The conversion requires fresh,
restricted writer and reader logins. It applies tenant keys and forced RLS,
grants only the slice's read/write operations and refuses existing assignments
or unreconciled grants. The pricing slice in `priv/shared_runtime/pricing-v1.sql`
preserves effective-dated rates under the same conversion boundary and uses
a security-invoker reporting view. The query-policy slice in
`priv/shared_runtime/query-policy-v1.sql` maps operator overrides and revision
tombstones onto tenant keys. It retains original actor attribution and
restricts references to installation-local users to the source tenant. The
serving login can read the query-policy keys and revisions for its bound
tenant.

The inference-key slice maps the existing projects and virtual keys with
`priv/shared_runtime/inference-keys-v1.sql`. It preserves public IDs and
adds the tenant/project foreign key and tenant-local slug, name and hash
indexes. A restricted reader can project ordinary legacy inference keys
for active projects. A composed inference listener additionally converts the
native user, project grant, application, external identity and managed
principal relations on its closed candidate. It requires the original native
owner or custodian and current deployment eligibility for managed inference.
The usage receipt slice maps the existing outbox with
`priv/shared_runtime/usage-receipts-v1.sql` and preserves original payloads
and digests. Receipt ownership is immutable.

The settlement slice in `priv/shared_runtime/settlement-v1.sql` converts the
closed ledger after projects, keys and receipts. It keeps the original
ledger IDs and hashes. New rows have tenant keys, immutable storage-era
ownership and a chain for the tenant, era, cell and boot. An off-path
`Ixway.SharedRuntime.SettlementStore` caller submits the original admission
and a metadata-only prepared result with its original request ID. The same
tenant and storage era can replay it from a new boot. The database scopes
key/project references and requires a matching receipt at commit.

A preauthorized off-path worker uses `Ixway.SharedRuntime.AcceptedWork.relay/6`
to claim its original UUID with a delegated `:request_dispatch` grant. The
transaction checks current key/project eligibility and records the assignment,
era and credential version before the transport runs. A retry has no permission
to relaunch a claimed request. Stream ownership stays with the handler and the
pool checkout ends before egress. After streaming, the worker supplies a
metadata settlement and obtains fresh writer authority. Recovery can page the
original admissions for claims missing ledger or receipt evidence.

A trusted composition can select `{:shared_reads, options}` to boot the
[read service](../lib/ixway/shared_runtime/read_service.ex).
This tree starts one restricted query pool, two bounded projections and an
mTLS listener. It serves tenant metrics, pricing and
`GET /internal/management/v2/configuration/query-policy`. Each request needs
its own verified purpose, destination, cell and boot. Query policy uses a
short scoped SQL checkout and reports stored overrides and reset revisions.
An unset value leaves policy selection to the consumer. An unavailable policy
returns 503.
Each SQL read applies transaction-local limits before installing its tenant
binding. A composition may connect the restricted reader through a transaction
pool without depending on backend session defaults.
The pricing resolver reads the exact assignment's local snapshot. A missing
or expired snapshot yields HTTP 503. A current snapshot without a matching
rate returns a null price. The optional key check reads a boot-local, finite projection and keeps its
assignment's original expiration. The pending-receipts route uses scoped
SQL and verifies the retained digest before returning the response. A separate opt-in mTLS listener serves bounded, metadata-only text chat. It
projects the native key, project revision, route, credential reference, explicit
tariffs and remaining allocation together. A short worker transaction confirms
one reservation and claim across replicas before the socket owner starts the
relay. The owner rechecks delivery authority on upstream frames and during
silence. Accepted settlement can retry independently of client authority.
Both SQL pools must match the placement’s externally enrolled database incarnation.
Each tenant storage era retains that value, so a restored snapshot cannot resume
its copied routes or spend against an earlier balance.
A tenant fence serializes with dispatch. Its witness compares the original
assignment's request IDs, ledger and receipt digests and PostgreSQL WAL on an
independent read connection. A tenant-wide fence additionally freezes the full
set of active and previously accepting assignments and closes that storage era
to future dispatch across boots. Separate control and witness logins can fence a
physical boot and require independent receipts from every member tenant while
other boots stay available. Separate management credentials discover contract
versions and deliver or acknowledge only the tenant’s enrolled receipts. See [shared inference](management.md#shared-text-chat-inference).
The customer dashboard, general provider gateway, capture and background workers
still require tenant-aware storage and execution.

| Authority | Existing owners and conversion boundary |
|---|---|
| Physical cell and boot | `Installation.Guard` and `RuntimeLifecycle` start once per BEAM. Keep schema/library versions, bounded peer discovery and physical stop evidence separate from `Installation`'s logical trust and epoch. |
| Tenant configuration and gateway authority | `SettingsCache`, `SecretsCache`, `KeyCache`, pricing, provider registry, routing and rate/admission state are installation-local projections. Shared projections need exact tenant, era and revision keys, bounded residency and original credential expiries. |
| Actor, browser and reports | `Access`, OIDC, `UserAuth`, MCP tokens and the management verifier preserve actor and project scope inside one installation. Tenant binding has to precede cookies, sockets, PubSub and query execution. Query's universal view remains tenant-wide. |
| Work and accepted effects | Oban job payloads, writer/Derive batches, admission permits, drains and spool contents need immutable tenant and era ownership. Physical queues and Oban peer coordination require narrow infrastructure authority, with job admission fenced before claim. |
| Evidence and recovery | Gateway requests, prices, receipts, analytics, captures, content blocks, their references, and Tayori content and audience state are tenant-owned. Retention and recovery need tenant manifests and independent custody. Physical partition maintenance requires authority over every resident tenant. |
| Public data | Compiled defaults, tokenizers and reviewed immutable catalogs can be shared. A relation built from public inputs can also contain private overrides, observations or audience state. |

The `test/ixway/shared_runtime/catalog_test.exs` regression
classifies top-level relations and checks partition ownership. SQL policy
verification requires separate tests under restricted logins. The disposable
catalog inventory also exposes the roles and definitions of schema objects,
including Oban and Tayori. See [testing](testing.md).

A composed release can supply an onboarding module through the optional
`Ixway.Extensions.setup_flow/0` callback. The `Ixway.Setup.Flow` behaviour
defines the welcome action, checklist, full-completion signal and scoped MCP
response. Settings › Setup mounts the module as a LiveComponent with
`current_scope`, so the host owns its steps and mutations. Standalone
installations use the built-in setup flow.

## Request plane

`IxwayWeb.Plugs.Gateway` runs before `Plug.Parsers`. Authentication, budget,
eligibility and routing consume local snapshots. **No Postgres, local ML
serving or `Ixway.Intel` call belongs on this path.** `.reach.exs` and the
architecture tests enforce that boundary; boot/admin exceptions do not permit
request-time database access. Explicit inline HTTP routing strategies have
their own latency costs and qualification; they are not the default.

This boundary covers proxied inference and retrieval, not every HTTP route.
Browser reporting, administration, quotes, receipts and durable-job submission
are control/analysis surfaces and may use Postgres. Key authority expires when
its off-path refresh cannot complete; a database outage can therefore refuse
new inference without a request-time query. Observation backlog can also trip
admission. Memory-only dispatch is not a promise of database-independent uptime.

`Gateway.KeyCache` refreshes revision-fenced authority off-path and supplies the
same projected keys to grouped rate and budget reconciliation. Refresh queries
scale with the window kinds, not one usage/spend query per limited key.
`Ixway.RateLimiter` uses Hammer's ETS engine for local rate counters and expiry;
explicit-window settlement, rollback and upward healing preserve the gateway
contracts. Its loss restarts key authority through `Gateway.PolicyCache` before
fresh leases can serve against an empty table. Login/MFA reservations still
commit in Postgres; only an exhausted budget may be cached locally until its
original expiry. That cache can deny but cannot grant authentication.

Requests run in ordinary supervised processes. Broadway prepares observations
off-path; the chain writer and Postgres store them. Do not put synchronous
observation work into the relay. Keep work bounded by the request, not fleet
size, session history or the entire topology. Cross-node depth/rate/spend moves
through coalesced snapshots and deltas. Publish `:persistent_term` topology only
when its deterministic value changes.

### Transport and dialects

Provider identity, engine, location and wire dialect are separate facts.
`Ixway.Egress.Passthrough` uses Finch for matching dialects and preserves
provider bytes. Cross-dialect/provider-native egress uses ReqLLM and the
dialect's stream encoder. Translation losses are recorded. The normalized
request carries an Anthropic-shaped superset and opaque provider extensions;
never normalize and re-encode a dialect-matched request merely for convenience.
Explicit model selection, shaping, cache controls and reasoning scrubbing can
change forwarded requests. Stream keepalives add comments to the client wire;
they do not change the provider's content frames.

The [Claude subscription relay](claude-subscription-relay.md) enters through
a dedicated Anthropic path. `Ixway.Gateway.ClaudeSubscriptionRelay` binds
the request to a fixed first-party HTTPS origin and the exact, configured
model ID from the original body. The request goes straight to passthrough
egress after local authority and admission. This mode streams the upstream
status and body without speculative keepalives or a redirect destination,
and settles as client subscription usage using the usual credential fingerprint.

`/v1/completions` and `/v1/embeddings` are passthrough-only route kinds, each
with its own ingress label (`openai_completions`, `openai_embeddings`). They
reach only `openai_chat` backends, and the gateway's `egress_module/2` skips
every other candidate rather than translating. An embeddings body is captured
and redacted like any other body, but it is not walked, threaded or labeled.
Settlement classifies it `{utility, embedding}` by route, and accretion refuses
it even for auxiliary analysis
([ADR-0293](adr/architecture-decisions.md#adr-0293)).

The Gemini API (`/v1beta/models/{model}:generateContent`,
`:streamGenerateContent`, `:countTokens`) has the ingress label `gemini`. Its
model and stream flag are in the path, so the plug reads them from the route
(`Ixway.Dialect.Gemini.route/4`) and plans with `Gemini.project/2`. That
projection maps `contents` onto the canonical sections every reader shares,
and the block walk, classifier and accretion recognise a Gemini body by its
`contents` key. A provider-native Google backend (`Backend.gemini_wire?/1`)
gets the client's bytes at a URL naming the routed model. Other backends get
the request translated, re-encoded by `Egress.GeminiSSEEncoder`. A Gemini
stream has no sentinel: `finishReason` ends it, and SSE keepalives are off
for it. On these routes an Ixway key may be sent in `x-goog-api-key` or
`?key=`, and the `key` parameter is never forwarded or captured. Only API
keys are accepted. There is no Code Assist or Google OAuth route
([ADR-0294](adr/architecture-decisions.md#adr-0294)).

Forward open-ended provider headers/fields and preserve signed state. Keep
system-block order and cache-sensitive prefixes. Shaping, cache edits and
translated-reasoning scrubbing have explicit contracts; observation redaction
does not rewrite the forwarded body. Strip Ixway's translated reasoning marker
before a client replay reaches a provider; it is not a provider signature.

Responses ingress has its own projection, including harness `additional_tools`,
developer instructions inside `input` and the assembled terminal event. Do not
read it as Chat Completions or sniff only a response tail. Its encoder emits
content-part lifecycle events before text deltas. Native Responses state and
client generation controls survive through their qualified transport paths.
See [API compatibility](api.md) and `Ixway.Dialect.*`, `Ixway.Egress.*`.

Responses tool outputs carry no error field: their error state is read from
Codex's output conventions beside the projected block, never written into it,
and an unrecognised output is unknown, not success. A Codex code-mode `exec`
program's calls become `nested_tool_calls` rows derived from the parent call's
blocks; analyses of operations read `logical_tool_calls`
([ADR-0285](adr/architecture-decisions.md#adr-0285),
`Ixway.Dialect.Responses.CodeMode`, `Ixway.Observe.NestedToolCalls`). Codex's own
outcome reports arrive at `POST /v1/logs`, reduced to structure at the boundary,
and are joined to nested calls through the span tree
([ADR-0286](adr/architecture-decisions.md#adr-0286),
`Ixway.Execution.OTLPLogs`, `Ixway.Observe.ToolOutcomes`).
A one-command program also feeds outputs and work-product detection, through
`Ixway.Observe.ToolShape`, only where its printed result anchors the command.

A call's skill, workflow or agent-type invocation is read from bytes in
hand and stored beside block identity. Which later calls ran under it is a
separate step, derived after accretion for the turns a request adds and
inherited across spawn edges. Still being in context does not count
([ADR-0289](adr/architecture-decisions.md#adr-0289),
`Ixway.Observe.Invocations`, `Ixway.Observe.InvocationAttribution`).

A tool's source (MCP server, harness built-in or application function) is
read at query time from the stored name, the session's harness and the use
block's type, never stored: correcting a naming rule reclassifies history
(`Ixway.Observe.ToolSource`, `Ixway.Observe.MCPUsage`). The write path keeps
the evidence those reads need, and only on the observation side. Codex tools
in an `mcp__` namespace are stored as `namespace__name` by
`Responses.block_sections/1` while egress keeps the bare name Codex routes on.
Provider-executed `mcp_tool_use`/`mcp_call` blocks become tool calls named
`mcp__<server>__<tool>`. Client-side transport is never on the wire, so it
stays unknown except for provider-executed calls, vendor connectors and the
IDE bridge. A server a request declares to its provider is stored separately
(`request_mcp_servers`, ADR-0296). `MCPUsage` keys a provider-reached row by
provider, origin and label, never by label alone, and keeps name-only keys
for client-side servers.

A tool call's network destinations are read from the use block's bytes in
hand and stored beside its identity (`content_blocks.tool_network`, versioned,
an empty list for a use block that names none), so a deployment that retains
no content still has them: structured fields of web, browser and provider
server tools, and shell commands read without execution
(`Ixway.Observe.NetworkTargets`, `Ixway.Observe.NetworkUsage`). Only the host,
an explicit non-default port, scheme, category, executor, confidence and
program are kept; paths, queries, userinfo and search queries never leave the
walk. Scope (loopback, private, public) is computed at read time. A block
re-sent on a later day under an earlier parser version is read again; history
nobody re-sends keeps its earlier reading. Anthropic `server_tool_use` blocks
and their `*_tool_result` blocks are provider-executed tool calls, as
`mcp_tool_use` is. Codex's hosted `web_search_call` items are kept verbatim
by `Responses.block_sections/1` (observation only; egress is unchanged) and
become `web_search` calls with both halves in one block, as `mcp_call` does.
A Codex session whose history carries one changes block sequence once at the
upgrade: its next request is no prefix extension of the last one stored, so
accretion takes the content-keyed walk within the asserted session and mints
only the search messages.

### Connection ownership and failure

Reply on the **latest conn** returned by body reads, keepalives and egress.
An older conn can make Bandit drain bytes from the next keep-alive request.
Once a stream keepalive commits HTTP 200, errors must use the dialect's in-band
error event. Keepalive comments never enter the settlement body or establish
first content byte. Failover stops once content has been sent.

`Ixway.Egress.Pump` owns reads so the connection owner can write and drain can
cut stalled work. `Ixway.Drain` stops before the endpoint and observation
dependencies: keep its supervision order and endpoint shutdown policy intact.
Admission slots cover the settlement handoff; checked-in routing leases do not.
Machine endpoints return sanitized machine errors, including compile/reload
refusals. Never expose framework HTML or credentials there.

### Routing, placement and authority

Hard constraints filter before strategies rank. Model eligibility and reviewed
quality precede replica placement; pressure, model size and warm weights cannot
declare a capability class. Missing/stale/rejected evidence keeps the documented
fallback. The requested-tier floor is relaxed only under the explicit enforced
strategy contract. Recorded selected targets and decision reasons establish
dispatch; configuration or a generic `strategy` label alone does not. A
client's routing preference, such as Task intent's `x-ixway-task`, only
permutes the surviving candidates and is never refused; an enforced Task
intent decision keys the session pin by task as well
(`Ixway.Gateway.Routing.TaskIntent`).

Conditional safety/capacity reserves are not ordinary candidates. Use explicit
failure triggers and monetary authorization; buffered HTTP 200 refusals may
already be billed. Preserve attempt usage and report incomplete combined costs
as UNPRICED. No prose refusal classifier is implied.

Ixway Intelligence connections are a private index in the routing snapshot.
Each reference pins a named destination and served model. The gateway resolves
it for an assigned internal role authenticated at loopback. Public model
discovery, client routes and profile candidate enumeration read the public
index. Internal calls still pass through admission, engine capacity and
settlement. The verification role runs synthetic compatibility checks
without granting a feature access to user data. See
[Ixway Intelligence](configure/intelligence.md#connections).

Routing judges, typed System One inference and extraction decisions share
`Ixway.Routing.Intelligence.Client`, which uses ReqLLM evaluation. Background
routing judges read a projection settlement made from the bytes
in hand, held in memory by `Ixway.Observe.Routing.Handoff` and never written
down; storage is their fallback, not their prerequisite
([Decision](adr/architecture-decisions.md#adr-0283)). Private traffic is never
offered to them. The one consented judge call while a client waits is Task
intent's blocking first-request judge, through
`Ixway.Gateway.Routing.TaskIntent.Judge` only: node-local admission and
single flight, one deadline for the whole step, and a call made by a
supervised process of its own that ledgers it exactly once, answers the
request, and only then writes its settled row
([Decision](adr/architecture-decisions.md#adr-0287)). A carried task
label reuses the session's last accepted judgment, bounded by a lifetime and
replaced only by a decisive newer one.

Named subscription pools are ordinary routing profiles with explicit, homogeneous
provider/product membership. One connection may participate in several pools;
credentials, allowance and capacity stay connection-owned. Each pool
exposes only model IDs available on every configured member; the same
intersection constrains discovery, routing and dispatch after capacity waits.
Temporary quota or capacity exclusions never widen it. Managed model policy is
read from finite local snapshots. New subscription connections and pools can
follow all discovered/shared models; selected mode retains explicit approvals.
Background discovery fences connection and credential identity before publishing
model changes with the topology. It never assigns quality or widens key/project
grants. A person-scoped pool
requires that person's authenticated personal key; discovery and dispatch enforce
it alongside existing project and key restrictions. Personal-only targets retain
the boundary through direct models, aliases, usage discovery and capacity waits.
An explicitly shared profile can authorize the same target without exposing the
personal pool. Target access is derived with the atomic topology; request-time
checks use local snapshots. Team and organization scope does not itself grant
access. Existing Routing Policy defaults select among authorized profiles.
Connection owner reserves are published with the atomic topology and
checked before ranking, before request construction and after capacity waits.
Only finite, authenticated personal-key ownership can consume a reserve.
Unknown protected quota refuses sharing; these are snapshot admission thresholds,
not exact weekly allocation guarantees (`Gateway.SubscriptionPool`).

Codex purchased-credit admission uses separate account-bound balance evidence
and an explicit key/model grant. The dispatch recheck preserves financial
constraints and records the paid route as unpriced. A banked reset is an
independent contributor grant. Exhausted demand is coalesced on the gateway
and delegated to Oban after eligible routes have been tried. The account row
fences one irreversible attempt per provider weekly refresh across pools and
nodes. Ambiguous attempts keep their fence. Restored quota enters admission
through the ordinary synchronization path.

Session pins and advisory caches are node-local unless their implementation
says otherwise. Sharing a database does not make every runtime cache distributed.
Libcluster connects nodes; PubSub, Presence and Oban's PG notifier use that
connection. Oban owns durable scheduling/retry. Do not add a distributed
singleton system without defining partition and duplicate-execution behavior.

Protected local resources share admission across ordinary keys, aliases and
trials. A second endpoint is not extra GPU capacity. Unknown completion or
cancellation retains custody; socket closure, expiry or a gateway process dying
does not establish engine termination. Finite task grants and reviewed hardware
evidence are separate from ordinary local routing. See
[local inference](local-inference-fleet.md) and [queues](routing-and-batches.md).

### Inference-device control boundary

`Ixway.InferenceDevices` is an **inert contract foundation**, not an enrollment
service or a new request-path dependency. The portable v1 schema is
`priv/contracts/inference-device-v1.json`; module docs/tests own executable
bounds, reference checks, transitions and comparison functions. [ADR-0290](adr/architecture-decisions.md#adr-0290)
owns the trust, compatibility and package-boundary rationale. Consumers described
below remain to be implemented; none of these records activates capacity today.

Identity follows installation → device (public-key identity) → physical resource
→ runtime → pinned deployment → backend endpoint. A device may own several
resources; a unified-memory Mac is normally one competing resource domain.
Deployments reference all required resource IDs and an artifact, recipe and
serving-revision digest, quantization, effective context and concurrency. The
revision must cover the remaining effective engine/template/parser settings;
an artifact digest alone is not the deployment identity. Endpoints reference a
deployment, never create extra physical capacity. IDs are installation-scoped,
opaque, stable and never reassigned to different hardware/keys. Replacing a key
requires checked rotation or a new identity, not a copied display name.

For today's backend projection, endpoint IDs map to backend IDs, the single
physical resource maps to `resource_group`, and deployment facts map through the
existing checked topology/profile writers. Several endpoints on that resource
share accounting. A future multi-resource deployment is representable but must
be refused for publication until atomic multi-resource custody is supported;
flattening it into independent replicas or admitting each resource separately
would undercount work. Replica equivalence remains a separate reviewed assertion.

Inventory reports carry bounded integer facts with detected/declared/unknown
provenance, observation time, validity and sequence. Null/unknown is neither zero
nor unbounded capacity. Available memory, disk space, model residency and engine
execution capacity are different measurements. A resource policy separately
names approved resources, positive memory/storage ceilings and OS reserve,
concurrency, explicit runtime identity/ownership and paused/always/UTC-weekly
availability. A memory ceiling is the maximum allocatable engine budget **after**
the owner reserve;
fit evaluation must enforce both, include KV/prefill/runtime overhead and refuse
unknown fit. Schedules constrain admission, not an implicit kill deadline.

#### Authority matrix

| Principal | May do | Does not gain |
|---|---|---|
| Current assured human with `configure_gateway` | Approve enrollment, policy, reviewed deployment facts and explicit model/project route exposure through checked writers | Host provisioning merely by adding a connection; authority outside current scope |
| Local device owner / instance operator | Explicitly approve managed-service ownership and bounded local provisioning; gateway instance operations also require `operate_instance` | Ownership of an attached engine; permission to terminate uncertain work |
| Paired, scoped device credential | Report its own inventory/observations/results and reconcile currently approved desired state | Organization settings, evidence approval, routing edits, arbitrary project content or other device identity |
| Gateway serving identity | Call the explicitly exposed authenticated serving boundary for authorized project/model requests | Device control administration; enrollment through an inference credential |
| Control MCP acting for a person | Prepare typed, revision-bound plans | Browser approval, long-lived device transport, device or serving secrets returned to a harness |

Contexts recheck current capability, assurance, managed ownership and target
revision under their locks; `approved_by` in a JSON document proves none of those.
Standalone local-resource qualification retains its current owner restriction.
Managed customers cannot acquire host infrastructure authority through pairing
or `configure_gateway`; `ManagedPolicy` and SSRF/egress checks remain mandatory.
Consumer `ixk_`, personal MCP `ixm_`, trace and management-bootstrap credentials
are not device credentials. Gateway-to-serving authentication is a separate
channel with its own identity and rotation, not proof of engine exclusivity.

#### Reconciliation, failures and publication

The gateway-owned lifecycle separates enrollment, connectivity, inventory,
provisioning, serving, evidence, exposure, qualification and custody. Only an
explicit reviewed exposure may project `ready`; neither pairing nor health
changes a manually configured backend. `draining` refuses new work while
retaining unfinished custody; `disabled` also refuses admission without proving
termination. Evidence expiry, serving failure, stale inventory, disconnect,
reboot and revocation withdraw admission and qualification. Reconnection does
not restore them without fresh observations/review. Rejoin requires fresh human
approval and a higher enrollment generation; old exposure/evidence do not return.

Every control fence binds installation/device, gateway-issued enrollment and
session generations, device boot, runtime and runtime boot, and desired-state
generation. Unknown runtime identity requires an unknown boot; a known, approved
runtime may have a null boot before first start or while its incarnation is
unknown. Attach/ensure can reconcile that exact unknown-boot fence, but cannot
stop a runtime or claim healthy serving until a checked writer establishes its
boot identity. A null boot is never a wildcard and the resulting boot needs new
commands; it cannot rebind the original command/result. Desired generation is
the gateway's monotonic reconciliation revision for this device
and runtime, including target changes. Duplicate companion sessions require a
serialized new session grant; reports cannot self-elect a higher counter.
An engine/host restart needs a newly checked incarnation and fresh commands.
Old work remains charged to the stable physical resource even after a new boot.

Inventory and observation streams have separate monotonic sequence cursors per
fence. Exact duplicates are idempotent and never refresh observation time;
changed bytes at the same sequence and older sequences refuse. Freshness uses
the lesser of declared validity and the gateway's bound (at most 300 seconds),
with at most five seconds future clock skew. Clock or boot uncertainty withholds
admission. Publication must also cap lifetime from gateway receipt using a
node-local monotonic deadline; caller-supplied timestamps cannot renew a lease.

Commands bind a unique ID, complete canonical digest, approved policy digest,
target and fence, with at most a five-minute execution-admission lifetime. The
writer persists the approved command before delivery. Same ID/different bytes
is a conflict; same ID/same bytes returns its durable receipt after rechecking
current authority. A command ID cannot be evicted while its effects remain
unresolved. Accepted, applied, refused, failed and unknown results bind the
exact command and incarnation. A late result may be retained for audit but
cannot update a replaced fence or renew expired authority. Applied/idle, HTTP
ack, socket close, TTL, heartbeat loss and process exit do not prove inference
termination. Reconcile uncertain effects rather than replaying installation,
stop or inference work on reconnect. No result in this protocol releases custody.

Future durable writers must atomically compare/store enrollment, session,
desired revision and report cursors, rechecking current approval under locks.
Only a post-commit, coalesced publication may replace the bounded, expiring local
admission snapshot. A database/control-plane partition refuses new approvals,
new sessions and lease renewal; existing admission lasts no longer than its
prior deadline. Gateway restarts start without device admission until rebuilt.
Keep prior-custody records separate from current eligibility so withdrawing an
endpoint or installing a new session cannot free a shared resource. No per-request
SQL, device inventory calls or broadcasts are permitted. Durable enforcement
and multi-node crash/partition proofs are not implemented by pure comparators.

Control starts with authenticated HTTPS/JSON and an explicitly negotiated device
protocol version. No-common-version refuses control, withholds admission and
preserves custody; there is no downgrade based on guessed fields. Model traffic
continues through the native byte-faithful HTTP serving path. TLS peer trust,
secure pairing, credential lifecycle and endpoint reachability still require
their own implementation; schema-valid endpoint IDs are not trusted URLs.

## Observation and storage

Gateway completion and observation persistence are separate events. The relay
emits into an in-memory pipeline without waiting for a durable acknowledgement.
Producer watermarks can strip request bodies or drop observations; they do not
bound all mailbox, preparation, Writer or derive memory. Monitor drops and
side-effect failures as well as queue age. A successful provider response alone
does not prove a ledger row, capture or finished derivation exists. Abrupt VM or
host loss can discard an already acknowledged response before observation commits;
a new boot's empty processing/durability cohort cannot prove the old boot's
coverage. Reconcile external request IDs, preserve missing rows as unknown and
qualify optional pre-dispatch custody separately when crash-safe accounting is
required; see [the operator boundary](management.md#observation-durability).

`Observe.sync/1` waits for aggregate processing, including failures. It is
neither a prefix barrier under concurrent ingress nor a persistence proof.
`Observe.durable_sync/1` requires closed admission and no active gateway
handlers, fixes an emitted/accepted cohort, independently checks SQL ledger,
receipt digest and applicable capture references, then fences primary WAL
flush. Counter/source/writer discontinuity or an unavailable probe retains
uncertainty. It adds no synchronous database work to the relay. Its bounded
node-local evidence does not cover derived storage, physical recovery or
downstream financial settlement; see [drain coverage](management.md#observation-durability).

`Settlement.prepare/1` redacts once, then hashes the **protected bytes that will
be stored**. That one redaction includes credentials a body carries for a third
party at the fields each dialect declares in `Ixway.Security.BodyCredentials`
(MCP server tokens); declare a new one there rather than scrubbing a reader.
Rebind the envelope before walking, classifying or capturing it.
From the same protected body, settlement reads the remote MCP servers a
passthrough request declared to its provider (`Ixway.Observe.MCPDeclarations`).
It keeps each one's provider, label, URL origin, connector id, transport and
auth mode, and never a credential, header, tunnel id or description. They
ride `%Settlement{mcp_servers: …}` beside `fields`, outside the ledger row and
chain. The Writer stores them with blocks and captures, before derive, as an
idempotent `request_mcp_servers` insert that cascades with the ledger
(ADR-0296).
Never rewrite it after hashing, and never condition identity/redaction on raw
capture retention. `Ixway.Chat.Canonical` supplies one tool vocabulary for
request/history and response walks; the Chat replayer calls the same
`tool_use_block/1` constructor to preserve hash parity.

What the provider reported serving (ADR-0295) is read by the same replay
pass and only from provider-authored bytes. `Egress.Result.origin` says who
wrote a body: Passthrough and the native Responses relays set `:upstream`,
ReqLLM translation `:translated`, gateway-written bodies `:gateway`; the
gateway carries it in the envelope's `relay` map. `Settlement.Served` fails
closed: a `req_llm` row without an explicit `:upstream` marker is
`translated`, and a semantic-cache hit inherits no identifiers. Values are
bounded by `Observe.BoundedString`, stored verbatim with a `served_source`,
and hashed from chain version 5; never update them on a version 5 row. The
provider's request-id header stays outside the chain.

The Writer serializes the ledger chain, not all storage. Set aside existing
ledger rows before stamping, check the inserted count, return the pinned
connection before parallel storage, and contain storage-group failures there.
Enqueue Derive and notify other readers **after every storage group completes**.
Do not upsert every existing conversation block or publish before captures exist.

Use the logical readers rather than assuming physical rows are a full request:

| Need | Reader / contract |
|---|---|
| Captured request body | `Ixway.Observe.CaptureBody.request_body/1` or `request_bodies/1`; bodies are chunked, filter size with `request_bytes` |
| Request input blocks | `Ixway.Observe.Blocks.Sequence.input_query/1` / `input_blocks/1`; `request_blocks` stores only the suffix beyond its base |
| Request-local cache controls | `Sequence.cache_controls/1` reads the sequence's breakpoint map and falls back to the logical input for legacy rows |
| Whole thread | `Ixway.Observe.Accretion.thread_rows/1`; serving turn and `thread_len` replace a full `request_messages` copy |
| Replacing/deleting a base's rows | `Sequence.release/1` first, so descendants retain their sequence |
| New references to content blocks | Hold `Blocks.Store.references_lock/0`; retention takes it exclusively |
| Recent content use | `content_blocks.last_sent_on`, not an anti-join against suffix rows |

Chunk presence checks follow the date bump and use the capture's clock.
`raw_captures` is partitioned by day with primary key `(id, inserted_at)`;
its request index is not unique. Ledger idempotency prevents duplicate captures.
`commit_without_flush!/0` is reserved for writes vouched for by a later
synchronous commit, never ledger/rollup durability. Accretion uses stored blocks
and the walk's message count; fixtures seeding explicit thread rows call
`Ixway.ThreadSummary.refresh!/1`.

Content reconstructs identity only **within a prefix chain**. Across compaction,
toolset changes or subagent breaks, use the asserted session key. A break root
continues the thread of the reference its break was diagnosed against (same
session and agent, not a compaction): the suffix path only when every
inherited message identity matches, otherwise the content-keyed walk against
that thread, never a fresh copy of the history.
[Decision](adr/architecture-decisions.md#adr-0282). An asserted
agent is not automatically a root: reconcile from session edges after threading.

A Responses request that names `previous_response_id` (stored server-side
state) resends none of the history it continues, so it has no content prefix.
`PrefixGraph` links it instead to the latest earlier Responses request on the
same virtual key and agent whose `served_response_id` matches, recorded as
`prefix_link = previous_response`. Its delta is still the growth of the
provider-reported prompt. Attribution and accretion add the parent's visible
output as the reply a replaying client would have resent, so the charge
matches a replayed conversation's. A prompt smaller than the named
parent's (reasoning dropped at a new user turn on models before the gpt-5.6
family, server-side compaction or truncation) walks up the named chain, as
the content scan skips a negative-delta candidate: the nearest ancestor
within 50 requests whose prompt the child's covers becomes the parent, and
the turns in between join the span the delta is spread over. The walk is
skipped when the child's cache reads fall well short of that ancestor's
prompt, the sign of a truncated or compacted turn. A model change, an
unknown prompt size, a compaction, or a smaller prompt with no ancestor that
fits (or a skipped walk) leaves it unlinked, with the reason in the break
detail. Every such continuation still joins the named parent's session
(`response_bridged`). It continues that parent's thread too, except when
the parent is another agent's request: that child is a subagent forked from
it, which joins the session (`session_bridge`) but keeps its own thread. A
continuation charged its whole prompt (any of these but a compaction) has
that charge spread over the stored chain's messages and replies (the same
50-request bound) as well as its new input, as a replaying client's root
spreads it over its replayed history, so Composition shows no hotspot on
the new message; the budget and every total are unchanged. A child whose
parent is not written within 30 seconds of its own settlement stays a root
until it is re-derived.

A Responses client that stores its responses can instead resend its history
with earlier output items replaced by `item_reference`s to their ids (the
Vercel AI SDK's default). The observation projection keeps each reference as
an assistant block, so classification sees the earlier reply, the thread
holds its place, and the content path links the request as any replay. When
the reference names an item the content parent returned, attribution adds the
parent's visible output to the span, as for a named response. Settlement
records each response's output item ids (`served_item_ids`) and each request's
last reference (`item_reference_id`). When content finds no parent, the
request that produced that item carries the session and the break is
diagnosed against it, so the thread continues there (ADR-0282). Such a
request is never priced against it: it resent its history, so a break stays a
break. The housekeeping-only Sessions filter counts a `response_bridged` or
`content_bridged` request as a conversation turn.

Historical vocabulary/derive changes may need explicit reingest; immutable
ledger money and capture identities are not silently repaired.

Storage redesigns must identify the measured work they retire. Postgres remains
authoritative for accounting and the relational graph; an optional analytical
mirror does not itself remove those writes. Compare reduced Postgres writes
before selecting another store for write contention, and define durable export,
correction, deletion and current-authority contracts before adding a projection.
Write-shape experiments must preserve request locking, reset/capture races,
the identity-first accretion boundary, nonblocking session locks, findings
replacement and attribution/session counters. Fewer row updates alone do not
establish a capacity improvement.
[Decision and alternatives](adr/architecture-decisions.md#adr-0268).

### Observation worker placement

In the all-in-one deployment, the gateway, Broadway observation pipeline,
Writer and Oban queues run in the same BEAM. Broadway prepares observations
and batches them for the Writer. The Writer owns the boot's ledger chain,
receipts and applicable captures. It enqueues durable Derive jobs in Postgres
after block and capture storage completes. Oban claims jobs, tracks attempts
and retries, and runs `Ixway.Observe.Derive` over the stored data.

`IXWAY_DERIVE_BATCH_SIZE` accepts `auto` or a fixed size from 1 through 4.
The rolling upgrade default is 1. With `auto`, a background sampler reads
the head of the ready Derive queue twice per second. Two samples showing at
least 750 ms of wait allow groups of up to four. Two healthy samples restore
individual jobs. A missing SQL sample or a snapshot older than 1.5 seconds
selects individual jobs. The Writer reads the node-local snapshot.

With a larger size, the Writer can group already-ready turns from the same
project, virtual key and asserted session in one Oban job. Each member
can carry up to 16 KiB across the protected request and response bodies.
The Writer adds no waiting interval. Larger bodies, inferred sessions and
incomplete observations get individual jobs. Each turn runs Derive
independently, with a durable individual retry when it snoozes. Oban retries
a failed group by handing
its members to individual jobs, with a durable origin key to deduplicate
handoffs after an acknowledgement is lost.

Install a release that understands the grouped job payload on every
Derive worker before selecting auto or a fixed size above 1 on writers.
To roll back to an
older release, set the size to 1 on all writers and let the current
workers finish existing grouped jobs before replacing them.

Derive checks unfinished predecessors before loading their blocks and takes
a PostgreSQL claim on the exact request. In-thread settlement and reingest
workers use the same claim. Contenders retry briefly with their input still
loaded, then yield to Oban if the holder is still working.
The holder rechecks unfinished predecessors after acquisition. The claim
expires after 30 seconds on the database clock and its release checks the
owner. It holds no connection across derivation. The unlogged claim table
can be reset on database recovery. Oban and the existing version and
row-lock checks retain responsibility for writes and recovery, including
an old worker that outlives its claim.

`IXWAY_DERIVE_INPUT_BATCH_SIZE` controls logical input reads by active Derive
attempts. Its default of 1 uses individual reads. With 2, 4 or 8, two local
reader partitions each collect IDs for one millisecond or until their batch
is full. Each attempt reads after taking its own claim when required. The
query reconstructs each request's ordered inputs and returns them to its own
worker. The reader retains no content between batches. Oban handles retries
when a batch query fails. This is a separate control from grouping queued
jobs. Measure both SQL service time and findings freshness with the target
traffic mix before enabling it.

A proposed optional deployment runs the same Ixway release in two OS
processes or containers against the same installation database. The serving
process runs the endpoint, local admission, inline routing and its own
observation pipeline and Writer. A worker process boots the dependencies
needed to run the assigned Oban queues. Start with Derive, Tokenize and
Repin. Classify other scheduled jobs by their ownership and dependencies
before moving them. Use `Ixway.Operator.ConfiguredOban` and boot-time queue
selection as the existing seams. Give the worker role a bounded database
pool and only the credentials its jobs require. A role split inside one
BEAM can cap concurrent jobs. Separate processes with resource limits also
let the operator reserve CPU and memory for serving.

Keep the all-in-one deployment as the OSS default. An OSS operator could
add a worker on the same host or move it to another host. Cloud could
use the same worker role with independent fleet sizing and per-tenant work
budgets. Cloud's assignment and data authority still follow
[ADR-0291](adr/architecture-decisions.md#adr-0291). Across
both deployments, retained job identity, retry and repair must preserve
the original ownership, including tenant and storage era for shared work.

Allow derived insights to have their own freshness objective. Preserve
storage-before-derive ordering, consent, idempotent replay and attribution
conservation when workers move or restart. Keep receipt and capture proof
with the boot that accepted the observation. Derive can finish later under
its own deadline. For crash-safe acceptance, give the observation handoff a
bounded durable store with an explicit recovery scope. Qualify the
acceptance point and replay across the claimed process or host failure.
[Workload qualification](workload-qualification.md#compare-worker-placement-and-sizing).

## Analytical reads and configuration

`Ixway.Query` validates a published query grammar and executes analytical SQL
through the bounded, read-only `Ixway.QueryRepo` pool. Ask uses that surface;
it does not invent SQL or read the primary directly. Current authorization and
disclosure checks are separate bounded primary reads through `Ixway.Access`
and `Ixway.Query.ReadPolicy`; replica lag must not preserve withdrawn access.
An isolated query pool still shares database CPU/I/O unless deployed separately.

Settings resolve environment, stored override and boot/default layers. Checked
writes fence stale revisions, record history and publish after commit; a UI
draft is not runtime state. Credential-reference resolution has its own
per-consumer precedence: see [encrypted credentials](operability.md#encrypted-credentials).
Do not infer that every environment credential overrides a saved reference.

Security history and product usage have independent storage and disclosure.
`Ixway.Access.AuditLog` reads attributable security records under current audit
authority. `Ixway.PlatformAnalytics` stores identity-free daily counters for
optional local reporting and separately consented maintainer sharing. Its
bounded node-local buffer is deliberately lossy, with primary consent generation
checks at flush/delivery; no telemetry database or network work enters the gateway
request path. The Data & privacy guide and ADR-0267 own the measurement limits.

## Usage, pricing and evidence

Provider usage is authoritative. Preserve field presence, cache semantics and
completeness: Anthropic input excludes cached tokens; OpenAI prompt input
includes them. Local tokenization supplies attribution weights, not provider
usage or prices. A mixed counted/estimated span stays estimated. Re-derivation
must restore measurement pins; local tokenizer attribution is never an exact
provider measurement.

Standalone local inference is priced at operator-declared token rates. A
meter with none, and a subscription request, cost what the operator's
instance-wide pricing policy says (`Ixway.Pricing.UndeclaredPrice`,
ADR-0300): UNPRICED, `policy_zero` or `estimated_api_equivalent`, read at
settlement and recorded with the setting in the breakdown. Rows settled
before the policy keep their $0 `local_default` provenance. Declared prices
always win, and routing, quotes and System One read declared prices only.
Prices are effective-dated, provenance-bearing snapshots, never a fresh catalog
lookup that changes history. Missing meters, ambiguous translated usage or
incomplete attempt costs remain unknown/UNPRICED, never zero; a policy $0 or
estimate is a recorded operator choice, kept apart from declared prices and
out of savings. Subscription API-equivalent cost is a counterfactual unless
the policy records it as an estimate; a fixed-fee allocation is a different
quantity. Hardware marginal power, utilization-amortized and saturated costs
are distinct and require their own allocation evidence.

Ordinary key budgets are soft recorded-spend checks with a tokenizer-free
preflight estimate. Missing prices contribute no estimate, and a missing output
cap contributes no output allowance. Concurrent work, estimate error and
cross-node propagation can exceed the budget. This is separate from a verified
provider-enforced dollar bound; an admitted request is not proof of priced or
reserved spend. See [key limits](configure/access.md#key-limits).

Quotes, provider-bound guarantees, eligibility and actual dispatch are different
facts. An approved route price freezes what a request is charged, and each
request records its baseline and methodology; mechanism-level savings are
diagnostic. Savings net Ixway's own inference overhead and never count a
ledger ID twice. The gateway creates no savings-share agreements or
statements ([ADR-0303](adr/architecture-decisions.md#adr-0303)); those an
earlier release recorded stay verifiable. See [route economics](route-economics.md).

Extraction needs its configured backend; session and ephemeral analysis have
additional independent consents. Fingerprint contribution and private analysis
are separate consents. Model/tokenizer revisions are immutable hashes; an empty
keyword override does not disable a deep-merged configuration. Internal Lemieux
sessions use Ixway's explicit retry, transport and budget options; library
defaults do not set host policy. Oban retry is distinct from provider retry.

## Validation and operation

`mix precommit` is the ordinary final gate; [testing](testing.md) explains focused
iteration, owned database namespaces and the additional peer/upgrade/benchmark
checks. Compile in `MIX_ENV=test` while a dev gateway runs: writing its dev build
can kill live processes, and a half-saved source/config can interrupt proxying.
A dev `mix` task that boots the app may also claim real Oban jobs; use in-process
APIs for live maintenance or a task that explicitly disables queues.

Observation changes need `mix ixway.audit` on actual authorized traffic as well
as fixtures. A timed-out, partial or resumed historical audit is not a fresh
complete pass. Source, socket fixtures, browser interaction, deployed peers,
provider compatibility and model quality establish different things.

Metric names are compatibility surfaces. Added TTFT includes client-body reads;
relay timing includes client backpressure. Performance claims name the fixture,
host and measurement boundary. A benchmark gate needs a demonstrated failing
control; warm memo/shaping and stub-bound router lanes do not measure cold model
inference, arbitrary strategies or production capacity. Publish only the
snapshot in [performance](performance.md), with its limitations.
