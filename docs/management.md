# Single-installation management

The OSS core serves one organization. External management is optional and has no
phone-home path. Its contract schema is served at
`/conformance/v1/management-contract.json`; installed capabilities require
authenticated `GET /internal/management/v1/capabilities`.

The management connection requires direct TLS or proxy re-encryption. Forwarded
protocol headers do not prove transport security, and browser-authentication
trusted-proxy settings do not authorize cleartext management. The compiled
test/development loopback exception is unavailable in production. Deny this
namespace at public ingress; TLS does not replace scoped service assertions.
See [ADR-0236](adr/architecture-decisions.md#adr-0236).

## Initialization and recovery

Managed mode advertises `managed_policy: 1`. The complete setting/operation
classification is in `Ixway.ManagedPolicy` and exposed by the admin catalogue.
Deployment-owned settings ignore previously stored overrides and accept no local
write/reset, including internal-source labels. Configure them through deployment
environment/config files. `IXWAY_MANAGED_SETTINGS` accepts a JSON object of at
most 65,536 bytes containing deployment-owned setting keys and typed values.
The installation boot barrier validates and normalizes every entry before
consumers start; unknown keys, customer-owned keys and invalid values stop boot
without including submitted values in the error. These values supply deployment
defaults (reported as `source: default`); individual setting environment variables
retain precedence. Use credential references, never credential values, in these
documents. Equivalent release configuration is
`config :ixway, Ixway.ManagedPolicy, settings: %{...}`. Changes require restarting
every node with the same deployment configuration.

Topology, network destinations, credential references,
retention durations and resource ceilings are reserved for the initial managed
policy. Customer connection provisioning requires its own constrained API.

Platform usage keeps two customer-owned permissions: local collection and
maintainer sharing. Its endpoints, logical domain, export floor and retention
settings are deployment-owned and shown read-only, so the customer can inspect
the destinations and limits and disable either control. The receiver credential reference
is deployment-owned and hidden. It resolves only an export-purpose credential;
deployment credentials are eligible only for the fixed managed destination.
Personal exclusions further reduce collection. See
[platform usage](configure/data-and-privacy.md#platform-usage).

Ownership, membership admission and recovery are external in this mode. Local
roles below owner, project access, disclosures and further local restrictions
remain local. The legacy `IXWAY_ADMIN_TOKEN` cannot authenticate a managed
installation; use named credentials with explicit permissions/current custody for
customer administration and the scoped signed interface for external management.
Deployment secrets must use the `deployment.` name prefix or remain outside the
operator store. Unqualified webhooks and deployment maintenance are refused.

Optional `IXWAY_MANAGEMENT_PORTAL_URL` and `IXWAY_MANAGEMENT_PORTAL_ORIGIN` provide
a fixed **Organization portal** link. Both use HTTPS; origin contains no path
beyond `/`, and the URL's path consists only of slash-separated letters, digits,
hyphens and underscores. Query, fragment, userinfo and encoded paths are refused.
No customer parameter controls either value. Invalid/missing values hide the link.
See [ADR-0232](adr/architecture-decisions.md#adr-0232).

Migrate a fresh database before starting the release. Write a private, mode-0600
JSON file at `/run/secrets/ixway-installation.json` containing `installation_id`
(canonical UUID) and `bootstrap_token`
(at least 32 random bytes encoded as unpadded base64url). Run
`Ixway.Release.initialize_installation()` through the release's
deployment-only `eval` entry point. Remove that file from the initializer after
handing the token to the scoped provisioner. The application must boot with the
same `IXWAY_INSTALLATION_ID`. Calling the initializer again with the same ID and
token is safe; it does not renew the one-hour bootstrap expiry. A different ID or
token, a populated database, or ordinary standalone mode refuses the bind.

The guard runs before clustering, caches, background jobs and HTTP. Restore
preserves the installation identity and deduplication records. Never repurpose a
restored database by changing its expected ID. Expired unconsumed bootstrap needs
an audited deployment recovery procedure; no unauthenticated HTTP reset exists.

POST `/internal/management/v1/bootstrap` with `Authorization: Bearer <bootstrap>`
and the `bootstrap_request` schema. Select explicit issuer, service subject,
public verification keys and scopes. Never upload a private or symmetric key.
Identical retries return the committed receipt; a changed payload under the same
operation UUID conflicts. This binds trust only: owner identity, OIDC and external
eligibility are separate gates. Do not expose a hosted customer
installation based on the trust-binding result alone.

## Managed storage restore

`storage_restore_fence: 1` advertises `Ixway.Installation.Restore.run/1`, a
deployment-only offline contract. It is not an HTTP command or a running-node
RPC. Stop every previous writer and reserve a strictly newer authority epoch
in an independent deployment authority before using a restored database. The
core cannot prove that remote writers stopped or detect an unannounced storage
rollback by itself.

With the repository available and Ixway stopped, pass a version-1 binding
containing exactly
`version`, the original `installation_id`, a canonical UUID `operation_id`,
positive `authority_epoch` and `placement_generation`, and current public
`trust` in the bootstrap trust shape. The binding is capped at 16 KiB. The epoch
must advance; placement generation cannot decrease. The configured installation
ID/mode must match, and neither the application nor an outer transaction may
be running. Module docs and `Ixway.InstallationRestoreTest` own the exact schema
and refused cases.

One synchronous transaction revokes restored inference, telemetry and platform
credentials, clears sessions, pending login/invitation authority and local
grants, resets local factors/roles/disclosures, and clears cached managed
eligibility/ownership. Local accounts remain suspended. Application data, usage
evidence and permanent owner-grant tombstones survive. An identical operation
returns its receipt without invalidating credentials issued afterward; a
conflicting payload is refused.

Before boot, set `IXWAY_INSTALLATION_ID`, `IXWAY_AUTHORITY_EPOCH` and
`IXWAY_PLACEMENT_GENERATION` from that independent deployment record on every
node. The optional epoch/generation pins make boot reject mismatched database
counters; the ID alone cannot detect a rollback within the same installation.
Then publish fresh external eligibility and explicit ownership, reconcile the
committed receipt and reissue only current credentials/grants. This helper does
not qualify provider cancellation, external custody recovery or the deployment's
RPO/RTO. Standalone restores need their own current-access reconciliation.

## Service assertions

`management_trust: 2` supports the original four-field v1 trust object and an
explicit v2 object, `{"version":2,"principals":[...]}`. Each of at most eight
principals contains exactly `issuer`, `subject`, `keys` and `scopes`, with the
same v1 bounds (four public keys per principal). Issuer/subject pairs and public
key material are unique. Rotation keys belong to their existing principal;
they never add a subject. Bind runtime, directory/authority and usage services
independently. A signed scope claim can only narrow that principal's allowlist.
Existing v1 installations retain their original subject and receipt custody.
V2 receipts bind both issuer and subject, including when two issuers use the
same subject name. Negotiate this capability before submitting a v2 binding.

To migrate, rotate keys or remove a principal, reserve a strictly newer external
authority epoch and invoke `Ixway.Management.Trust.replace_from_deployment/1`
through the authenticated serving release's `rpc` shell. Pass exactly
`operation_id`, `installation_id`, `expected_epoch`, `authority_epoch` and public
`trust` (at most 32 KiB overall). This deployment-only operation has no HTTP
endpoint and accepts no service assertion as deployment authority. It compares
the current SQL epoch and records an immutable receipt in the same transaction.
An identical current retry returns its receipt; a superseded retry cannot adopt
old trust. All nodes need fresh authority challenges after the committed
replacement. Update any deployment epoch pins before their next boot. Every
management command rechecks primary SQL trust; removed keys and principals
cannot retain command authority through a cached token or old operation receipt.

Use compact JWS with `alg: ES256`, an allowlisted `kid` and
`typ: ixway-management+jwt`. The core holds only public P-256 verification keys.
Claims are `iss`, `sub`, exact string `aud: urn:ixway:installation:<UUID>`, integer
`epoch` and `generation`, integer `iat`, `nbf`, `exp`, bounded string `jti`, and an
array `scope`. Epoch and generation must match storage exactly. Expiry is at most
60 seconds after issuance, with five seconds of future issuance clock allowance;
expiry and not-before have no grace. Scopes must be a subset of the bound trust.

Discovery and receipt endpoints use `capabilities:read` and `operations:read`.
Directory binding/revocation uses `directory:write`. The declared
`authority:write` scope controls the managed eligibility contract below.
`runtime:read` and `runtime:write` independently grant the node lifecycle
contract. Existing trust scopes grant neither automatically.

Write assertions also carry `operation`, `jti` equal to the operation UUID, and
lowercase-hex `request_sha256`. Hash deterministic UTF-8 JSON: sort object keys by
UTF-8 bytes recursively, preserve array order, use compact JSON escaping, allow
strings/integers/booleans/null, and reject floats and atom keys. For example,
`{"z":[true,null],"a":{"b":1}}` normalizes to
`{"a":{"b":1},"z":[true,null]}`. Maximum command body is 32 KiB. Clients must
retain the exact normalized business request across retries.

GET `/internal/management/v1/operations/<UUID>` with current authority returns up
to 100 receipts for that service subject, including previous epochs. Each names
its epoch, kind, normalized request hash and committed result. Bootstrap receipts
are also visible to the current trusted service. More than 100 matches requires
explicit reconciliation, never truncation. Missing receipts do not prove an
external provider effect did not happen; these core receipts cover local commits.

## Node pre-stop drain

Capability `runtime_lifecycle:1` provides authenticated GET
`/internal/management/v1/runtime` (`runtime:read`) and POST
`/internal/management/v1/runtime/drain` (`runtime:write`, operation
`runtime.drain`). Read the node's `node_instance` first. Send exactly
`operation_id`, that `node_instance` and an absolute integer `deadline_ms`.
The deadline must be future and no later than the configured drain timeout
(25 seconds by default, never more than 120 seconds). Retain its original
UUID, bytes and deadline across retries. A different boot refuses the command.

The write commits an immutable intent before starting node-local work. Its
`committed` response does not attest completion. Poll the exact node until
the same operation and incarnation report `phase: complete` and `complete: true`.
The node closes new gateway admission, pauses only its own job queues, waits
for admitted requests and running jobs, drains a configured usage policy and
checks observation processing and durability separately. Near the fixed deadline, long gateway streams receive the
existing in-band drain cancellation and get the remaining time to settle.
A usage policy must implement the optional `drain/1`
callback to attest its own custody; no policy needs no callback. Unknown
queues, a failed flush, a crashed worker or timeout report `unconfirmed`,
never an empty backlog or successful drain. There is no resume command.

This is distinct from the best-effort SIGTERM drain: pre-stop closes admission
and reports completion while HTTP and storage remain available. Child restart
cannot reopen admission or replace its identity/deadline; lost local state stays
unconfirmed. Process or task termination still requires independent orchestrator
evidence. A completed drain does not settle unknown provider usage or authorize
deletion of retained storage. Keep siblings serving and preserve all accounting
and recovery holds. The trusted release API `Ixway.RuntimeLifecycle` exposes
the same per-boot primitive to self-hosted deployment tooling.

## Observation durability

A completed HTTP response (including terminal SSE usage and `[DONE]`) acknowledges
provider delivery, not durable observation. Standalone OSS emits observations to
an in-memory pipeline; a SIGKILL, OOM or host failure can lose already acknowledged
responses before Writer commits their ledger rows and receipts. There is no
synchronous crash-safe accounting promise on this default path.

After restart, a healthy chain verifies rows that exist. A new boot's processing
barrier or even a confirmed zero/new-epoch durability cohort cannot establish
coverage for responses from the old boot. Reconcile independently retained client
request IDs and asserted sessions against ledger/receipt IDs across that boundary.
An absent acknowledged ID remains lost/unknown; do not create a zero-usage row,
assume zero cost or use a clean stored chain as a financial completeness claim.
The deterministic HTTP/abrupt-VM regression and separate graceful-drain control
live in `test/ixway/observe/durability_cluster_test.exs`.

Deployments requiring custody before execution must separately implement and
qualify [optional dispatch custody](#optional-dispatch-custody): durable storage,
fencing, crash recovery and conservative reconciliation of uncertain executions.
That extension does not turn ordinary response delivery into settlement proof.

When a batch witness fails, the durability result retains a bounded failure
reason, including plan failure, checkout timeout, SQL failure or verification
failure. Later successful batches add confirmed coverage while the original
unknown coverage remains held. Capture-off cohorts use the independent
ledger and receipt witness without querying capture partitions.

Search node logs for `IXWAY_DURABILITY_WITNESS` to correlate a failed probe
with the coverage epoch and batch size. SQL diagnostics include the probe
budget, elapsed time, checkout/query/decode timings where supplied by the
driver, and SQLSTATE when available. Counts and capture mode describe the
failed chunk. Driver timings may omit preparation or a failed stage. Use
wall time and SQLSTATE alongside them. Warnings are limited to one
per phase and reason per minute in the reporting process. A later warning
reports how many repetitions it suppressed.

Capability `observation_durability:1` adds GET
`/internal/management/v1/runtime/durability` with `runtime:read`, current
installation authority, TLS and `no-store` responses. Poll the exact node and
match its operation and `node_instance`. The original runtime status shape is
unchanged: `observations_flushed` means processing completed, including failed
envelopes. Only `complete: true` with `durability.status: confirmed` is the
stronger pre-stop proof. Before a drain, `durability` is null.

The release API `Ixway.Observe.durable_sync(timeout)` returns `{:ok, proof}`
only for a quiesced, fixed cohort. Admission must already be closed and every
gateway handler must have left. The proof binds the node's emitted and accepted
high-water marks and a random writer coverage epoch. It independently witnesses:

- Ledger custody by idempotency key and authenticated key/project attribution.
- Usage receipts, when enabled, by matching canonical payload/digest and ledger
  hash. These are observation receipts, not downstream billing acceptance.
- Raw captures, when enabled for that request, by one applicable capture row,
  policy-applicable body columns and existing chunk references. This is metadata
  coverage, not decompression, full byte-fidelity or historical export coverage.
  Oversize bodies and disabled capture remain subject to their existing policies.

The final fence checks primary PostgreSQL WAL flush, database identity and
timeline with `fsync` and full-page writes enabled. It does not qualify the
storage hardware, backup recovery, replication lag or a database failover.
Duplicate observations may confirm against the same already committed ledger
and receipt; counts describe observations, not distinct rows. Optional derived
storage is explicitly `not_covered`; its failure-event count remains visible.

Known drops report `loss`; failed probes, missing captures/receipts, changed
cohorts, missing pipeline stages, writer restarts and counter resets remain
`unconfirmed`. Unknown expectations are null, never reconstructed as zero.
Evidence is bounded for a node's boot and a capture's three-day insertion
window. After a discontinuity, use an independent stored-row audit and recovery
procedure; retrying the API cannot erase the uncertainty. Neither processing
completion nor this proof authorizes deletion or settles provider invoices.

HTTP 401 means invalid authority, 404 disabled or missing, 409 conflicting state,
422 invalid input and 403 missing TLS. A client source with more than 60
unauthenticated requests in five minutes receives 429 `rate_limit_error` with
`retry-after` until the window ends, before any assertion is verified. Errors use the standard Ixway envelope
(`error.type`, `error.message`, optional
`error.details.reason`). This also applies to malformed bodies rejected before
the controller. OpenAPI inventories the routes and their separate service credentials.
Successful writes say `committed`; an infrastructure consumer must separately
observe provider readiness. Unknown
required capabilities refuse activation. Public ingress must deny management,
deployment-control, metrics and debugging routes. Private networking supplements
authentication and never replaces it.

## External identities and OIDC

The `external_identity: 1` capability adds two signed commands:
`POST /internal/management/v1/directory/bind` (`directory.bind`) and
`POST /internal/management/v1/directory/revoke` (`directory.revoke`). Their exact
schemas are in the public contract. Binding takes a permanent directory ID,
issuer, subject, client ID, contact email, `expected_revision: 0` and explicit
`initial_owner`. Owner bootstrap requires an empty user table. Every later
binding starts as a member. Binding conflicts or an existing contact email
require reconciliation. A retry uses the same operation UUID and payload.

Revocation requires the current binding revision. It permanently suspends the
account, removes its browser sessions and proofs, and leaves a tombstone.
It can deny the final owner for a security incident; it does not transfer
ownership. No reactivation or email-based recovery API is provided. Do not use
revocation for a temporary hosting suspension, which needs the separate
installation eligibility contract.

Configure the OIDC issuer, client, origin, callbacks and trusted MFA ACRs as
described in [Organization sign-in](organization-sign-in.md#configure-oidc). The
same session rules apply; managed sessions additionally require current
external eligibility. See [ADR-0230](adr/architecture-decisions.md#adr-0230).

`IXWAY_OIDC_LOCAL_HTTP=true` is accepted only outside production and only for
loopback/localhost fixture addresses. Keep management behind private ingress.
The signed directory binding transport requires initialized managed mode.
Standalone deployments can enable [interactive enrollment for existing local accounts](organization-sign-in.md#standalone-organization-sign-in). OIDC does not add public self-registration or organization selection.

## SAML broker rehearsal

This check exercises the [SAML broker setup](organization-sign-in.md#connect-a-saml-identity-provider-through-an-oidc-broker)
from a source checkout.

Run the optional interoperability check from a checkout with the project's
Elixir toolchain, Python 3, Node 24 or newer, Chrome, OpenSSL and local Docker.
Prepare the test build, then run the rehearsal:

```sh
MIX_ENV=test mix deps.get
MIX_ENV=test mix assets.setup
MIX_ENV=test mix assets.build
scripts/qualify-saml
```

Use `--context NAME` for another local Docker socket or `--chrome PATH` for a
Chrome executable. The command creates its own PostgreSQL, Keycloak and
SimpleSAMLphp containers, credentials, signing keys and Chrome profiles. Every
published port binds to loopback. Allow time for the first image pull and fresh
30-second authenticator codes.

Chrome converts an existing local owner through a signed SAML response and a
required broker OTP. A separate local owner proves recovery access before the
deployment requires company sign-in. The IdP then starts signing with a new
key. The broker must refuse it until trust changes, accept the new key afterward,
and refuse the retired key. The command restores a populated PostgreSQL dump
into a second database. Before that restore, Chrome verifies that a reactivated
local account is refused and a new member admitted by exact broker subject
can sign in without relaxing enforcement. On the restored database, Chrome
verifies the original company binding and the designated owner's password and
authenticator while the IdP is offline. The operator rolls back company-only
enforcement, suspends the owner and performs an audited recovery. Chrome
verifies the recovered owner again. Successful completion removes the
containers, network, volumes and credentials.

This rehearsal exercises the specified software, loopback transport and a
broker-held second factor. Validate production TLS, actual metadata delivery,
signing-key overlap and MFA mappings with your own identity provider. Before
reopening a restored deployment, reconcile policy and any revocations that
occurred after its backup.

## Managed eligibility

Managed mode starts closed, including after a restart. The `managed_authority: 1`
capability requires `authority:write` for GET `/internal/management/v1/authority/challenge`
and POST `/internal/management/v1/authority` (`authority.publish`). Request a
challenge directly from each node, record issuance before reading current primary
authority, then publish a complete snapshot to that same node. Do not put these
operations behind a load balancer without node affinity. The contract schema defines
every field; missing principals deny access and the maximum is 128 principals.

The local lease ends no later than 55 seconds after challenge creation or the
original external expiry minus five seconds, whichever is earlier. A command may
commit but miss activation if its challenge expired or a newer command won.
Its receipt then proves only the durable write. Obtain a new challenge and read
current authority again; never retimestamp/retry a cached eligibility snapshot.
The latest watermark persists across restarts. Lease receipts are kept for at
least 24 hours; directory and other business-operation receipts remain permanent.

Eligibility intersects all local roles, grants, account state, credential custody
and expiry. A principal's membership generation and account session epoch cannot
decrease. Membership removal or a new incarnation clears old local grants,
disclosures, sessions and personal/service credentials. Rejoining requires new
explicit local grants and custody. The last eligible owner's removal quarantines
all access; no automatic owner promotion or recovery is implied.

Ordinary lease expiry denies new requests and browser access. Already admitted
HTTP inference can finish within a 15-minute total deadline. An observed security
revocation cuts streaming, buffered and typed System One requests and records a
gateway-owned interruption. Billing-only inference denial can leave remediation
browsing available. Restarting an authority process cuts its registered requests.
Provider-native batch cancellation/acknowledgement and actual IdP disable delivery
have separate bounds. Qualify the final clocks, network, directory cadence and
deployment under load before declaring an end-to-end revocation SLO. See
[ADR-0231](adr/architecture-decisions.md#adr-0231).

## Larger directory manifests

Capability `authority_manifests: 1` adds a separate paged contract supporting
1,024 individually bound principals. The original `managed_authority: 1`
publication remains limited to 128; neither a larger HTTP client population nor
more nodes increases either directory bound. Negotiate the manifest capability
before using its routes. Unsupported installations refuse those operations.

All new routes are under `/internal/management/v1/authority/manifests`, require
`authority:write`, TLS and the ordinary immutable signed operation/body binding:

- POST `/pages` (`authority.manifest.stage`) accepts the closed
  `authority_manifest_page` schema. Each immutable page has at most 64 principals;
  at most 16 pages form a projection. The complete canonical projection is at
  most 512 KiB. Every request remains limited to 32 KiB.
- POST `/publish` (`authority.manifest.publish`) accepts
  `authority_manifest_request`: the ordinary fresh node challenge, lease times,
  eras, revision, security/inference eligibility and explicit ownership, with
  `manifest_sha256` replacing the principal array.
- POST `/discard` (`authority.manifest.discard`) releases cached projection
  bytes using `authority_manifest_discard`. It does not change an already
  adopted lease or erase its operation receipts.

Hash the canonical object containing exactly `installation_id`,
`authority_epoch`, `placement_generation`, `revision`, `page_count` and the
complete ordered `principals` array. Each page repeats that binding and the
lowercase SHA-256 plus its zero-based index. Pages may arrive out of order.
Contradictory metadata/content, duplicate principals, a missing page, a foreign
era or a mismatched complete hash cannot grant partial authority. Owner grants
remain separate, signed lease fields under the existing ownership contract;
directory membership cannot promote an owner. The durable watermark binds the
complete projection and these eligibility/ownership fields at that revision.

There are four staging/cache slots per installation (at most 2 MiB of canonical
projection bytes plus metadata). A slot expires 24 hours after its first page;
later pages and retries do not renew it. Staging removes at most four expired or
foreign-era slots per command. Discard superseded slots after every intended
node has adopted its own lease. A full cache refuses new staging. Permanent
stage/discard receipts survive cleanup; high-frequency lease receipts retain
the existing 24-hour policy. A historical stage receipt cannot reconstruct a
discarded or expired projection.

Staging never refreshes source authority. For every node publication, obtain
that node's fresh challenge, read current primary directory authority and verify
the complete manifest still describes it, then sign the small lease. A cached
projection cannot extend an expired lease, import a sibling's deadline or
survive a replacement boot's challenge. Installation locks serialize competing
publishers; adoption and omission/revocation effects commit together before
local activation. Bindings and generations are rechecked from primary SQL.
Gateway admission still reads only the finite local projection.

## Explicit managed ownership

Discover `managed_ownership: 1` before publishing `ownership` with an authority
snapshot. The object contains a positive `revision` and `grants`, each with a
canonical UUID `grant_id`, bound `directory_id` and positive `membership_generation`.
Both the grant ID and directory ID must be unique in the set. The first publication
latches the contract; subsequent publications must include ownership. The normal
32 KiB management request limit also applies to the combined projection.

Ownership revisions cannot decrease or reuse a revision for another desired set.
A missing, ineligible or offboarded grant is permanently revoked. Reusing its ID,
even at a higher revision, cannot promote anyone. An explicit new grant may restore
ownership only for a current eligible incarnation and an active local account.
It never restores disclosures, project grants, sessions or credentials removed by
offboarding. A local suspension remains effective.

The authority receipt includes `ownership.revision`, `effective_grants` and
`access_changed`. Require the intended effective grants before committing a
transfer externally, then publish the final desired set and reconcile its receipt.
A publication can safely remove the last owner: eligibility closes until explicit
recovery. Ordinary transfer may retain a brief deliberate overlap of owners.
The external service owns request authorization, recent authentication, approvals,
placement inventory, reconciliation and recovery proof.

Upgrade the provider before enabling this consumer. After ownership is latched,
an older consumer is refused; an older provider binary is unsafe and is not a
supported rollback. Forward repair or a coordinated coherent restore must preserve
the grant tombstones. See [ADR-0233](adr/architecture-decisions.md#adr-0233).

## Federated connection policy

Discover `federated_session_policy: 1` before sending a `directory:write`
assertion for `directory.policy` to POST
`/internal/management/v1/directory/policy`. Its exact request and receipt shapes
are `identity_policy_request` and `identity_policy_result` in the contract.
An expected revision fences concurrent writes; the permanent operation receipt
reconciles a lost reply. Every change invalidates OIDC sessions, proofs and
pending callbacks, including a change back to optional mode.

The policy defaults to optional at revision zero. Required mode accepts only a
verified `identity_provider` matching the selected connection and an `auth_time`
at least as recent as the policy change. The issuer must derive the connection
claim from the authentication session, never a mutable profile attribute. The
deployment may set `connection_parameter` in OIDC configuration for navigation;
the controller supplies that hint from stored policy and ignores browser
overrides. A hint alone never authorizes a login.

This is authentication policy for one installation. It does not change local
RBAC, grant membership, link accounts by email or revoke API keys. Offboarding
still requires the managed eligibility/directory contracts above. A consumer
must verify its actual broker's provenance, linking and recovery before requiring
a connection. Policy restrictions must survive a coherent restore; downgrading
to a provider that ignores this policy is unsupported. See
[ADR-0237](adr/architecture-decisions.md#adr-0237).

## Optional dispatch custody

Discovery capability `usage_dispatch_custody: 1` identifies the optional
`c:Ixway.Gateway.UsagePolicy.commit_dispatch/2` boundary. A configured deployment
can commit payload-free custody after local reservation and before downstream
execution. Anything other than `:ok`, including an exception or exit, refuses
execution. Core adds no database request or recovery implementation. Existing
providers without this callback and standalone installations keep their behavior.
The integration owns its durability, fencing, latency and conservative handling
of commits with uncertain execution. See
[ADR-0239](adr/architecture-decisions.md#adr-0239).

### Workload windows

`runtime_metrics: 1` advertises `GET /internal/management/v1/runtime/metrics`,
protected by `runtime:read`. Sampling is disabled by default. Before returning a
window, an explicitly enabled sampler must complete two consecutive Linux cgroup
and database probes about 30 seconds apart. A missing/reset CPU counter, failed
SQL probe, delayed window, restart, future timestamp or sample older than 45
seconds returns 503; it never returns an invented idle measurement.

Operators enable `Ixway.RuntimeMetrics` with an immutable `profile_id`,
`cpu_budget_millis` and `memory_budget_bytes`. These are the limits independently
applied by the orchestrator, not limits this sampler enforces or measured capacity
for that profile. The response binds the installation and exact BEAM boot to its
window. It contains normalized cgroup CPU/memory utilization, current admitted
requests (including queued bodies and streams), settled request rate, BEAM run
queue, observation backlog, due/executing durable jobs and mean SQL pool queue
milliseconds. The job backlog covers the installation's shared database; it is
not a claim that every job belongs to this node. Cgroup readings cover the task's
visible cgroup, which must be qualified against the deployment's actual limits.

Counters are coalesced locally. SQL and filesystem probes run in the background,
with a short database timeout, rather than on gateway requests. No provider
content, SQL text, credentials or arbitrary process inspection is exposed.
Workload diagnostics never authorize quota, billing, release of uncertain work,
or recovery. Qualify useful throughput with the real observation pipeline and
capture settings before using a workload envelope to select replica counts.

`scoped_runtime_metrics: 2` advertises
`GET /internal/management/v2/runtime/metrics`. It uses the same opt-in sampler
and `runtime:read` service assertion. The assertion signs the caller's authority.
The response is JSON over TLS with `Cache-Control: no-store`. Existing consumers
can continue to request the v1 window during a rolling upgrade. A consumer
discovers v2 before switching each replica to the new route.

The response contains `schema_version`, `installation_id`, and three scopes.

| Scope | Identity and measurements |
|---|---|
| `boot` | `node_instance` identifies this BEAM boot. `observed_at_ms` is Unix time in milliseconds. `window_ms`, `rps`, `cpu_permille`, and `sql_queue_ms` describe a completed local window. `sql_queue_ms` averages observed primary-pool checkouts on this boot. `memory_permille`, `beam_memory_bytes`, `beam_process_count`, `run_queue`, `streams`, and `observation_backlog` describe the latest local sample. `profile_id`, `cpu_budget_millis`, and `memory_budget_bytes` are deployment declarations. |
| `database` | `database_instance` identifies the sampled database and PostgreSQL server incarnation. Its `observed_at_ms` is Unix time in milliseconds and `job_backlog` counts due or executing work across that database. Polling several serving replicas can return the same database-wide gauge. Use the latest gauge for the active database incarnation. During a PostgreSQL restart or failover, older frames may still refer to a prior incarnation. |
| `tenant` | Always `null` on the installation-scoped route. Tenant operators use the separately authorized route below. |

A present value of zero represents a measured zero. Missing Linux cgroup probes,
SQL checkout measurements with no samples, and missing or reset counter windows
are `null`. A failed database poll leaves the `database` scope `null` and the
boot probe can still contribute. A sampler restart needs two consecutive samples
for rates, and a BEAM replacement has a new `node_instance`. The route returns
503 before its first sample, while disabled, or when the latest sample is from
the future or more than 45 seconds old. Unmanaged standalone installations
continue to have the management API disabled.

### Tenant runtime diagnostics

The management contract advertises optional `tenant_runtime_metrics: 1` for
`GET /internal/management/v2/runtime/metrics/tenant`. An installed composition
calls the endpoint through `IxwayWeb.SharedRuntimeIngress.call/4` with its trusted
adapter and the `:runtime_read` purpose. The adapter binds a current
`runtime:read` service assertion to the verified tenant destination, cell,
boot, storage era, authority epoch, and placement generation. The route accepts no scope selector and requires
TLS on the originating connection. An installation-scoped assertion cannot
establish a tenant binding. Standalone startup supplies no tenant route binding
or sampler. This capability describes the tenant diagnostic contract, independent
of a deployment's wider shared serving and retirement qualification.

The response has `schema_version: 1`, `cell_id`, `node_instance`, the exact
`tenant` identity and fences, an `observed_at_ms` Unix timestamp, and two
tenant database gauges under `routing`. `control_rows` and `tariff_imports`
count rows visible in the converted routing tables. A measured zero is `0`.
A gauge with more than 10,000 rows is `null`. These are point-in-time counts,
so they carry no rate window. A replica can report the same tenant data from the
same database. Use the freshest matching assignment when polling replicas.
Boot and whole-database measurements remain on the installation-scoped route.

Trusted compositions run `Ixway.SharedRuntime.TenantMetrics` with a fixed cell,
boot and maximum number of assignments. Schedule probes off-path with fresh
`runtime_metrics_sample` contexts and the restricted PostgreSQL query role.
The sampler checks row-level security and uses a short bounded query. Reads use
the precomputed sample and recheck current authority before replying. Missing,
unavailable and stale samples return 503. If sampling stops, the previous
sample expires after 45 seconds. A new boot, assignment, era, epoch or
placement needs a fresh sample. Deployments can discover the optional contract
and retain their existing v1 and v2 workload readers during rolling upgrades.

### Tenant query policy

The shared read listener serves
`GET /internal/management/v2/configuration/query-policy` after the operator
policy storage conversion. The trusted adapter must verify the original mTLS
peer, destination and current actor grant for `:query_policy_read`, then supply
the delegated SQL capability for that assignment. The listener also checks its
own cell and boot. The route takes no query parameters.

The response contains `schema_version: 1`, `tenant_id` and `settings` keyed by
the disclosure policy names. Each entry has a `revision` and a state of
`override` or `unset`. An override includes the validated stored value. An unset
entry retains its last revision after reset, or uses revision zero if it has
never been set. A consumer supplies its own trusted defaults. If SQL authority
or the policy cannot be verified, the endpoint returns 503.

Apply `priv/shared_runtime/query-policy-v1.sql` on the closed candidate
database under migration authority after installing the tenant authority SQL,
with the source installation mapped explicitly to its tenant. The conversion
requires a restricted reader login and a premigration recovery copy.
Audit history stays with the legacy installation tables. The serving login
reads the permitted policy keys and revision fields under forced row-level
security.

### Tenant inference key check and pending receipts

Set `:max_keys` on the shared read service to enable
`GET /internal/management/v2/gateway/key-admission`. The listener checks the
original peer and destination, the `:gateway_key_check` purpose, its cell and
boot, and one `x-ixway-key` header. A match returns 204. A missing or expired
projection returns 503. The route checks admission authority before any
provider dispatch is enabled.

A composition refreshes each assignment on each replica using a delegated
`:gateway_key_snapshot` scope. A successful refresh replaces that
assignment's authority. A database refresh failure discards it. A replica that has
lost its refresher can use its most recent snapshot for at most five seconds
from the start of that read, subject to earlier credential or scope expiry.
The read-only key-check projection covers ordinary legacy keys in active
projects. The inference listener below verifies its own routed credentials.

After converting the outbox, the mTLS
`GET /internal/management/v2/usage/receipts` route requires `:usage_receipt_read`.
It returns up to ten pending receipts with their original digests and tenant
identity. Missing authority or a digest mismatch yields 503. Acknowledgement,
issuance and settlement require their own scoped writer authority.

Install `priv/shared_runtime/inference-keys-v1.sql` and
`priv/shared_runtime/usage-receipts-v1.sql` under migration authority after
installing the tenant authority SQL. Convert a closed candidate and explicitly
map the single source installation to its tenant before adding assignments.

### Tenant ledger settlement

Apply `priv/shared_runtime/settlement-v1.sql` after converting projects, keys
and receipts on the closed candidate, before assignments exist. Use the
same source mapping and a separate restricted writer login. The conversion
retains the legacy ledger and receipt digests. Preserve the premigration
snapshot for rollback.

A trusted off-path consumer passes the original admission and prepared
metadata-only result to `Ixway.SharedRuntime.SettlementStore.append/5`
under a fresh `:request_settle` writer grant. Retain that exact input until
both ledger and receipt digests are confirmed. A retry can use a replacement
boot in the same tenant storage era. A changed result, a stale storage era
or a missing receipt remains unresolved. The transaction returns
the checkout before any other work starts. This contract covers the
ledger and receipt transaction. The composed gateway, capture and
derivation workers, and shared retirement proof have separate entry
and recovery contracts.

For preauthorized worker delivery, keep the request UUID stable across queue
retries. Pass the verified key admission, matching `:request_dispatch` grant,
chosen transport, authorized request and client connection to
`Ixway.SharedRuntime.AcceptedWork.relay/6`. The composition supplies its
tenant-aware model, spend, route and settlement preparation. A confirmed
claim permits one attempt. The primary must have fsync, full-page writes and synchronous commit enabled. If the writer is unavailable after streaming,
retain the returned connection and exact prepared result, then retry settlement
with the original admission. Never dispatch again to recover an unknown outcome.

Use `AcceptedWork.pending/4` with a fresh `:request_settle` grant to read
up to 100 unresolved requests and their original admissions in the same tenant
and storage era. Pass the last UUID to continue the scan. Reconcile each
with independently retained outcome evidence. A crash between claim and
egress can leave an unresolved request even if the provider received nothing.
Keep claims through retention and evacuation until duplicate delivery and
unknown custody have been reconciled. The public text-chat listener combines these custody rules with tenant policy and delivery enforcement.

### Shared text-chat inference

A trusted composition can boot `{:shared_inference, options}` and serve
`POST /v1/chat/completions` on its mutual TLS listener. Each request supplies
a bearer inference key, a canonical UUID in `Idempotency-Key`, an explicit
model, text messages and one positive `max_tokens` or `max_completion_tokens`.
Reuse that UUID after a lost response. The `x-ixway-request-id` response header
identifies the tenant-specific ledger entry. The same client UUID on a sibling
destination has its own ledger identity. The listener forwards admitted bytes to
the route's exact HTTPS origin. Each tenant supplies its own provider secret
through the trusted adapter. A repeated accepted UUID cannot dispatch twice.

On a closed candidate, convert projects, keys, receipts and settlement in the
order above. Install `priv/shared_runtime/inference-identities-v1.sql` and call
`ixway_scope.convert_inference_identities(source_installation, destination_tenant)`
under migration authority with legacy writers fenced. This maps native users,
project grants, applications, external bindings, managed principals and owner
grants to their original tenant. Each fresh tenant needs a separately provisioned
`inference_organizations` row with its logical source installation and mode.
Then apply `priv/shared_runtime/inference-v1.sql` in one transaction. Grant the restricted reader execution on
`ixway_scope.inference_snapshot(integer)` and
`ixway_scope.witness_inference(uuid,uuid)`. Grant the separate writer execution
on `ixway_scope.admit_inference(uuid,uuid,uuid,uuid,bigint,integer,integer,bigint)`
and `ixway_scope.fence_inference()`. Keep the tables and provisioning authority
private. Grant both logins execution on `ixway_scope.inference_lineage()` and
`ixway_scope.inference_role_ready(boolean)`. Use dedicated inference logins.
Startup checks the required table and column grants, forced row policies,
views, sequences and callable security-definer functions across application schemas.
Extra privileges granted directly or through `PUBLIC` close admission at startup.
At enrollment, read `ixway_scope.inference_lineage()` under deployment authority
and retain it with the placement outside the serving database. Supply that value
as `database_lineage` to every boot for this placement. Both pools must match it.
The identity changes on a primary restart, promotion or logical restore. Each
tenant storage era also records its original database incarnation when its first
route is provisioned. Restoring a snapshot closes its copied routes, including
after an operator updates the physical connection. Reconcile earlier accepted
work and spending from independent evidence before issuing a fresh placement,
a higher tenant storage era and credentials. With the serving logins closed, the
provisioning owner explicitly records that higher era for the tenant in `ixway_scope.inference_eras`.
Normal route updates cannot enroll an era on restored storage or reuse a copied
native key allocation. Preserve unresolved claims and the source backup. Install a route
for a fresh native inference key with its exact tenant,
storage era, project revision, credential version, backend/model, provider
origin and credential reference, input/output rates, spend allocation and
expiry. Existing claim or ledger history requires reconciliation before a key
can enroll. The serving roles cannot provision or replenish grants.

Supply the compiled adapter, `cell_id`, `boot_id`, `max_assignments`, `max_keys`,
`max_inflight_per_tenant`, `database` (reader), `writer_database` and `listener`
(IP, port and certificate, key and client CA files). An optional top-level
`cacertfile` trusts a private upstream CA. Refresh each assignment off-path
with `Ixway.SharedRuntime.KeyAuthority.refresh/1` and an `inference_snapshot`
binding more frequently than its five-second lease. The ingress adapter
verifies the peer and destination and binds the actor to
`{:gateway_key, key_id, credential_version}` under `gateway_inference`.
For a managed organization, the compiled adapter must also verify current
external security and inference eligibility for the original boot. Resolve
`{:managed_key_eligibility, ingress, key_id, actor}` under `managed_key_eligibility`.
A personal or service credential requires `{:managed_member, native_user_id,
membership_generation}`. A system credential requires `{:managed_system,
key_id, credential_version}`. The proof binds the original tenant, audience,
era, boot and expiry. Revalidate it during delivery and withdraw it when
eligibility changes. The database independently checks native custody, project
access, external binding and membership generation. A suspended personal owner
loses inference. A suspended service custodian retains an otherwise eligible
application key. An unowned legacy credential requires standalone mode.
The adapter resolves the exact route's provider credential and independently
delegates `request_dispatch` and `request_settle` for the original admission.
The latter can finish accepted work after the client loses access.

On the inference listener, a separately authenticated management client can
read `GET /internal/management/v2/capabilities` with `capabilities_read`.
The response gives the tenant, storage era, cell, boot and supported contract
versions. For receipt delivery, grant the reader execution on
`ixway_scope.pending_inference_receipts()` and the writer execution on
`ixway_scope.acknowledge_inference_receipts(jsonb)`. With `usage_receipt_read`,
`GET /internal/management/v2/usage/receipts` returns up to ten unacknowledged
inference receipts for the current era. Submit up to 50 matching `id` and
`digest` pairs in a `receipts` array to
`POST /internal/management/v2/usage/acknowledge` with `usage_receipt_acknowledge`.
A matching batch returns 204. A mismatched or duplicate item refuses the whole
batch. Retrying a confirmed batch preserves its acknowledgement time and the
original receipt, including the evidence used during evacuation.

The allocation reserves the input byte count and output cap at the configured
per-million token rates. The worker serializes that reservation across boots.
Native credential and project limits can narrow it. Each reservation consumes
the key's lifetime allocation and counts toward a rolling minute of requests
and tokens. Rotation preserves consumed allocation. Provider-reported usage
prices the ledger separately. Missing usage or missing component prices stay
unpriced. An unknown outcome retains the original claim and reservation.
Interrupted or completed responses carry metadata-only settlement. A temporary
writer failure retains its prepared result in a bounded tenant slot for retry.
Loss of that runtime leaves the durable claim available for reconciliation.

Grant the restricted reader execution on `ixway_scope.unsettled_inference(uuid)`.
With an `inference_reconcile` binding, `Ixway.SharedRuntime.InferenceWorker.pending/4`
pages up to 100 unresolved admissions for the assigned tenant and era. Start with
a nil cursor and pass the last returned request UUID for the next page. Each
record includes its original boot, custody, database incarnation and admitted
tariff. A trusted reconciler pairs a request with independently retained
provider outcome and usage evidence, prepares the settlement with its original
admission and tariff, and calls `Ixway.SharedRuntime.SettlementStore.append/5`
with a current `request_settle` binding. The receipt makes a repeated identical
settlement idempotent. Without positive outcome evidence, retain the claim and
allocation and keep the evacuation gate closed.

To evacuate one assignment, obtain a write `inference_fence` context and call
`Ixway.SharedRuntime.InferenceEvacuation.fence/3`. A separate restricted reader
with `inference_witness` can call `confirm/5` with the fence and the manifest of
original accepted UUIDs. It checks every ledger/receipt pair and the WAL flush
on the same database incarnation. Missing, corrupt or extra evidence holds the
cohort.

To evacuate the tenant's entire storage era, delegate `inference_tenant_fence`
and call `fence_tenant/3`. Grant the writer execution on
`ixway_scope.fence_inference_tenant()`. The first successful fence freezes
the active assignments and all earlier boots with accepted work. Every replica,
including a newly placed boot, refuses further dispatch for that tenant and
era. Retrying the fence returns its original ID and membership. Retain each
original assignment's independently collected request IDs, including an empty
manifest for an idle assignment. A separately authorized `inference_tenant_witness`
reader supplies the map of original scope keys to manifests to `confirm_tenant/5`.
It needs execution on `ixway_scope.inference_fence_member(uuid,uuid,uuid,uuid,bigint,bigint)`
and `ixway_scope.witness_inference(uuid,uuid)`. It checks the complete frozen
membership, original storage lineage and each assignment's ledger, receipts and
WAL. Sibling tenants keep serving. Physical task retirement,
capture retention, background jobs and restored storage eras require their own
evidence.

To drain metadata-only inference from a physical boot, provision two restricted
control logins outside the application. Grant each usage on `ixway_scope`.
Grant the controller execution on `ixway_scope.fence_inference_boot(uuid,uuid)`
and the independent witness execution on `ixway_scope.inference_boot_header(uuid,uuid,uuid)`.
Record their distinct login names, exact cell and boot, and expiry in
`ixway_scope.inference_boot_controls`. The migration owner provisions this row
on the original primary. Both logins must lack tenant-binding and schema-create
privileges. Give the ordinary tenant reader execution on
`ixway_scope.inference_boot_member(uuid,uuid,uuid,uuid,bigint,bigint)`.

Call `Ixway.SharedRuntime.InferenceBoot.fence/3` with the controller’s direct
Postgrex connection. The durable cut freezes every active assignment on that
boot and every earlier assignment that accepted work there. Even a new
assignment given the same boot identity cannot dispatch. Other boots can
continue serving the same tenants. To verify the cut, call `confirm/5` with
the independent control connection and the restricted tenant reader. Supply
each original scope key with its tenant’s current `inference_boot_witness`
context and independently retained request manifest. Verification checks the
complete membership, each tenant’s receipt evidence, the original primary
and flushed WAL. A boot with zero assignments needs the same independent
control and WAL evidence. Only the deployment can confirm the task actually
stopped.
