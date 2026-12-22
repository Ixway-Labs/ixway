# Qualify a finite workload and resource envelope

Use this lane to measure the original release against a deterministic local
provider with one organization database and real BEAM replicas. It exercises
the HTTP gateway, observation writer, captures, receipts and background jobs.
It requires Docker, a POSIX Python 3 controller and a locally built, attestation-bearing native
image. It uses no paid inference, cloud credentials or private deployment data.
The kernel must expose the CPU/throttling and memory peak/OOM probes; unavailable
probes refuse qualification.

From a clean checkout, build and security-qualify the candidate first:

```sh
CONTAINER_PLATFORM=linux/arm64 bash scripts/build-container.sh ixway:qualification
python3 -B scripts/qualify-workload.py ixway:qualification \
  --source-revision "$(git rev-parse HEAD)"
```

Use `linux/amd64` on native amd64 hardware. Emulated execution refuses workload
qualification. The independent expected source SHA must match the image label;
the report binds its OCI index, Docker image ID, source, profile, harness
and fixture hashes. A tag alone is insufficient evidence.

Docker's immutable image ID can equal the index digest on a containerd image
store. It is recorded as an image ID, without claiming it is the native OCI
configuration blob's digest. Native architecture and observed settings are
checked independently.

The default catalog in `bench/workload-profiles.json` runs all six workloads
with one/two nodes and capture off/on for **24 measured arms**, plus idle SQL
windows at one, two and three replicas, and distributed controls with both
capture settings. `bench/workload-profile.schema.json` defines the closed
profile grammar. CPU quota, architecture, memory, primary/query pools,
observation processors/writers and every job queue are recorded together.
Observed limits/settings must match that profile. Do not infer physical-host
density from configured pools or a replica multiplier.

The single-node burst with capture disabled queues the hourly extraction
maintenance job before measurement. Its report must show that job parked on
the disabled extraction queue. Executing work still counts toward settlement.

The workloads declare requests, rates, concurrency, arrival distribution,
request content sizes, response sizes, delays and streaming chunks. Coding
replay has stable system text and six cycling user-text lengths. It does not
reconstruct growing conversation histories or distinct code repositories. The
queued profile also submits real durable batch items. Reports retain actual
HTTP body sizes; declared content bytes exclude JSON/SSE framing. No user or
seat count is a load input. To explore other envelopes, review a separate
profile and retain its identity and failed arms with the result.

The resource profile explicitly binds synthetic credential RPM/TPM policy.
The checked-in profile uses 60 RPM and 1,000,000 TPM on the owned fixture
project and its keys, enough for the declared replay and stream byte volumes.
Ordinary installations retain their existing defaults. Reports record both key
limits and project ceilings; a mismatch with the supplied profile refuses
qualification. Capacity arms share one offered credential across replicas,
holding its policy constant as nodes are added. Offboarding controls use
independent credentials to test sibling continuity. A policy denial still counts in
observation reconciliation and fails
the offered workload arm; it does not establish CPU saturation or a hardware
capacity limit. The runner never adjusts policy in response to a failed arm.
Earlier runs with the ordinary 100,000 TPM ceiling remain failed evidence;
they do not describe this separately identified policy profile.

For a focused harness check, use `--smoke`; it is always labeled partial. For
example, `--smoke --smoke-workload queued_delayed --smoke-nodes 2
--smoke-capture` exercises queued inference on two replicas. `--mode development`
runs application containers without explicit CPU/memory quotas and is labeled
exploratory, even when its measured limits pass. It cannot qualify a constrained
deployment. The existing overhead ratchet remains a separate required gate.

## Serving, analysis and routing under pressure

1. **Serving and recording.** The streaming `burst_with_derive_backlog` arm
   pauses Derive on every owned replica before offering requests. The
   first-byte and completion limits apply throughout the burst. After the
   final response the harness closes admission and witnesses the exact
   ledger, receipt and configured capture cohort on every node, including
   WAL flush. Derive is still paused at this checkpoint.
2. **Analysis and recovery.** The burst verifies that the entire stored
   cohort is underived with pending jobs, then resumes the queues. The
   recovery clock starts with the first resume command, includes worker
   pickup, and stops when the full cohort has current findings and the
   derivation queues have cleared. The audit also checks session and
   attribution conservation. Every arm reports findings p99 from the
   stored response-completion timestamp, with its measured row count.
   Only the steady `interactive` fixture applies the five-second p99
   check. A burst uses the separate recovery deadline in its profile.
3. **Routing evidence.** The ordinary router suite exercises the real live
   strategy through a configured profile. It checks declared-order
   fallback with missing, thin, old, or wrong-stream evidence, live
   ranking after a complete fresh snapshot, and unchanged dispatch in
   shadow mode.

Native container CI runs the burst with one and two replicas, with capture
off and on. To reproduce one arm against a local image, run:

```sh
python3 -B scripts/qualify-workload.py ixway:qualification \
  --source-revision "$(git rev-parse HEAD)" \
  --smoke --smoke-workload burst_with_derive_backlog --smoke-nodes 2 --smoke-capture \
  --output tmp/workload-evidence/burst-two.json
```

The queue hold is a deterministic control for backlog. Fixed OSS replicas
share one organization, and Cloud qualification additionally needs
per-tenant backlog and recovery evidence through real scale-out with
shared database limits. Compare the same workload, limits, capture policy
and profile before attributing a timing change to the release.

## Compare PostgreSQL major versions

Use the same attested Ixway image, profile, capture mode, replica count and
resources for both arms. Supply immutable PostgreSQL image references and
match the I/O method and JIT policy explicitly. Run sequentially on a quiet
host with a fresh output path per arm:

```sh
python3 -B scripts/qualify-workload.py ixway:qualification \
  --source-revision "$IXWAY_SOURCE_SHA" \
  --postgres-image "$POSTGRES_COMPARISON_IMAGE" --postgres-io-method sync --postgres-jit off \
  --smoke --smoke-capture --smoke-nodes 2 \
  --output "$FRESH_REPORT_PATH"
```

Check `database_host` for the observed database image ID, server version,
checksums, I/O, WAL durability, JIT and autovacuum settings. Compare exact
settlement, Derive recovery and freshness, drops, latency and WAL per
settled request. A smoke arm is finite evidence. Sustained capture-on
maintenance and operation under an intended pooler require their own runs.

For the finished-image smoke, set `CONTAINER_POSTGRES_IMAGE` to the same
candidate digest when running `scripts/qualify-container.sh`. This runs
release migration, authentication, buffered and streamed traffic, PostgreSQL
TLS/SCRAM, peer distribution, the shipped license notices and graceful stop
against the chosen major.

## Isolation and controller headroom

Every run creates a uniquely labeled network, PostgreSQL container, random
databases and fresh release VMs. Application containers have read-only roots,
capabilities dropped, private ephemeral keyrings and no real provider settings.
The loaded fixture refuses databases outside the run's owned namespace. Cleanup
removes owned containers, volumes, networks and databases on success or failure;
the report records remaining resource counts, or unknown cleanup status.
Cleanup reconciles the run's ownership labels, including migration containers
and containers created before a failed start command returned. Unlabeled
resources are outside its authority; failed removal or unavailable inventory
cannot attest zero remaining resources.

The Python generator and synthetic upstream run on the Docker daemon's host,
outside application cgroups. Direct fixture controls, process CPU, launch
schedule slip and transport failures establish controller headroom. A fixture
connection error is a failed control, never an application capacity finding.
The fixture samples within each running application VM at a bounded cadence.
It does not launch a new BEAM VM for every sample inside the measured cgroup.
Diagnostic SQL and the initial/final release RPCs remain included in resource
measurements.
On a remote daemon or DinD, run the controller in that daemon's host namespace;
the native container CI job shows this arrangement. Do not point this fixture
at a serving installation or copy production credentials into it.

Setup connects peers and independently loads each node's current credential
projection from SQL before offering load. The later organization offboarding
test relies on normal invalidation/authority handling. It does not force a
refresh after revocation. After healing the network, it verifies that BEAM
distribution and PubSub membership have rejoined before initiating that
offboarding test; restored IP connectivity alone does not establish a connected
cluster. Network healing also rediscovers the same container's published HTTP
port: Linux Docker can reallocate an ephemeral host port on reconnect. Failed
revocation probes retain their HTTP/transport status counts in the report.

## Qualifying a shared tenant inference path

The opt-in shared text-chat listener and the restricted read service run on
explicit assignments. The
[public inference tests](../test/ixway/shared_runtime/public_inference_test.exs)
exercise mTLS ingress, HTTPS provider egress, same-key reservation contention,
stream revocation and independent cohort confirmation using real SQL logins.
The shared schema contains an original and a managed tenant with matching
emails and directory identifiers. The managed service and personal cases check
native account status, project-grant withdrawal, live external eligibility,
generation changes and the original subject in the receipt.
The recovery case disconnects an upstream after it independently records usage.
A retry retains the single original call. A replacement settles it with the
admitted tariff and custodian after the key is revoked and the rate changes.
A management client checks its assigned capability versions and lists and
acknowledges matching receipts. A batch containing a sibling receipt is
refused in full. An acknowledgement replay preserves its original timestamp.
Build the native test image with `docker build -f bench/pgbouncer.Dockerfile -t ixway-test-pooler .` to repeat
the public tests through a transaction pool. The generator host needs Docker,
loopback test PostgreSQL reachable from the container, and its usual test
database create/drop permissions. The fixture uses the local Docker bridge gateway. Set
`MIX_TEST_PGBOUNCER_UPSTREAM` to the local test host’s reachable IPv4 address
when PostgreSQL listens on a different interface.

```sh
MIX_TEST_PGBOUNCER_IMAGE=ixway-test-pooler MIX_ENV=test MIX_TEST_DATABASE_PREFIX=ixway_inference_pool_ \
  mix test test/ixway/shared_runtime/public_inference_test.exs --include distributed --include transaction_pool
```

To run the two-tenant journey against an assembled test OTP release, use a
fresh release directory. The fixture boots the packaged application with its
compiled test adapter. It checks both public upstreams and receipts over mTLS.

```sh
MIX_ENV=test mix release --path "$RELEASE_DIR"
MIX_TEST_SHARED_RELEASE="$RELEASE_DIR/bin/ixway" MIX_ENV=test MIX_TEST_DATABASE_PREFIX=ixway_inference_release_ \
  mix test test/ixway/shared_runtime/public_inference_test.exs --only packaged_shared_inference
```

The populated restore case uses the same release and the container running the
disposable test PostgreSQL server. It takes an online `pg_dump`, restores it into
another database, then accepts a request on the source that the backup cannot
contain. It checks the copied receipt digest, original placement and tenant-era
refusals, and the live sibling’s response and receipt. Set `MIX_TEST_SHARED_PG_CONTAINER`
to the test PostgreSQL container and run `--only shared_storage_restore` with
`MIX_TEST_SHARED_RELEASE` set as above.

Migrations and the independent witness connect directly. Each disposable
restricted login gets one upstream backend. Separate clients check the same
physical PID across a committed A transaction, an A rollback, an unbound
named prepared statement and B. After losing each backend, B's policy and
both public tenants are checked again. The optional `--include benchmark`
cases exercise one, two and four BEAM replicas on the same host. They hold B at
5 requests/second for four seconds and add 20 requests/second to A for the
middle two seconds. Each arm first checks a 50 requests/second generator
control. It records per-tenant launch delay, response latency, sampled
unsettled-claim count and age, and witnesses every receipt. These short arms
measure interference on that host. Independent-resource saturation, capture
and soak measurements require separate runs.
The tenant-wide evacuation test also stops an original boot, fences a second
boot mid-stream, and replaces the stopped boot. The fence holds until the
original boot manifests match, including the stopped boot's receipts. A sibling
continues serving during evacuation. A receipt restored from a different
database incarnation keeps the original cohort held. The physical-boot case
separately fences A and B on one replica. An active A stream holds the whole
boot while the other replica serves both tenants. It verifies the complete
boot with independent control and tenant logins, including an empty boot.
Extend these cases to each additional serving surface before admitting it.
[Implemented tenant boundaries](architecture.md#tenant-boundary-inventory) ·
[Worker and receipt contracts](management.md#tenant-ledger-settlement)

Start with two synthetic tenants, A and B, on one application boot. Give each
its own verified destination, key, allowed model, route, upstream fixture and
budget. Make the fixtures return distinguishable results. Repeat on two replicas
with independent key projections. For every refusal on A, send an authorized
request on B and reconcile its response, provider call, ledger row and receipt.

| Case | Evidence to retain |
| --- | --- |
| First public request | Follow each tenant from its public destination and key through the local model, route, credential and spend checks to one provider call and one correctly attributed settlement. Record the cell, boot, assignment and storage era at admission. A decision that lacks current authority ends before egress. |
| Revocation and an interrupted stream | Revoke A's key while a request is streaming, then attempt a new request on each replica. Check the documented revocation bound, the original stream's outcome and B's uninterrupted access. Reconcile cancellation or connection loss against the original request. |
| Recovery after dispatch | Interrupt the accepting worker after it records the claim. Reuse the same request ID on a replacement. Count provider calls independently, retain any unknown outcome, and check that settlement with verified outcome evidence creates exactly one ledger row and receipt. |
| Tenant evacuation | Drain A while it has both a stream and outstanding work. Check the SQL/WAL witness against the original tenant, boot and accepted cohort. Verify B's credentials, counts, content digests and availability during A's evacuation, restore or deletion. |
| Shared capacity | Hold a quiet tenant's offered load steady while a hot tenant bursts. Record per-tenant start delay, completions, receipts, backlog age and recovery under capture off and on. Repeat at declared replica counts and resource limits. Check generator headroom and report any failed timing controls alongside the passing runs. |

Existing controls cover [replica-local key admission](../test/ixway/shared_runtime/key_authority_cluster_test.exs),
[atomic settlement](../test/ixway/shared_runtime/settlement_store_test.exs) and
[standalone observation witnesses](../test/ixway/observe/durability_cluster_test.exs).
Run the public path against the assembled release with two tenant assignments and
independent evidence from the upstream fixtures. Keep the positive B results
with A's failure or recovery record so a total service outage cannot pass an
isolation check.

## Evidence and report format

The default output is `tmp/workload-evidence/report.json` plus a Markdown
readout and a `report-profiles.json` snapshot. Existing evidence paths are
refused; choose a fresh path for each attempt. These are ignored run artifacts;
CI retains them with native image
qualification. Output contains sanitized aggregates, never tokens, captured
prompts, response bodies or plaintext batch credentials. Failed arms remain in
the same report. Null means unavailable, not zero.

| Field | Meaning |
|---|---|
| `binding`, `host`, `database_host` | Exact native artifact/source, daemon identity hash, CPU model/architecture/resources, controller ancestor limits when available, and owned database artifact/limits |
| `profiles_sha256`, `harness_sha256`, `contract_sha256`, `recovery_sha256`, `schema_sha256`, `fixture_sha256` | Independent identities for the load definition and tools |
| `arms[].http` | Offered/completed/error statuses; actual body-size, latency, TTFB and scheduling-slip distributions; achieved rate and client concurrency |
| `controller`, `fixture` | Direct headroom control, generator/upstream CPU, provider concurrency and transport diagnostics |
| `resources`, `node_metrics` | Actual quotas/settings, memory peak/OOM, CPU/throttling, SQL queue time/query counts, observation/job/dispatch backlog and queue concurrency |
| `startups`, `arms[].container_states`, `qualification_scope`, `profile_snapshot` | Cold readiness and final exit/OOM aggregates, explicit scope limits and the exact input profile snapshot |
| `sql` | Before/after database identities, per-application/address/type connection counts, job states, distinct ledger/receipt/capture counts, table/index bytes, WAL and tuple/transaction counters |
| `processing`, `processing_ms` | Post-HTTP processing progress, including batch submission; does not prove persistence or derivation |
| `observation_settlement_ms`, `observation_proofs` | Post-HTTP time until the fixed observation cohort has independently witnessed SQL/WAL coverage on every node, with its own limit |
| `settlement_ms` | Original post-HTTP time through all background work and lifecycle drain proof. The existing limit still applies to ordinary arms. The forced backlog arm accounts for recovery under its separate limit. |
| `proofs`, `durability_proof_ms`, `audit` | Separately timed fixed-cohort SQL/WAL coverage, chain verification, receipt digests and access-audit shape/correlation coverage |
| `derive_hold`, `derivation_recovery` | Observed pause and resume on each replica, backlog before release and during recovery, independent deadline, discarded jobs and database identity |
| `findings_freshness` | Complete/observed timing counts and p99 from stored response completion until derivation and applicable attribution finish. |
| `idle` | Actual SQL connections, polling/transaction deltas and migration/admin headroom at one/two/three replicas; measurement probes are included |
| `faults` | Active peer pause, idle network partition, independently quiesced node loss, safe static allowance redistribution, sibling continuity and organization custodian offboarding |
| `status`, `selection_complete`, `cleanup` | All attempted arms/controls, completeness and owned-resource removal; a truncated or failed run cannot report a qualified envelope |

Usable arms require unchanged latency, settlement, drop, resource and controller
limits. They also require independent HTTP-to-ledger/receipt/capture counts,
receipt digests, chain integrity and the separately named durability proof.
`Observe.sync == :ok` establishes processing progress only. Duplicate insert and
already persisted receipt behavior have additional real-node regression tests
in `test/ixway/observe/durability_cluster_test.exs`.

The post-load derivation observation runs after processing and the independent
observation witness on every measured node, before lifecycle drain pauses
queues. Waiting on only one node can mistake an empty database for recovered
derivation while another node still holds volatile observations. It records missing expected ledger rows, underived rows,
missing attribution/findings, pending derive/efficiency jobs and discarded jobs
every 500 ms, with a separate 30-second default deadline. Zero
ledger debt or a clean chain does not establish derived completion. An unavailable
probe, database change or deadline overrun fails the arm, retaining every sample.
Recovery requires the expected HTTP/batch cohort to be stored: processing can
finish before Writer commits, so an empty or partial ledger cannot prove recovery.
The final full audit still checks attribution and session conservation. Sampling
and recovery remain inside the measured resource window.

Fault arms retain the survivor's derivation result, then attempt its independent
drain and WAL proof even if derivation failed. An unavailable proof stays unknown.
Before cleanup the report keeps each peer's sanitized witness tail, with separate
states for an available empty tail and an unavailable tail.

A two-replica run once recorded fewer database witnesses than requests it
served. To screen for that shortfall, use the single-lane profile with direct PostgreSQL and capture off. The original
arm used PostgreSQL 18.6. Record the database artifact for each comparison.

```sh
python3 -B scripts/qualify-workload.py ixway:qualification \
  --source-revision "$(git rev-parse HEAD)" \
  --postgres-image postgres:18.6 \
  --profiles bench/workload-witness-profile.json \
  --smoke --smoke-nodes 2 --output tmp/witness-evidence/report.json
```

Read `observation_proofs`, `proofs` and `witness_diagnostics` per boot. Compare
each proof against that boot's accepted cohort and its primary WAL fence.
Read settlement and Derive recovery against their separate deadlines. A passing
selected arm gives finite evidence for that run. The distributed tests exercise
real connection-pool checkout pressure and SQL statement cancellation separately.

The synthetic upstream sends headers and delayed body writes promptly on reused
HTTP/1.1 connections with `TCP_NODELAY`. A direct control that opens a fresh
connection per request can miss buffering on an already open connection.

These finite workloads do not establish an HTTP regression comparison. In
the benchmark harness, retain the reviewed sample floor (1,000 samples in each of three windows
per scenario), generator headroom and original failed arms. Shared-host latency,
cold generator drops and an immediate backlog snapshot cannot establish a product
regression or permanent derived loss. Use a sample-sufficient comparison on an
appropriately isolated host before claiming a tail improvement.

SQL tuple/WAL deltas are gross activity, including jobs, maintenance and
measurement. Table/index deltas describe immediately retained physical bytes;
they do not establish long-term retention or lifetime storage cost. Connection
groups preserve query-repository and notification application names rather
than pretending every connection is a pool member. Idle polling includes
qualification probes and does not predict many independent warm organizations.

The workload report retains a bounded tail of sanitized durability witness
events from each owned app container before teardown. An unavailable log
read is recorded as unknown. An empty tail gives no coverage for events
that have already scrolled out of it.

## Attribute observation writes

Add `--sql-profile` to the same command when investigating write amplification:

```sh
python3 -B scripts/qualify-workload.py ixway:qualification \
  --source-revision "$(git rev-parse HEAD)" --sql-profile
```

This opts the lane's **owned PostgreSQL container** into
`pg_stat_statements`. Tracking starts on each database's fresh runtime
connections after migration, including nested trigger statements. It never
resets shared statistics, installs an extension in a serving database or changes
the application image. Without the flag, the extra SQL probes are disabled.
Profiling has overhead; compare candidates with the same flag and cadence.
To profile a CI image qualification, dispatch **Hardened container** with
`sql_profile` enabled. **Full qualification** uses the default unprofiled workload.

The existing JSON gains:

- `sql.before.profile` and `sql.after.profile`: per-relation inserted/updated/
  HOT-updated/deleted counters, dead-tuple and byte gauges, index counts,
  reset/eviction identities, and bounded statement statistics. Statements carry
  query IDs, top-level/nested flags, fixed operation/relation labels, calls,
  service milliseconds, WAL and buffer counters. SQL text and parameters are
  never exported. Unrecognized statement shapes use `other`.
- `sql.profile`: same-database counter deltas. A missing or truncated snapshot,
  reset, eviction, disappeared entry or regressing counter makes attribution
  unavailable and fails that profiling arm. Sizes and dead tuples remain
  gauges in the snapshots. Per-statement creation times prevent an entry
  missing from the baseline from importing older work as new activity.
- `node_metrics[].writer_stages`: node-local count/time deltas from the existing
  Writer histograms. `batch` contains its child stages; `storage` is fan-out
  wall time while `blocks` and `raw_capture` sum connection time. Do not add
  overlapping stages into an invented serial total.
- `node_metrics[].sql_activity`: backend observations sampled every 500 ms,
  grouped by state, wait type/event and whether `pg_blocking_pids` found a
  blocker. These are samples, not lock durations or an exhaustive blocker
  graph. Short waits may be missed; no sampled blocker is not proof of no
  contention.

Top-level statement service includes nested work; sum top-level statements
separately and use nested entries to explain it. Query IDs are identities within
one database/catalog/runtime, not portable labels across independently migrated
databases. PostgreSQL table counters are eventually published; setup work may
appear in a later snapshot. Treat totals as gross diagnostic activity, keep
independent ledger/receipt/capture counts, and never reset counters during an
arm. A table-specific reset that catches back up between snapshots cannot be
excluded from counters alone.

Use these profiles to select a matched write-reduction experiment. They do not
establish a database throughput ceiling, a ClickHouse benefit or correctness of
finished derivation. For realistic session ramps and dedicated-host comparisons,
use the benchmark harness's load lane instead.
[Storage decision](adr/architecture-decisions.md#adr-0268).

## Compare observation findings indexes

This SQL experiment isolates index maintenance from application load. First
create and migrate an owned fixture database, then export only its schema:

```sh
MIX_ENV=test MIX_TEST_DATABASE_PREFIX=ixway_index_probe_ mix ecto.create
MIX_ENV=test MIX_TEST_DATABASE_PREFIX=ixway_index_probe_ mix ecto.migrate
MIX_ENV=test MIX_TEST_DATABASE_PREFIX=ixway_index_probe_ mix run --no-start \
  bench/observation_index_schema.exs --output tmp/index-schema.json
python3 -B bench/observation_indexes.py --schema tmp/index-schema.json \
  --output tmp/index-experiment.json
```

Run from a clean, committed checkout with a native `postgres:19` image already
available locally. The exporter starts only the test Repo and reads catalog
metadata in a read-only transaction; it starts no gateway, queues or providers.
The driver binds that metadata to the same source, clones every column and
index into a new, ownership-labelled, network-isolated PostgreSQL container,
and uses only synthetic rows. It compares B-tree/BRIN at fillfactors 100/80 in
three alternating repeats under the same CPU/memory limits and offered work.
Autovacuum stays enabled. Each update uses the findings transaction's asynchronous
commit policy; no durable ledger or settlement guarantee is inferred from it.

The report keeps WAL, HOT counts, heap/index bytes, default-planner read plans,
immutable-field digests, exact token/cost totals, image/database/daemon identity,
source/script/schema hashes and confirmed container/volume cleanup. The candidate
at fillfactor 80 must reduce median update WAL by at least 10%; each read median
must remain within twice its paired baseline and 20 ms. Failed arms remain in
the report and the command fails when those criteria or cleanup fail. These are
fixture screening criteria, not production SLOs. Use `--no-waste-values` with
`--pages-per-range 32` or `1` to reproduce the time-only partial-BRIN controls.

This does not measure request/settlement throughput, full derivation, cold
storage, maintenance under sustained load, multi-writer behavior or recovery.
Continue with the native application campaigns and authorized traffic audit
before making those claims or closing the observation-plane scale issue.

## Compare transaction pooling

The optional PgBouncer arm uses the same workload runner and a local native
image whose entrypoint executes `pgbouncer`. The report binds its immutable
image ID, architecture and observed version. For example:

```sh
docker build --platform linux/arm64 -f bench/pgbouncer.Dockerfile \
  -t ixway-lab-pgbouncer:1.26.1 .
python3 -B scripts/qualify-workload.py ixway:qualification \
  --source-revision "$(git rev-parse HEAD)" --sql-profile \
  --pgbouncer-image ixway-lab-pgbouncer:1.26.1 --pgbouncer-server-pool 12
```

Use the daemon's native platform for this build too. The experiment recipe
pins its base digest and PgBouncer source checksum; Alpine package resolution
can change, so retain the actual image ID and version rather than treating a
rebuild as identical. It is a lab fixture, separate from the hardened gateway
image and production deployment configuration.

Each owned organization database gets one pooler shared by its gateway nodes,
with a fixed server cap, 1 CPU / 128 MiB, 1,024 client connections and
`max_prepared_statements=200`. The runner verifies resolved settings, keeps
query pools and migrations direct, and checks the actual primary/query host
and port configurations before load. Its generated credentials live in private
temporary directories outside retained artifacts. Poolers and private files
are removed with the other owned resources; an idle-window donor removal keeps
the remaining nodes' pooler running.

`pgbouncer` records the chosen topology at run level; `arms[].pgbouncer` keeps
before/after client-state counts, server-pool state and query/transaction/wait
counters. These counters describe pooling, separately from the SQL/WAL and
application proofs. Connected client counts are not concurrent active queries.
One server cap serves all active gateway nodes for that database. Test the same
offered workload, provider allowance, application/database resources and capture
policy with and without pooling; include the pooler's extra resource allocation.

To investigate query-connection density too, add `--pgbouncer-query-pool` and
optionally `--pgbouncer-query-server-pool 2`. This experimental lane creates a
separate query database alias for the same owned physical database and login.
The alias caps query backend use independently of the primary pool. The runner
sets `QUERY_POOL_MODE=transaction` for gateway nodes and sends migrations
directly to Postgres. Both flags also work on the campaign controller.

Before offering traffic, each node verifies the actual read-only,
statement-timeout, idle-transaction-timeout, work-memory and JIT settings
inside analytical transactions. It alternates primary and query checkouts,
checks write refusal and server-side cancellation, and confirms that a
tighter timeout ends with its transaction. Failed controls fail the arm
and appear in `arms[].query_pool_controls`.

Count the primary and query server ceilings separately, including every pooler
replica and any remaining direct/admin connections. Qualify production credential
delivery, TLS, failover and the fleet connection budget independently.

For a bounded connection-pressure experiment, `--smoke-nodes 4` or `8` uses
real VMs and remains partial. Supply a reviewed profile with a fleet allowance
at least as large as the selected node count. The ordinary full catalog still
uses one/two nodes. Successful HTTP responses with incomplete pool connections
or accumulating settlement/derivation debt do not qualify a larger deployment.

Every measured arm also independently checks finished derivation versions,
findings presence for eligible inputs, input-attribution budget conservation,
session membership counts and live-attribution token totals. These checks add
specific conservation evidence; they do not replace the corpus equivalence,
current-authority, real-traffic audit or recovery gates. Job completion alone
does not establish those properties.

During the foreground offer, the pooled lane waits 500 ms between
`SHOW POOLS` probes of the owned primary and query aliases. The JSON records
actual probe start, finish and duration, plus incomplete and omitted counts.
Peak waiting clients and oldest observed waits use only complete samples
finished within the HTTP window. An absent peak means coverage was
unavailable. The settlement clock starts at HTTP completion and includes
any time spent joining an outstanding probe. Pre- and post-load connection
inventories remain separate.

## Repeat resource and node campaigns

`scripts/qualify-workload-campaign.py` runs a predeclared matrix serially through
the same lane. Each cell uses a fresh database and fixed cluster; the ordinary
20-arm catalog and its distributed controls remain separate. The campaign
always reports exploratory scope, even when every cell passes.

Start with the four-cell controller check, after building the native image:

```sh
python3 -B scripts/qualify-workload-campaign.py bench/campaigns/sanity.json \
  ixway:qualification --source-revision "$(git rev-parse HEAD)" --plan
python3 -B scripts/qualify-workload-campaign.py bench/campaigns/sanity.json \
  ixway:qualification --source-revision "$(git rev-parse HEAD)" \
  --output tmp/campaign-sanity
```

`--plan` validates and prints every cell without Docker or output writes.
Choose a fresh output directory for each execution. `campaign.json` and
`campaign.md` index every attempted cell; `plan.json` preserves the complete
expanded matrix. `inputs/` snapshots the manifest, base profiles and tools.
Each cell retains its command, log, resolved profile, child report and profile
snapshot. Reports bind source/image, database, daemon and optional pooler
identities. Tool/profile/artifact drift or unknown cleanup stops later cells.
An ordinary failed arm with confirmed cleanup remains evidence and the next
predeclared cell runs. A failed campaign exits nonzero; no cell retries.
Retain the whole directory when sharing results.

The closed grammar is `bench/workload-campaign.schema.json`. Paths to base
profiles are relative to the manifest. Dimensions are resource overrides,
fixed node counts (1/2/4/8), workload IDs, capture settings, offered session
counts, load overrides, connection modes and repeat count. The runner validates
every expanded profile, rejects duplicate dimensions/identities and limits a
campaign to 512 cells. Repeats are fixed in advance and interleave full matrix
passes. Pooling cells require `--pgbouncer-image`; add both `direct` and
`transaction_pooling` to `connection_modes` for matched comparisons. Keep SQL
profiling enabled or disabled for the entire campaign.

`session_count` defaults to one in ordinary workload profiles. Requests cycle
deterministically across synthetic session IDs, independently of credentials;
all replicas still share one offered credential and the same policy. The HTTP
report records the number of offered sessions. One hot session versus many
balanced sessions helps expose session serialization, but repeated content and
synthetic IDs do not reproduce real conversation growth or unique-content
working sets.

`bench/campaigns/resource-ladder.json` declares **48 exploratory cells**:
three CPU/memory/worker bundles × four node counts × capture off/on × one/32
sessions, each offering 120 interactive requests at 8 RPS. Its separate
`workload-scale-profiles.json` holds provider allowance at eight and synthetic
credential policy at 10,000 RPM / 100,000,000 TPM for every topology. These are
fixture limits, not ordinary defaults. Node additions divide the existing
allowance; they never increase upstream capacity. The small bundles reduce
pools and worker budgets as well as CPU/memory. To attribute a memory or CPU
effect alone, add reviewed bundles that hold other settings constant. The
256 MiB / 250 millicpu starting point is a hypothesis, not an installation
recommendation. No checked-in ladder result establishes the minimum.

Postgres stays fixed at 2 CPU / 1 GiB / 100 connections on the same daemon;
the controller runs outside gateway cgroups. Eight reference nodes allocate
80 direct application pool connections before migration/admin headroom.
Pooling adds its separately reported resource budget. Check actual connections,
controller headroom and database saturation before attributing a change to
gateway scaling. Adding co-located containers does not add physical hardware.

The in-VM sampler allows 240 samples at 500 ms and fails on exhaustion. The
campaign refuses declared load schedules plus latency/drain budgets above
100 seconds, leaving sampling margin. This is a finite screening lane;
use the benchmark harness
for realistic session ramps and long soaks. Failed startup records readiness,
exit code and OOM state without exporting container logs or environment.
Initial/final release RPCs and fixture instrumentation consume measured
resources and can themselves expose a small container's headroom limit.

### Compare worker placement and sizing

Compare the proposed [worker role](architecture.md#observation-worker-placement)
with the all-in-one release at the same total CPU, memory, PostgreSQL and
upstream limits. Then vary gateway CPU, worker resources and database capacity
independently. Repeat direct and transaction-pooled SQL with declared primary
and query budgets. Measure app checkout, pooler wait, server execution and
locks separately. Keep the driver and Postgres on independently resourced
hosts for capacity claims.

Compare shapes with a realistic mix of growing histories, long streams,
capture, reports and enabled maintenance. Measure first-request and warm
latency, time to first token, errors and offered versus completed requests.
Reconcile every completion with its expected ledger row, receipt and
applicable capture. Require zero missing or degraded observations for the
qualified capture policy. Measure durable backlog and derived freshness
separately. A successful relay or a clean cohort proof alone does not
establish analytics freshness. Preserve the existing native arm limits and
report each missed bound. Exercise worker restart, duplicate delivery and
the interval between storage completion and durable job enrollment.

For Cloud, add a hot and a quiet tenant, and hold their offered traffic
steady while withdrawing a replica. Check per-tenant latency, backlog and
durability through the transition. Compare cost per thousand fully recorded
requests among shapes that meet the same latency, freshness and failure
objectives. Include idle and spare capacity, workers, PostgreSQL, pooling
and retention. A larger shape can earn its cost through greater qualified
throughput or headroom. Use a repeatable rate ladder to establish each
shape's capacity ceiling.

#### Attribute Derive queue overhead

Keep the current Oban worker as the control. The Writer already submits
each settlement batch's job rows in one insert. Measure work per completed
derivation. Count queue insert, claim, completion and retries separately
from input-block reads, session updates and each worker's run time. Track
queue age, SQL and lock waits, CPU and WAL so a large job-table update count
can be checked against where elapsed time goes.

If queue work limits throughput, compare bounded groups of request IDs per
job, with independently recoverable progress for each request. A Broadway
experiment can batch the execution stages. It needs a durable work source
that can redeliver failed or unacknowledged items, and acknowledgement after
the required writes commit. Compare both shapes with the same retained
histories and queue age bounds. Require equivalent derived output and prove
recovery after a partial batch or a worker dies before acknowledgement.

##### Replay Derive queue coordination

`scripts/qualification/derive_queue_replay.exs` exercises the real Derive
worker on stored session fixtures. Use a fresh, migrated test database on
an owned localhost PostgreSQL instance. Set `MIX_ENV=test`,
`MIX_TEST_DATABASE_PREFIX=ixway_derive_coord_<run>` and `PGPORT` to the
instance's mapped port. Leave `MIX_TEST_PARTITION` unset. Run the smoke
profile before the scale profile, using a new database for each.

```sh
mise exec -- mix run --no-start scripts/qualification/derive_queue_replay.exs scale report.json
```

Each trial offers the same waves of stored requests to stock Oban, then
compares two changes. The first interleaves sessions and offers their earlier
available turns first. The second uses the same ordering and places up to four
turns per session in one Oban job. Test both modest arrival reordering and
concentrated bursts that offer later turns from the same session first. The
larger profile uses two Oban queue producers sharing one BEAM and one
PostgreSQL instance.

Compare full input reads, job SQL calls and durable job acknowledgements.
Measure offer-to-acknowledgement latency for the hot and quiet sessions
independently. The reported latency of a grouped request includes waiting
for the entire group to be acknowledged. Check the expected Derive version,
parent edges, cache findings and replay allocation across arms. The script
reports the WAL delta across the PostgreSQL instance, so run it without other
writers.

The replay starts after settlement storage. It measures backlog drain and
quiet-session service for controlled arrival patterns. The `retry` profile
terminates one grouped job's executor after its first turn completes. It
checks that Oban retries the job and the final findings match stock Oban.
Run it against a fresh database with the same command and `retry` in place
of `scale`.

Confirm any candidate under real gateway load and separate worker instances.
A production grouping design needs scoped ownership, bounded retries for
individual requests and recovery after losing the whole worker instance.

For the Writer path, compare `IXWAY_DERIVE_BATCH_SIZE=1` and `4` on the
same image at fixed resources. Count how many requests were actually grouped
and how many had to fall back to individual jobs. Include interleaved coding
sessions, same-session bursts, and a quiet credential while another is busy.
Compare gateway p99, post-offer drain, derived freshness, SQL, and exact
receipt and capture coverage. Measure grouping within the existing Writer
flush in each arm. Cohorts formed from a preloaded backlog can make more
turns available at once than HTTP traffic does.

Kill a worker instance while a grouped job has some members finished and
others pending. Check that a surviving worker claims the orphan, hands off
each member once and derives the complete cohort. Reconcile session counters
and attribution as well as job status. Report any accelerated rescue timer
separately from normal failover timing.

#### Measure inline routing and capture costs

Run the explicit-model and inline-routing lanes over the same large bodies
and a fixed-latency router. Split request projection and encoding, HTTP
checkout and round trip, decision application and provider first token.
Check identical routing outcomes when changing the mechanics of the call.
Measure cold first use separately on fresh boots.

Compare capture off and on at the same offer to attribute WAL and I/O to
payload storage. Explore offload only against measured writes it would
remove. Preserve protected-byte hashes, durable references, read authority,
retention and recovery if payloads move.

## Minimum containers and active scaling

A production minimum needs a declared feature set and offered envelope. Repeat
cold boots and steady load with realistic retained history, streaming, bursts,
operator/report activity, positive Tokenize/Repin and other enabled maintenance,
restarts and recovery. Measure peak memory/OOM, throttling, latency, drop/degraded
counts, durable observation, derive queue age/debt and post-load drain together.
This fixture disables tokenizer/intel serving and leaves analysis unconfigured;
passing it qualifies only its finite workload arms. Publish the smallest
qualified envelope with these limits, rather than extrapolating from booting
or a successful relay.

The campaign starts each fixed cluster before load. To qualify autoscaling,
a future deployed lane must hold offered load and upstream allowance constant
while adding peers, proving readiness, current credential/routing projections,
membership convergence and allowance reservation/fencing before admission.
Scale-down must stop admission, drain streams and durable work, confirm custody
transfer or completion, and only then release the donor's share. Exercise
scale-up lag, oscillation/cooldown, partitions, failed joins and node loss;
retain per-node timelines, provider concurrency, latency and queue-debt trends.
Compare against a fixed fleet at the same resources. Fixed-replica campaigns
and the idle/quiesced controls below do not establish those transitions.

## Distributed limits

The fixture uses documented, disjoint static dispatch allowances whose sum
never exceeds the shared provider limit. Paused/partitioned peers retain their
share. Reallocation occurs only after independent donor durability/stop and no
live work; adding nodes never invents provider capacity. Dynamic allocator
fencing has its own real-peer tests and requires its own deployed qualification.

The partition and node-loss controls are explicitly idle/quiesced; the pause
control includes an active stream. These establish sibling continuity and
bounded ownership in those cases, not arbitrary crash-in-flight recovery,
cross-host clock partitions or financial settlement. Optional derived storage
is outside the SQL/WAL observation proof. Completed jobs do not prove their
analytical outputs are correct.

Requalify deployment-specific engines, dedicated database hosts, long soaks,
failure recovery and real providers separately. Publish the precise successful
workload/resource arms with their failed controls and bindings; never convert
this finite synthetic result into users per node or a universal RPS claim.
