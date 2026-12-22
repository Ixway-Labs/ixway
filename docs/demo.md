# Fictional company replay and local showcase

This is the runbook for the authored fixture lane, a fictional company whose
traffic is generated locally. The documentation site's screenshots are
captured from it. An [offline observed-work rehearsal](#observed-work-rehearsal)
is described at the end.

`mix ixway.demo` builds Larkspur Works, a fictional maintenance scheduling
company, in an isolated local database. Catalog **v2** contains 30 employees,
five departments, ten teams and 60 role-specific tasks. The default two cycles
produce **120 sessions, 242 story turns and 494 requests**, including authored
retry examples. A story turn becomes a two-request tool loop.

ADR-0255 defines fixture isolation. The commands below operate only this
fixture lane; authored traffic is not model-quality,
provider-invoice or real-company evidence.

## Preview and import

Use `MIX_ENV=test` so compilation does not replace code beneath a running
development gateway. Dependencies and the repository's
[PostgreSQL setup](https://github.com/Ixway-Labs/ixway/blob/main/README.md#requirements) must be available. Imports use
the test Repo connection settings; `PGPORT` selects another local Postgres port.

```sh
MIX_ENV=test mix ixway.demo --dry-run --receipt /tmp/ixway-demo-v2-plan.json

MIX_ENV=test mix ixway.demo \
  --database ixway_demo_v2_replay \
  --receipt /tmp/ixway-demo-v2-first.json
```

Dry-run describes the catalog without starting ixway or connecting to a database.
An import creates and migrates its named database, establishes an ownership
manifest, seeds attribution identities, and replays authored envelopes through
ordinary settlement and derivation. The receipt follows replay and ledger-chain
verification. Replay alone uses revoked system keys and no browser accounts.

Database names must begin `ixway_demo_`, followed by 1–48 lowercase letters,
digits or underscores, on loopback Postgres. The database role must be able to
create the database. Existing databases require a matching ownership manifest
before migrations. A v1 database, changed catalog fingerprint or changed profile
requires a fresh database; the tool does not upgrade fixture identities in place.

## Select the workload and phase

| Option | Meaning |
|---|---|
| `--anchor` | Exclusive window end, ISO 8601 UTC. Omit on resume to reuse the persisted clock. |
| `--days` | Window length, 1–90; default 14. Queued showcase analysis accepts at most 31 days. |
| `--cycles` | Repetitions of each employee's two tasks, 1–10; default 2. |
| `--extract` | Run the offline fixture extraction backend through ordinary workers and anchors. |
| `--showcase` | Prepare normal accounts and personal keys before replay, run extraction and owner-authorized efficiency analysis, and install inert topology. Implies `--extract`. |
| `--serve` | Start the prepared local read-only browser server and keep the process alive. Implies `--showcase`. |
| `--port` | Local HTTP port, 1024–65535; default 4018. Requires `--serve`. |
| `--credentials` | Private local credential-file path for showcase accounts. Preserve it for resume. |
| `--receipt` | JSON report destination; cannot overwrite the credential file. |

For a repeatable clock, add `--anchor 2026-10-19T00:00:00Z`. Without it, a new
import uses today's UTC midnight, keeping the finite workload behind the normal
session-summary quiet window. Activity occupies weekday working hours;
windows without sufficient working time are rejected. Historical datasets can
age outside rolling UI windows. Refresh with a recent clock and a fresh owned
database rather than changing a manifest.

Phase choices are bound to the manifest. Do not import a replay-only database
and then try to convert its system keys into showcase personal keys. Select
`--showcase` or `--serve` on the first import and retain those options on resume.

## Prepare and open the local showcase

Build browser assets before starting the demo process. In a fresh checkout,
fetch dependencies and install the asset tools first:

```sh
MIX_ENV=test mix deps.get
MIX_ENV=test mix assets.setup
MIX_ENV=test mix do assets.build + phx.digest priv/static/assets
```

The digest step refreshes the compressed CSS and JavaScript that Chrome can request from the showcase. These commands do not seed the application database. If this checkout's test
build already serves a demo, stop that owned process first or prepare a separate
checkout/build. Compilation can replace code beneath a running test server just
as it can beneath a development server. Keep the database and credential file
for resume.

```sh
MIX_ENV=test mix ixway.demo \
  --database ixway_demo_v2_local \
  --serve --port 4018 \
  --credentials /tmp/ixway-demo-v2-local-credentials.json \
  --receipt /tmp/ixway-demo-v2-local.json
```

Preparation finishes before the listener starts at `http://127.0.0.1:4018`.
Use the ordinary `/users/log-in` password form. The local 0600 credential JSON
contains a `passwords` map keyed by email; inspect it locally without copying its
contents into receipts, tickets, screenshots or source control. The default path
is the system temporary directory's `ixway-demo-<database>-credentials.json`.
It is bound to the database, dataset, anchor and specification. Keep it for
restart; a missing or mismatched file for established passwords is refused.
Explicit `--credentials` is preferable when temporary files may be cleaned.

| Walkthrough | Account | Scope |
|---|---|---|
| Individual | `anika-brooks@larkspur.example` | Personal fixture traffic through immutable personal-key custody. |
| Engineering leader | `mara-ellis@larkspur.example` | Engineering unit and descendants; explicit default-project analyst membership supports personal/team queries without making organizational reads global. |
| Finance | `ada-kapoor@larkspur.example` | Organization aggregates; no prompt-content grant. |
| Platform operator | `dev-patel@larkspur.example` | Platform operator preset and supported configuration reads. |
| Local owner | `esme-tran@larkspur.example` | Owner; preparation uses this normally authenticated actor for checked commands. |

All 30 accounts are normally admitted and linked to fictional principals. Their
personal fixture keys are issued revoked; no usable inference credential is
returned. Normal browser authentication, session and access checks remain active.
The localhost listener has code reloading, watchers and debug errors disabled.
The read-only guard blocks machine API traffic and non-login HTTP writes, and
LiveView mutations are refused. This local guard is not public-hosting approval.
Some normal configuration pages can display controls whose writes are refused.
Registration, invitation activation and email-link issuance are refused even
through a websocket; normal password login/logout remain available. Saved views,
query definitions/pins and dashboards remain readable, but their write paths
also refuse the frozen runtime marker.

Start at Personal (`/me`) and follow allowed Organization, Spend, Efficiency and
Configure navigation. `/demo`, linked by the fictional-demo banner, explains the
provenance. Organization-wide aggregate readers also see its illustrative
finance appendix; individual and unit-scoped readers see provenance only.

## Evidence and financial meaning

All people, source documents, tool results, usage counts, timings and outcomes
are authored fixtures. This observation replay lane makes **zero provider calls**;
it does not exercise gateway transport or measure a model's quality.

- Extraction uses `demo-fixture` / `demo-fixture/catalog-v2`, matching exact
  stored digests to authored labels. It runs ordinary workers, normalization and
  anchors, with turn/call labels preceding session labels. Ineligible, skipped or
  failed work is disclosed rather than counted as completed coverage.
- An authored `Write` result supplies `docs/harbor-release-review.md` to the
  normal output detector and product-link path. It is simulated tool evidence;
  no real file, commit or deployment was produced by the replay.
- The workflow-inventory case carries one original result larger than 16 KiB
  into five later inputs. Its nearby rollout case carries its distinct original
  result into only three. Normal queued efficiency scans retain the product's
  four-input default and report exact source-hash coverage. Exposure is an
  investigation opportunity, never proof of unnecessary work or verified savings.
- Topology is representative but inert: three fictional tiers, literal
  loopback endpoints, disabled lifecycle, no provider credentials, no counting
  service or engine telemetry, and no external routing call.
- Fictional models have no price rows. Ledger costs remain **UNPRICED**. The
  separately labeled `larkspur-fictional-usd-v2` report uses actual stored replay
  usage and invented USD rates. It shows covered/uncovered requests and ledger
  pricing coverage; unknown counts have no amount, never a zero fallback.
  Illustrative amounts are not written into settled costs or claimed as invoices.

## Resume, inspect and remaining qualification

Rerun the same database, profile, extraction choice, window and cycles. Omit
`--anchor` to reuse the clock, and preserve `--credentials` for showcase accounts.
A completed replay rerun should report zero inserted requests. Ordinary digest
memoization avoids duplicate labels. Before a new efficiency scan, the showcase
refreshes PostgreSQL statistics on the seven relations the scan reads.
Completed efficiency scans with matching
window, configuration and method version are reused unless newly stored or
derived rows require another traversal. An expired interrupted manual scan is
blocked by the normal authority check before a fresh authenticated scan replaces
it. Foreign or executing jobs cause refusal rather than being drained.

Receipts include source revision/dirty state, catalog version/hash, clock,
request/session IDs, accepted versus existing rows, derivation and chain results,
phase coverage, and separately labeled illustrative economics. Do not interpret a
phase report or focused test as a completed full-corpus/browser qualification.

One process owns an import per database. `already_running` means wait for the
current process. `missing_manifest`, `manifest_mismatch`, `catalog_changed`,
foreign data or unsafe settings require inspection or a fresh owned database;
there is no force/adopt flag. `incomplete_storage` is not silently repaired by
ordinary resume. Missing derivation, incomplete jobs or failed chain checks must
be resolved before treating the run as complete. Retain error output and the
original specification after an interrupted run.

Fixture extraction refuses `unsettled_fixture_sessions` before enqueuing labels
when an explicit recent or future anchor produces sessions that are not yet
quiet. Wait for the normal session settling interval and resume the same
specification, or choose a fresh database with a settled clock. It does not
shorten the production quiet interval or invent closed sessions.

Stop the local server with its terminal interrupt and retain the database and
private credential file for restart. There is no database-deletion command.

## Recover by creating a fresh copy

```sh
MIX_ENV=test mix ixway.demo.reset \
  --source ixway_demo_v2_local \
  --database ixway_demo_v2_fresh \
  --credentials /tmp/ixway-demo-v2-fresh-credentials.json \
  --receipt /tmp/ixway-demo-v2-fresh.json
```

This reproduces the source's exact catalog, anchor, window, cycles and phase
choices in a new database. It preserves the source, including incomplete storage
or analytical jobs, and generates fresh showcase credentials. It does not repair
or clear the source in place. Use the new database and credential file with the
ordinary `--serve` command after a successful copy.

The source must be stopped. Its actual database identity, manifest, catalog and
owned data are checked under the same run lock used by imports. The destination
database and artifact paths must not exist; there is no overwrite or force flag.
Publication uses private staging and exclusive file creation. On failure, retain
the reported staging directory and destination database for inspection. A repeat
attempt uses a new destination rather than adopting a partial copy.

This recovery supports fixture replay/extraction/showcase profiles. The separate
gateway rehearsal profile is intentionally not a source for this command.

## Rehearse the real gateway against a local mock

```sh
MIX_ENV=test mix ixway.demo.gateway --dry-run

MIX_ENV=test mix ixway.demo.gateway \
  --database ixway_demo_gateway_v1 \
  --receipt /tmp/ixway-demo-gateway-v1.json
```

The rehearsal owns a separate manifest and traffic ledger; it never appends to
the 494-request showcase. Six fixed cases exercise buffered and streamed
Anthropic requests, a scripted 429 followed by fallback, a silent upstream
followed by keepalives and content, a midstream error, and OpenAI Chat ingress
translated to the Anthropic mock.

Both listeners bind literal IPv4 loopback on ephemeral ports. Only the fixed
mock configuration and one short-lived system key are admitted. The finite
client plan permits six requests and at most twelve mock calls; request timeouts,
storage synchronization and job drains are bounded separately. On completion or
failure, listeners stop, the key is revoked and the prior runtime is restored.

The receipt correlates observed dispatch/status, actual mock calls, request IDs,
captures and derivation. Existing application/environment/workflow headers stay
explicitly client-asserted provenance. The mock supplies token counts and scripted
failures. Complete token usage settles at the local default of $0.00. Incomplete
usage remains UNPRICED. A database with recorded wire
traffic is refused on rerun. Choose a fresh database for another rehearsal.

[ADR-0257](adr/architecture-decisions.md#adr-0257)
records why wire evidence and fresh-copy recovery remain separate.

## Observed-work rehearsal

`mix ixway.demo.observed` runs real Lemieux jobs in a fictional workspace
against a loopback protocol mock, with ordinary Ixway observation workers. It
never calls a provider and has no live mode. It needs a fresh database and a
fresh output directory, keeps every failed run, and uses the locked native
Lemieux dependency and a local container daemon:

```sh
MIX_ENV=test PGPORT=55439 mix ixway.demo.observed \
  --database ixway_observed_rehearsal \
  --root /tmp/ixway-observed-rehearsal
```

Pass `--docker-socket /absolute/path` to select another local daemon. Like the
fixture lane, its traffic is not model-quality, provider-invoice or
real-company evidence.
