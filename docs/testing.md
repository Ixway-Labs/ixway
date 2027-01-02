# Test reliability and review

## Full validation and focused iteration

`MIX_ENV=test mix precommit` is the final local gate. Contributors invoke it explicitly.
The repository ships no automatic Git pre-commit or pre-push hook. The gate
includes the Elixir checks, browser JavaScript contracts, Python workload and
Actions storage contracts, [Plumbline](#plumbline) and ordinary ExUnit tests. Python 3.11 or later, standard library
only, is sufficient for `mix test.workload` and `mix test.actions`; these contracts
require no Docker daemon or provider. The `python3` that macOS ships is older.
The qualification tests drive `openssl` to generate, sign and verify Ed25519
keys (`genpkey`, `pkeyutl -rawin`), which needs OpenSSL 3 or later on `PATH`.
The LibreSSL `openssl` that macOS ships can't, so put a Homebrew or other
OpenSSL 3 build first. The offline rehearsal tests run the watchdog with
`/usr/bin/perl` and its core modules, using a private stub for the container
runtime.

The ordinary ExUnit suite uses four fresh local VMs, assigning whole files exactly as CI does.
Shared-state modules retain serial execution within each VM; every shard must
pass. After they finish, the parallel runner checks each shipped shaping family’s
CPU budget in a separate VM with the same input and deadline. Precommit then
runs the sustained harness timing check alone
in a fresh VM on the first shard’s leased database. It stores its Temper run in
`harness-timing/` under the configured history directory. At 50 requests per second,
its worst observed scheduling slip must stay below the 20 ms arrival interval.
On Linux, install procps for the benchmark's resident-memory measurement
(`ps -o rss= -p PID`).
The runner prints its database prefix, elapsed time and complete log paths,
and waits for every shard even after a test failure. Each child must exit
successfully and print its ExUnit result. On Unix, SIGTERM fails an interrupted
suite even when every test that finished passed. Node 24 matches CI; the
browser contracts use Node's standard test runner and need no npm packages.
These are hook/unit contracts, not a real-browser layout or interaction audit.

Run the ordinary suite against a disposable PostgreSQL primary with `fsync`
and `full_page_writes` enabled. The composed inference listener checks both
settings at boot, including in its ordinary tests. Set `PGPORT` if the test
server runs on a separate port.

The parallel runner derives a stable database prefix from the worktree path.
Override it with `MIX_TEST_DATABASE_PREFIX` only for an explicitly owned namespace.
An exclusive namespace lease prevents concurrent parallel invocations from
sharing databases. On abrupt termination a lease may remain; inspect the owner
file named by the refusal and verify that invocation has stopped before removing
it. A lease is not permission to drop databases. Normal test transactions roll
back; the databases remain available for later runs.

For focused tests, set the same prefix explicitly for the worktree and use
ordinary `mix test test/path_test.exs[:LINE]`. `MIX_TEST_PARTITION` stays numeric
when `--partitions 4` selects a shard; namespace suffixes used by an unpartitioned
focused run must never be passed to that selector. Shared PostgreSQL advisory
locks and content-addressed fixture collisions are reasons to keep a module
serial or in its existing corpus group, even when it only uses a sandbox.

On constrained hosts, `MIX_ENV=test MIX_TEST_SERIAL=1 mix precommit` runs the
same gate with one ordinary test VM. Use `--seed` to reproduce a specific
order. File selections and diagnostic options such as `--trace`, `--slowest`
or a manual `--cover` select a single Mix test run and skip the full Plumbline
assessment. Use `MIX_ENV=test mix test.parallel` for the ordinary suite alone
without coverage instrumentation.

The ordinary suite excludes peer, live-provider and dedicated harness timing cases.
Run `mix test.distributed`, `mix test.harness_timing` or the named live
qualifications for those contracts. `mix test.fast` is the existing browser-excluding alias. The
current ExUnit suite has no tests tagged `:browser`.

Temper already records per-test timing. Reuse that data before rerunning a suite:

```sh
MIX_ENV=test mix run --no-start scripts/profile_test_history.exs .temper/local --run-id INVOCATION_ID
```

The report identifies the invocation, selection size, seed, SHA, dirty state,
runtime and partition. It ranks measured tests and module sums. Async sums
overlap and omit module loading/cleanup, so they are not wall-clock timings.
Without `--run-id`, the latest completed invocation may be a small focused probe.

## Plumbline

Run `MIX_ENV=test mix test.plumbline` from the root for the gateway gate used
by ordinary CI and precommit. The gateway must measure and protect **Level 5
(Type checked)**. Run `MIX_ENV=test mix plumbline.ci` from `sdk/elixir` for
the client, which has its own coverage floor and lock.

The gateway runs Plumbline's full plan under one database lease. Its coverage
step runs the ordinary tests once in four VMs, with warnings treated as errors.
Each VM exports line hits to a fresh directory. Every partition must pass and
supply a nonempty export. The partition fails if OTP reports that it could
not collect coverage for a module. Tests that unload code should use a
disposable module to preserve coverage of shared code.

`mix test.coverage` combines the hits so a line
reached in any partition counts once. The combined result must be **at least
90%** and meet the floor in `test/plumbline/standard.lock`. Inspect the HTML
under `cover/` in the printed temporary log directory for missed lines.
The shaping and benchmark timing checks run separately without instrumentation.

Plumbline also runs Dialyzer and fails on unused warning filters. CI retains
the separate types job for its GitHub annotations. Use
`MIX_ENV=test mix plumbline.climb` to inspect the latest assessment.

Each project has a `test/plumbline/standard.exs` with observable scenarios,
tagged ExUnit cases in `behavior/` and API contracts in `api/`. A skipped,
missing or ambiguous proof fails the check. For a quick iteration on one
boundary, set an owned database prefix as described above and use the focused commands.

```sh
MIX_ENV=test mix test test/plumbline/behavior/budget_test.exs
MIX_ENV=test mix plumbline --only obligations
MIX_ENV=test mix plumbline --only api
```

The gateway challenges comparisons, arithmetic, logic and conditions in the
functions listed in `scripts/plumbline_challenge.exs`. The client challenges
the entire intent module. Plumbline changes code in disposable test VMs and
checks the original before and after. Inspect the JSON under
`cover/plumbline/challenges/` (including `focused/` for the gateway) when a
change survives. Add a test that distinguishes the promised behavior, or
simplify redundant logic. A compile-invalid change provides no evidence.

To strengthen an existing scenario, keep its primary test and add an ExUnit
test under `test/contracts/strength/` with the same `obligation` and `scenario`
tags. For example, `MIX_ENV=test mix plumbline.behavior --scenario extraction.closed_turn/latest`
runs the original proof and the check that an open turn stays out of the digest.
Run `MIX_ENV=test mix plumbline.ci` to assess the addition, then
`MIX_ENV=test mix plumbline.lock` to preview its separate contract entry.
The gateway gate requires that entry, even when the primary digest is unchanged.

The gateway lock covers all five levels, including both Credo checks, plus API
contracts, scenarios, architecture and mutation checks. Split files before
they exceed 1,500 lines. Keep the public entry point and its tests stable
when moving responsibilities into smaller modules.

The gateway also requires Plumbline’s standard Doctor policy. Document
modules and public functions, specify their arguments and results, and
declare struct types. Doctor requires 100% coverage of the modules it
checks and excludes `test/support/`. Run
the same policy directly for a focused report.

```sh
MIX_ENV=test mix doctor --config-file deps/plumbline/priv/doctor.exs --raise --failed
```

Use `mix test.plumbline` for the full gateway check. The repository command
rejects failed, advisory or missing required checks, policy overrides and an
incomplete lock. A higher coverage result can pass without rewriting the lock.
Review a higher floor explicitly when it is sustainable across environments.

Treat each project's `standard.lock` as a review boundary. A deliberate API,
proof or policy change needs the old and proposed contracts reviewed together.
For an approved replacement, keep the original lock for comparison outside
the checkout, run a fresh assessment without it in an isolated checkout and
preview `MIX_ENV=test mix plumbline.lock`. Use `--write` only for an intentional
proposal. Check the diff for lost scenarios or lower standards and rerun the
project gate with the proposed lock. CI never rewrites a lock.

## Tracking application performance

Use the [local Benchee suite](local-benchmarks.md) to check whether a change
makes a real operation faster or slower. For a sensitive path, compare the
function and the journey that uses it. This example pairs token allocation with
the time to store and derive a committed stream on the PR identified by `PR_URL`.

```sh
./scripts/bench track --family observe.attribution --journey stream-committed --pr "$PR_URL"
```

Periodically run `./scripts/bench track --pr "$PR_URL" --publish` on a quiet
host, especially after a series of related changes or during deployment
preparation. It compares the PR with its merge base and attaches graphable
results to the PR. Review both improvements and regressions against earlier
runs with comparable fixtures and environments. The full profile is advisory.

When a route, workload or completion condition changes, update the matching
case or journey in `bench/local/`. Keep its catalog entry and the assertion that
proves the operation finished correctly in sync. Give a materially different workload
a distinct case name so its history stays interpretable. If the benchmark harness uncovers
a recurring slowdown, capture the input shape in a bounded synthetic fixture
and update the [benchmark harness feedback mapping](local-benchmarks.md#feed-a-benchmark-harness-finding-back-into-ixway)
so the next report selects that case.

### Comparing Phoenix HTTP adapters

Start a disposable release with `IXWAY_EXPERIMENT_ROADRUNNER=true` to serve the
Phoenix endpoint through Roadrunner. Omit the variable for the Bandit control.
Use the same release build, workload, runtime limits and synthetic upstream
for both arms. Start each run with a fresh database and report throughput,
latency, stream completion and settlement together. `mix bench.overhead`
hosts the gateway plug directly on Bandit, so use the running Phoenix endpoint
for this comparison. Roadrunner 0.18 closes HTTP/1.1 connections after
chunked responses. Keep connection reuse enabled on the load client so the
comparison includes the new connections this behavior requires.

### Gateway and routing benchmarks

The gated benchmarks below are maintainer tooling. Public guides describe
what they measure and link here instead of naming the tasks.

```sh
MIX_ENV=test mix bench.overhead --check   # paired + sustained HTTP lanes, gated by bench/budget.json
MIX_ENV=test mix bench.overhead --page    # publish a fresh run as docs/performance.json and .md
mix bench.page                            # regenerate docs/performance.md from the committed report
MIX_ENV=test mix bench.routing_plan --dynamic --windows 600   # add --regression stall to see it fail
MIX_ENV=test mix bench.routing_plan --codex --dynamic --windows 600
MIX_ENV=test mix bench.system_one --check # add --regression to see it fail
```

`docs/performance.md` is generated by `Ixway.Bench.Page`; the page test fails
when it differs from `docs/performance.json`. The routing-plan run measures
compiled interval lookup and uncontended fenced admission (with `--codex`,
scoped quota admission from a synthetic managed account). The System One run
measures strategy ranking under cold, warm, expired and unavailable caches.
Neither measures HTTP, provider throughput or OAuth.

## Running GitHub Actions

Ready pull requests test GitHub's simulated merge. Drafts check commit sign-offs
and run the selected workflow lint, JavaScript, Python SDK, Connect and TypeScript
checks. Marking a draft ready starts the full path-selected gate on the same
head. Converting it back to draft cancels the superseded run. Only a ready PR
can produce a merge verdict and receipt.

Core changes run the ordinary suite, compilation, dependency and source security checks, formatting, Credo, Reach,
xref and docs. The ordinary suite runs the settlement durability contract against
PostgreSQL 19. The changed paths can also select peers, populated migrations,
overhead, seed probes, gateway Dialyzer and Chrome. The populated-upgrade job also
boots the assembled test release with two tenant assignments through PgBouncer
and checks both restricted logins across backend replacement. Each
SDK runs its own source tests when its package changes. Changes to client-facing
interfaces such as model discovery, wire formats, telemetry and the control MCP
select all SDKs and Connect. Keep the interface paths in `scripts/ci_contract.py`
current when adding a client API. CI combines the checks for every changed path.

| When a PR changes only these files | Source checks |
|---|---|
| Dependabot configuration, the PR template, contributor notes or research Markdown | The required merge checks still run. GitHub validates Dependabot configuration separately. |
| Known maintenance and release workflow YAML, or actionlint configuration | Workflow lint and the existing tooling contract tests |
| Root README, agent guidelines, Markdown guides directly under `docs/`, or ADRs | Gateway compilation, documentation checks and focused tests for ADR citations, the API error table, the Ollama example and the generated performance page |
| Root changelog | Compilation, documentation and release tooling checks |

Run the display rules while editing template copy or navigation.

```sh
MIX_ENV=test mix test test/ixway_web/display_rules_test.exs
```

Embedded configuration guides, shared conformance files, the source workflow,
its composite actions, the selector itself and unclassified paths run the full suite.

The Chrome job checks anonymous redirects, email validation and registration
navigation. A disposable owner signs in with a password, checks private mail
status and refreshes webhook receipts, creates and dismisses a one-time
invitation, reassigns an application key during offboarding, and cancels
rotation and revocation after review. The owner also previews and publishes
news, registers and uses a discoverable passkey, and removes it after signing
in with a password. The run uses an isolated database, a private mail sink and
a virtual authenticator. Live-provider delivery requires separate verification.

Pull requests, including forks and Dependabot, run their source and title checks
on isolated ephemeral runners that the project maintains. Each job gets a fresh
runner, and GitHub controls admission and approval for fork pull requests. Main
pushes and manual qualification use the same runners. The gateway timing gate
runs on a dedicated runner with no other jobs, and reserves one CPU for its load
generator so the measured gateway and PostgreSQL do not share it.

**PR / merge ready** requires every selected result to succeed. **Fast suite**
carries that same verdict for installations using the previous strict ruleset.
Keep the independent **Semantic PR title** requirement, which also runs on title
edits. On GitHub, retain the up-to-date requirement. Once the new gate is on
the default branch, the required checks can be simplified to **PR / merge ready**
and **Semantic PR title**. Until then the existing rules already enforce the new
gate through **Fast suite**.

On a push to main the workflow compares the successful PR attempt, its synthetic
merge parents and tree with the landed commit. A matching result records
eligibility for this main SHA. Missing, ambiguous, expired and rebased evidence
selects the full source suite. A new push does not cancel verification of an
earlier main SHA. Protected cache warming runs independently when its build inputs change.

**Full qualification** dispatches every source check on the chosen ref. Changes
to that ref require new evidence. Packaging and native image qualification run
in the release workflows; see [Releasing](releasing.md).

## Selecting part of the suite

Use the worktree-owned database prefix described above. Select a subsystem by
directory, or a test by the kind of evidence it provides.

| Selection | Command | What runs |
| --- | --- | --- |
| Generated inputs | `mix test.property` | Every StreamData `property`, including properties alongside ordinary examples in the same module |
| Known defects | `mix test.regression` | Ordinary tests explicitly tagged with a previously observed defect, including reproduction cases and their controls |
| One change's regressions | `mix test --only regression:345 test/ixway/batches` | Tagged tests for that issue or PR in the named directory |
| Observation | `mix test test/ixway/observe` | All ordinary observation tests under the directory |
| Gateway ingress | `mix test test/ixway_web/plugs` | All ordinary plug tests under the directory |
| Concurrent cases | `mix test --exclude async:false` | Ordinary tests in modules that allow async execution |
| Serial cases | `mix test --exclude async:true` | The complementary ordinary selection, including tests with shared state |
| Harness timing | `mix test.harness_timing` | The real 50 RPS launch schedule against the local HTTP stub, with the same 20 ms threshold as precommit |
| Peer nodes | `mix test.distributed` | Tests tagged `:distributed` with the peer boot server enabled |

For example, `mix test.property --seed 41000` replays generated inputs, and
`mix test.regression test/ixway/pricing` narrows the defect selection to
pricing. `mix test.distributed test/ixway/metrics/settlement_performance_test.exs`
runs just the peer case in that otherwise ordinary module. The full peer
command lets ExUnit discover registrations across the entire test tree.

The property and regression aliases scan test source for their declarations
and pass matching files to ExUnit, which decides which individual tests run.
This avoids compiling the entire test tree for a small selection. Where a macro
or case template outside a test file declares its cases, use native
`mix test --only test_type:property` or `mix test --only regression` for full
discovery. Pass `--dry-run --trace` to either form to inspect the selected
identities without executing their test bodies. With an explicit path the
aliases delegate file selection to Mix. Use ordinary `mix test path:line` for a single test.
Use `mix test.js`, `mix test.workload`, and `mix test.actions` for JavaScript,
workload, and Actions contracts respectively.

Keep the declaration in the owning `*_test.exs` file. StreamData registers
the property tag automatically. Add `@tag :regression` to a test that would
have failed on an identified earlier implementation, and say what that
implementation did in the test name or a comment, not with an issue number.
Use `@moduletag` or `@describetag`
only when every affected case belongs. A test of a feature whose name happens
to contain “regression” still needs the same evidence. Keep peer, live-provider and wall-clock benchmark checks in their dedicated
opt-in selections. ExUnit includes a test when
**any** positive tag matches, so combining `--only` flags selects their union.
The ordinary full gate includes both generated inputs and tagged regressions.

## Test scope and cost

Keep pure formatting and encoding tests independent of login, traffic and SQL
fixtures. Retain integration tests for wiring, authorization, money, real sockets
and peers. Prefer an independent expected result or a controlled negative case:
two encoder calls agreeing cannot establish compatibility, and hashes from two
settled requests differ in sequence and time even when field framing is broken.

Exercise the real boundary with the smallest sufficient corpus, including both
sides of a cap and the omitted sentinel. Batch reader-only fixture inserts with
constraints enabled instead of shrinking production limits. A corpus group
serializes its own members; application-environment mutation still requires
`async: false`. Optimize test work before changing concurrency, and compare
matched selections with the same seed and runtime. Report whole-suite wall time
separately from per-test timing changes.

Ask UI integration tests join multi-request questions with
`IxwayWeb.AskUI.await_question/1`. Its bounded completion wait covers provider,
tool, rendering and audit work; it is not a response-time assertion. A controlled
delayed-provider case checks that no answer or completed audit appears early.
Application deadlines and explicit timeout/cancellation assertions keep their
own contracts; do not raise the global wait to accommodate one workflow.

Shared sandbox owners serialize root views, sticky child authentication and
background reports on one connection. The test-only queue target uses the
existing 15-second operation deadline, allowing a valid report to finish before
a waiting reader is shed. Query and ownership deadlines retain their bounds;
production pool overload settings are unchanged. Controlled slow-query cases
verify queued reads and authenticated page completion. Multi-page tests await
the root and nested views before mounting another page on that shared owner.

## Populated authorization upgrades

The CI populated-upgrade drill runs separately from `mix precommit`. Run it
when adding or changing migrations, using an isolated test build:

```sh
MIX_ENV=test mix run --no-start scripts/qualify_populated_upgrade.exs
```

It creates and removes uniquely named disposable databases using the test Repo
connection. It checks successful upgrades, refusal of invalid legacy data, and
recovery from the premigration snapshot. Its synthetic historical baseline
omits authorization migrations and their explicit dependents, including later
dated migrations. A new migration that reads authorization columns must join
the forward-upgrade set; a chronological version alone does not classify it.
Keep the real migration's prerequisite checks intact and verify that deferred
migrations actually run during both successful and recovered upgrades.

## Live provider and fixture checks

These checks are excluded from `mix precommit` and ordinary CI. Public guides
say what they establish and link here for the commands.

### Live provider suite

`mix test.live` runs the cases listed in
[OpenAI-compatible providers](providers-openai-compatible.md#live-tests)
for every preset whose credential is set. Its variables (never `IXWAY_*`,
which the test runtime clears):

- `LIVE_<PRESET>_API_KEY`, for example `LIVE_GROQ_API_KEY`,
  `LIVE_OLLAMA_CLOUD_API_KEY`, `LIVE_BEDROCK_OPENAI_API_KEY`.
- `LIVE_<PRESET>_MODEL` overrides the chat model. By default the suite uses
  the cheapest paid, tool-capable, text-output catalogue model that the
  provider's own model list still serves, where discovery can ask.
- `LIVE_<PRESET>_EMBED_MODEL` names an embedding model; the default is the
  cheapest catalogue embedding model, when there is one. A model the
  provider's catalogue does not carry (DeepInfra's `BAAI/bge-base-en-v1.5`,
  Cloudflare's `@cf/baai/bge-small-en-v1.5`) runs through a provider-less
  copy of the connection, because a hosted catalogue connection serves only
  ids the catalogue or the provider's confirmed list establishes.
- `LIVE_<PRESET>_URL` overrides the endpoint; Bedrock and Azure need it.
- `LIVE_OLLAMA_URL` (and optionally `LIVE_OLLAMA_MODEL` and
  `LIVE_OLLAMA_EMBED_MODEL`) runs local Ollama through all three dialects and
  both translations into Responses and Anthropic.
- `LIVE_DUMP_DIR` writes each response body, scrubbed of the credential, for
  building contract fixtures.

Keep keys in a file outside the repository and export them for one run:

```sh
set -a; . ~/.config/ixway-eval/providers.env; set +a
MIX_ENV=test mix test.live
```

### Provider configuration and System One checks

The Ollama Cloud pool template in
[Ollama](providers-ollama.md#validate-and-qualify) is parsed by its own test,
without contacting Ollama or changing settings:

```sh
MIX_ENV=test mix test test/ixway/operator/ollama_cloud_pool_configuration_test.exs
```

The opt-in `:jev_live` test checks a hosted
[System One judge](configure/judges-and-experiments.md#system-one-endpoints)'s
transport and ledger path. It is excluded from normal CI and makes four
synthetic calls with a privately supplied `JEV_API_KEY`:

```sh
MIX_ENV=test mix test test/ixway/routing/intelligence/worker_test.exs --only jev_live
```

### Isolated local-consumer fixture

The [local inference](local-inference-fleet.md) consumer slice has a
disposable end-to-end fixture. Use an owned test database and build, with
ports 44109 and 44110 free. Ordinary CI runs the smoke check against the
verified gateway build in its own database. To inspect the fixture in a
browser as well, build the assets and add `--serve`.

```sh
MIX_ENV=test mix assets.build
MIX_ENV=test MIX_TEST_DATABASE_PREFIX=ixway_local_consumer \
  mix run --no-start scripts/local_inference_walkthrough.exs \
  --smoke --serve --artifacts /tmp/ixway-local-consumer
```

The script refuses non-test mode, a configured database URL or an unowned/
populated database unless explicitly resuming its own fixture. It migrates,
serves a private deterministic engine, uses the real gateway/writer, drains
derivation and requires every offered request plus a complete traffic audit.
The packet records source/script hashes, runs, requests, artifacts and failures.
Do not point it at a shared engine. Without `--smoke`, it opens an empty UI.
`--resume` applies only to that same disposable fixture database.

## Evaluating an Ask model {: #evaluating-an-ask-model}

`mix ixway.ask.eval` measures whether a configured [Ask](ask.md) model's
answers are true.

Whether a model *can* call a tool is what the loop reports. Whether its
answers are **true** is a separate question, which this evaluation answers.

Each question in `bench/ask_eval/questions.exs` carries ground truth the
harness derives itself, and an extractor turning that result into the
facts the answer has to contain. The model is then asked the question
through the real loop, against the running gateway, and scored:

| Fact | Passes when |
|---|---|
| `id` | the exact string — a model name, a key name, a session id — appears in the answer |
| `number` | the answer states a number within a tolerance (1% of the expected magnitude by default; `$` and thousands separators stripped) |
| `ratio` | the answer states it either way: `0.25` or `25%` |
| `partial_list` | the answer says the list is partial — asked **only** when the ground truth itself came back `more` or `truncated` |
| `absent` | the answer does **not** contain the string — the forbidden fact, for questions scored on what must not be said |
| `citation` | the answer cites `docs:<section-id>` **and** a successful `read_docs` in that question returned the section |

**Where ground truth comes from decides what a question can catch**
(ADR-0079). A question carrying a `spec` has it run through
`Ixway.Query.run/3` under the universal scope — cheap, and it holds the
question to the published grammar, but the surface is then both examiner
and examinee and cannot see its own errors. A question carrying
`ground_truth_sql` has that SQL run read-only on `Ixway.QueryRepo`,
outside the surface under test: it can pin a window the surface would
default, ask something calendar-relative the surface answers as a rolling
window, and state a figure the surface never computes. Both forms use the
same extractor vocabulary, so a question moves between them without its
facts being rewritten.

Fourteen questions ship. Seven are `spec` questions and grammar-shaped:
top models by spend, the most expensive session, requests per key, error
rate by backend, the busiest session's turn count, outputs per
repository, and one deliberate aggregate-don't-list trap ("list the
requests from the last 24 hours") whose only fact is the partial-list
disclosure.

The other seven are SQL, and are the accuracy half — **questions the
surface cannot grade itself**: what we spent *yesterday* (with the
rolling-24h figure forbidden), whether routing's saving is a saving, how
long a response is in words (with the token-to-word conversion forbidden),
which repositories outputs landed in and how many landed in none, what the
local Ollama legs cost (unpriced is not free), Opus against Haiku per
priced request (with the unpriced-as-zero figure forbidden), and which
model burns the most tokens. Every expected value and every forbidden
string is read out of the SQL result rather than written into the file, so
the set does not go stale as the plane grows.

The configuration set in `bench/ask_eval/configuration.exs` checks whether
Ask cites a guide section it actually read, retrieves current setting values,
and respects the caller’s access. For example, the spending-threshold question
requires a live settings citation. The finance-role question checks for
disclosure of backend names, and a managed-installation case checks that
a host-hidden setting stays private.

    $ mix ixway.ask.eval
    $ mix ixway.ask.eval --questions bench/ask_eval/configuration.exs
    $ mix ixway.ask.eval --mode single_query
    $ mix ixway.ask.eval --model qwen2.5-coder:32b --only top_models_by_spend
    $ mix ixway.ask.eval --markdown

**Reading the score.** `facts` is matched over expected; the overall
score is that ratio across the set. Two structural columns sit beside it
and neither is folded in. `grounded` is the outcome being `answered` — an
answer that ran no query and an answer that ran four and still got the
number wrong are different failures, and the second is the one this task
exists to find. `budget` is `hit` when the loop stopped at
`max_tool_calls` **while the model was still calling tools**, which means
the answer came out of an interrupted investigation rather than a wrong
one; both are summed in the summary line. `fabricated` counts UUIDs in
the answer that no executed query returned; it is a signal, not a point.
A fact whose ground truth is absent on your plane (an empty result, a
null cell) is dropped rather than failed, so `expected` is what was
actually checkable.

Two things to know before running it. It spends real tokens: every
question is a live `ixway_ask` request on the `ask` key, settled, priced
and audited like any other, and the run prints the total. And it is a
Mix task that compiles the source checkout it runs from. It switches Oban's
queues off, so it does not claim background jobs from your deployment, but
it rewrites that checkout's `_build`: run it from a checkout no serving
instance is using — or drive the same evaluation in-process on the running
node:

    {:ok, config} = Ixway.Ask.Config.resolve()
    Ixway.Ask.Eval.run(Ixway.Ask.Eval.load(), config: config)

`run/2` is synchronous and a question takes on the order of 30 seconds
against a local model, so spawn an unlinked `Task` if the caller cannot
wait for the whole set.

### Evidence and limits {: #ask-evaluation-evidence}

Evaluate the configured model and transport on the intended question set.
Retain groundedness, checkable facts, fabricated identities, interruptions,
latency, complete/unknown costs and the exact source/dependency identity.
Earlier evaluation runs with local and hosted models do not recommend a
current model or cover work-report answers.

## Passive history

Temper 0.4 records ExUnit outcomes alongside the normal console formatter.
History stays under `.temper/`, outside Git; the dependency is dev/test only
and runtime-false. Nothing is sent to a collector. The suite's application
startup, SQL sandbox, exclusions and assertions keep their existing behavior.
[Decision](adr/architecture-decisions.md#adr-0200).

## Local iteration and review

Use a database partition owned by this worktree for **every** test command,
including the final gate. Ecto's sandbox isolates tests within a VM; it does
not isolate another worktree's migrations or unsandboxed writes. For example:

```sh
export MIX_ENV=test
export MIX_TEST_DATABASE_PREFIX=ixway_my_review_
mix test test/ixway/gateway/admission_test.exs
mix temper.report
mix temper.doctor
```

While a development gateway is running, keep compiling tasks in the test
environment. Do not compile over its `_build/dev` tree.

The shared-storage conformance test starts a disposable schema in its own
database with two separately authenticated, restricted PostgreSQL logins. Its
test database owner needs CREATE DATABASE and CREATE ROLE, as supplied by the
CI PostgreSQL service. Run it against a disposable server to exercise real
backends and role grants.

```sh
MIX_ENV=test mix test test/ixway/shared_runtime
```

On the disposable migrated server, collect relation ownership, grants,
indexes, triggers, partitions, routines and policies with the read-only
`psql -X -f scripts/shared_runtime_catalog.sql` query. The catalog regression
requires a review of new top-level objects before they get an ownership
classification. The RLS fixture is isolated from the shipped migration tree.
`routing_storage_test.exs` also runs the full ordinary migration tree in its
own database, populates the original routing tables, and invokes the packaged
routing-state conversion under separate migration authority. It checks that the
same physical backends can serve distinct tenant rows with colliding logical
IDs after a commit or rollback and expose no tenant rows without a binding.

Before reviewing changes to timers, monitors, named processes, environment
overrides, asynchronous database work or LiveView consumers, repeat the changed
tests **together with neighboring producers/consumers**:

```sh
scripts/test_stress.sh test/ixway/observe/tail_digest_test.exs \
  test/ixway_web/live/request_live_mode_test.exs
TEMPER_RUNS=5 TEMPER_SEED=867530 scripts/test_stress.sh test/ixway/gateway/admission_test.exs
# No targets: the small shared-state selection in scripts/flaky_test_targets.txt.
scripts/test_stress.sh
mix precommit
```

The runner makes 2–10 sequential attempts (default three) in fresh VMs, with
consecutive recorded seeds. It keeps the existing sandbox/database partition,
retains full attempt logs in a printed temporary directory, reports history,
checks recording, and returns failure if **any** attempt fails. It accepts
existing test files or `file:line` targets, rather than arbitrary Mix flags.
It does not retry until success. Full-suite repetition remains an explicit
investigation using ordinary `mix test --seed …`; it is not added to precommit.
Fresh VMs expose startup and order dependence but cannot guarantee any specific
interleaving. A selected subset cannot reproduce every full-suite interaction.

Read history before spending time reproducing an old problem. After a failure,
start with its file/line and recorded seed, then include the original selection
and relevant producers. A singleton consumer can pass alone while failing after
a leaking producer. Preserve the failing attempt and explain the repair; a
later pass does not establish that the failure was harmless.

## What the evidence means

Temper calls a test flaky when it both passes and fails on the same **clean**
Git SHA. Uncommitted-tree divergence is a lower-confidence suspect. A failure
on one commit followed by a pass after a fix is not flakiness. Skipped/excluded
tests and records without a SHA cannot establish a finding. One pass, or several
passes, is not proof of stability. Its `--min-runs` option filters evidence;
it does not run more tests.
[Upstream detection contract](https://github.com/volcov/temper#how-detection-works).

The report groups by test and SHA, **not** runtime, database contents, machine,
selected tests or concurrency. Inspect those differences and the failure before
concluding that an intrinsic race exists. The records contain runtime versions,
partition, seed and CI identity; attempt logs retain the invocation/selection.
Infrastructure outages, leaked state and incompatible runtimes can also produce
same-SHA divergence. Errors printed by background tasks in a passing suite are
not, by themselves, a failed test. This records observed instability; it does
not statically predict future races or diagnose their causes.

Review the usual seams: serialize application-env/named-process mutation with
`async: false`, drain coalescing producers before another consumer mounts, use
`Ixway.GlobalState.isolate/0` at both ends where appropriate, give background
database work explicit sandbox ownership, await an observable completion rather
than a sleep, and anchor rolling-window fixtures to the current clock. Raising
timeouts or excluding a test is not an automatic response to a Temper finding.

## CI history and proactive probes

Ordinary and distributed source checks record separate Temper histories.
The seed and order job runs the shared-state selection three times in fresh VMs
on the tested commit and retains its own history. Any failed probe fails the gate. Historical findings
remain advisory and appear in the job summary and report artifacts; the doctor
checks integration health, and a separate freshness check refuses a job that
only restored old history without recording new outcomes. Release-candidate
distributed qualification and promotion retain independent histories too; this does not
trigger a release. Older promotion candidates without Temper use their existing
qualification gates.

Cache lineages separate lane, OS and BEAM versions; immutable keys include the
run ID and retry attempt. Restore falls back to the same lane on main. Explicit
save and artifact steps run after failures. History is pruned to 30 days and
the latest 25 SHAs. Before pruning, the action exports only bytes appended by
the current job, including suite summaries and all fresh-VM probe attempts.
The restored prefix must still match its recording baseline; unchanged or
rewritten history fails the recording check instead of uploading old outcomes
as fresh evidence. Inspectable artifacts contain these new records, cumulative
reports and current probe logs, rather than another copy of inherited history.
Ordinary CI Temper artifacts live for 3 days after successful jobs and 5 days
after failed or cancelled jobs; successes are kept because flake analysis across
runs compares passes with failures. Release candidates and promotion upload on success too and keep 14 days either
way: their evidence gate precedes performance/publication checks that can still
fail later. Candidate native jobs and the weekly release image scan retain available image, workload and campaign diagnostics
for 14 days, including evidence from failed qualifications. An artifact upload error raises a warning
annotation and a job-summary note but does not fail a job whose tests and
recording checks passed.
Hidden-file upload is enabled because `.temper` is hidden. Caches are best
effort: eviction or branch scoping can reset accumulated evidence. No cache hit
is required to test.

CI records the actual checked-out Git SHA and dirty state at suite startup,
including promotion's candidate checkout and any precommit-generated edits.
Do not replace that with a PR head SHA when testing a merge commit, or force a
dirty local run clean using `TEMPER_SHA`. The runtime and subset boundaries
still need review even with correct Git metadata.

The probe's complete logs and target list are uploaded with the history and
reports, but stay outside the history cache to avoid accumulating old logs.

Download job artifacts from one or more runs and merge them separately from
local history:

```sh
gh run download RUN_ID --pattern 'temper-*' --dir /tmp/ixway-temper-artifacts
mix temper.merge --output .temper/imported/history-0.jsonl \
  '/tmp/ixway-temper-artifacts/**/history-*.jsonl'
mix temper.report --history '.temper/imported/history-*.jsonl'
mix temper.report --json
mix temper.clean --older-than 30 --keep-shas 25
```

Source jobs cache test dependencies and type-analysis builds by runtime and
build inputs. Fork and Dependabot pull requests use separate cache keys, and
GitHub scopes their writes to the pull request. Caches are best effort; no
cache hit is required to test.

Bare `mix temper.clean` deletes history; use retention flags for ordinary upkeep.
Local histories are per worktree and are not automatically pooled with CI.
[Upstream history/CI contract](https://github.com/volcov/temper/blob/v0.4.0/guides/ci-recipes.md).

## Reproducible controlled experiment

```sh
MIX_ENV=test mix run --no-start scripts/qualify_temper.exs
```

This creates independent temporary Git/Mix fixtures using the installed Temper
and Jason dependencies, without starting Ixway or touching its database. A
deliberately seed-sensitive test passes twice and fails once on a real clean
commit. The repeat runner returns failure and Temper reports that test with its
failing seed. An uncommitted-edit control produces a suspect; a failing commit
followed by a fixed commit produces no flake. Fixture histories and full logs
remain at the printed path. Deliberate failures stay outside the normal suite.
