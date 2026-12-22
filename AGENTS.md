# Agent guidelines

## Product and context

Ixway is an open-source LLM gateway on the BEAM: faithful proxying, spend and
usage insight, and evidence-backed routing for homelabs and enterprises.
One OSS installation serves one organization with multiple users and projects.
Reusable tenant enforcement belongs in core under ADR-0291. Hosted
organization selection, placement and proprietary efficacy/advanced analysis
live outside this repository. The core must work without them.

Start with [the documentation map](docs/documentation-map.md). Read only the
relevant section of [architecture](docs/architecture.md), the
[roadmap](docs/roadmap.md) and the affected modules/tests. Operator behavior
belongs in guides; implementation belongs in module docs/tests. Product
purpose and the OSS/hosted boundary open the architecture guide. Use the
[decision registry](docs/adr/architecture-decisions.md) for rationale by topic
or to resolve an ADR number. Keep its anchors and clause aliases stable.
Research notes, strategy and maintainer runbooks do not belong in this repository.
Do not recreate a stage plan or per-change delivery log.

For issues, pull requests and commit sign-offs, follow [the contribution guide](CONTRIBUTING.md).

## Work safely

- Inspect branch, worktree and existing changes first. Preserve unrelated work;
  isolate edits when another task owns the checkout.
- Do not compile over a live development server's `_build/dev`. Use
  `MIX_ENV=test`; even half-saved source/config can interrupt proxy traffic.
- A dev Mix task that starts the app can claim real Oban jobs. Use in-process
  APIs for live maintenance or a task that explicitly disables queues.
- Do not edit dependencies, build output, generated assets/theme blocks or
  migrations that have shipped. Change the generator or add a new migration.
- Keep credentials and captured content out of logs, committed examples and
  evidence packets. Follow current scope/disclosure checks for every read.
- No new dependency for a small problem; ask before adding one.

## Architecture rules

- No Postgres or local ML serving on the gateway request path. Auth, budget and
  routing read local snapshots; `.reach.exs` enforces the boundary. Do not widen
  boot/admin exceptions to permit request-time reads.
- Matching dialects use byte-faithful passthrough; translation records losses.
  Preserve provider extensions, signatures, system order and cache prefixes.
- Carry the latest conn through reads, keepalives and errors. A committed stream
  needs in-band errors. Preserve Pump ownership and drain supervision order.
- Hash the protected bytes settlement stores. Never rewrite after preparation
  or make redaction/identity conditional on capture retention.
- Use `CaptureBody`, `Blocks.Sequence` and `Accretion.thread_rows/1` for logical
  bodies, inputs and threads. Physical rows can be chunks or suffixes. Release
  dependent sequences before replacing base rows; hold the reference lock when
  adding content references. Notify Derive only after storage completes.
- Provider usage prices requests; local tokens only weight attribution. Missing
  prices/usage/costs stay unknown or UNPRICED, never zero. Subscription API
  equivalents and hypothetical savings are not invoices.
  An undeclared local/subscription price is the operator's policy (ADR-0300).
- Ordinary key budgets use approximate preflight estimates and asynchronous
  spend counters. They do not guarantee a hard dollar ceiling or price missing
  meters. A successful relay does not prove durable observation or derivation.
- For new user-linked data, update the account export inventory, document the
  export fields and retention or erasure treatment, and test the ownership
  boundary. Include indirect associations in review as well as foreign keys.
- Current capabilities, project scope and disclosure govern access. Attribution
  identities, supplied roles and UI visibility confer no authority.
- Model eligibility precedes placement. A second URL is not extra hardware;
  unknown engine completion retains custody. Preserve requested-tier floors,
  explicit fallback triggers and all monetary authorization checks.
- Cross-node request signals are coalesced, never a new per-request broadcast.
  Libcluster connects peers; Oban coordinates durable work through Postgres.
  Define partition/duplicate behavior before adding singleton machinery.
- Extraction, session analysis, ephemeral analysis and fingerprint contribution
  have separate consent boundaries. Pinned model revisions are hashes; an empty
  keyword override does not disable deep-merged configuration.

The [architecture guide](docs/architecture.md) explains these contracts and names
the owning modules. Read that section before changing its seam.

## Validation

Use focused checks while iterating. Before declaring local work complete, run
**`MIX_ENV=test mix precommit`**. For a PR whose current merge tree has a green
source gate, cite that run and its selected checks without rerunning equivalent
checks locally. `mix.exs` owns the exact gate: audits, compilation,
formatting, Credo, architecture, dependency rules, xref, security, docs,
JavaScript contracts and the full ordinary ExUnit suite in four local VMs.
After those VMs finish, precommit checks real benchmark launch timing separately.

[Plumbline](docs/testing.md#plumbline) protects Level 5 (Type checked) in
precommit and ordinary CI. Use `MIX_ENV=test mix test.plumbline` for the
gateway and `MIX_ENV=test mix plumbline.ci` in `sdk/elixir`. The gateway
combines line hits from all ordinary partitions and requires at least 90%.
Fix surviving mutations, Doctor and Credo findings, Dialyzer warnings and
unused filters. Keep files within 1,500 lines. Review API, behavior and lock
changes together.
Do not weaken checks or retry to green.

[Testing](docs/testing.md) owns database isolation, history and bounded flake
probes. Use an owned `MIX_TEST_DATABASE_PREFIX` for focused tests; the parallel
runner derives one from the worktree and leases it. Numeric
`MIX_TEST_PARTITION` selects CI shards. Node is required for JavaScript checks.

Use the [local Benchee suite](docs/testing.md#tracking-application-performance)
when a change could affect request latency, page loads or background processing.
Periodically compare the full profile on a PR to catch shifts outside the path
you changed. These runs are advisory. Keep the affected benchmark and its
correctness assertions in step with the production path.

Additional checks follow the changed contract:

| Change | Additional validation |
|---|---|
| Distributed/runtime coordination | `MIX_ENV=test mix test.distributed` |
| Gateway hot path | `MIX_ENV=test mix bench.overhead --check` |
| Migrations | `MIX_ENV=test mix run --no-start scripts/qualify_populated_upgrade.exs` in an isolated checkout |
| Observation plane | `mix ixway.audit` against authorized real traffic, besides fixtures |
| Type contracts | `MIX_ENV=test mix dialyzer` (also a separate CI job) |
| Browser behavior | Actual browser interaction in addition to LiveView/JavaScript tests |

State what was actually run. Fixtures, browser checks, live providers, deployed
peers and production recovery establish different claims. A partial audit or
queued CI is not a pass. Consult `mix help TASK` before operational tasks.

## Coding and UI conventions

- Prefer function-head pattern matching, small functions and named public
  typespec arguments. Use `with` for fallible chains; do not rescue inside
  supervised code merely to log and continue. Use `Req` for HTTP.
- Keep runtime dependencies out of compile time; the xref gate must stay green.
  Reach smells are advisory: inspect bounds/call context, suppress only at the
  specific expression with a reason, never add a global smells baseline.
- Test behavior with assertions that can fail. Use `async: true` only without
  shared global state. Base rolling-window fixtures on the current time.
  Oban tests schedule jobs by default; explicitly opt into inline execution.
- Don't cite issue or PR numbers in code, tests, docs or the changelog. State
  the reason itself; commit messages and PR descriptions carry the links.
- Follow existing authenticated `live_session` routes. Pass `current_scope` and
  the session's `dashboard_shell` into `Layouts.app`. Contexts recheck current
  authority independently of UI.
- Give independently refreshed panels named inputs. For detail routes and polling
  changes, use the mounted-page checks in [Live dashboard updates](docs/design-system.md#live-dashboard-updates).
- Follow [Telemetry](docs/design-system.md) and existing component cards for UI.
  Reuse forms, tables, pickers and review/save conventions. Check light/dark,
  keyboard use and narrow layouts. Global disclosure handling lives in
  `assets/js/disclosures.js`; do not add per-panel open-state hooks.
- [Configuration guide authoring](docs/configure/README.md) has a restricted,
  compile-checked grammar and stable section IDs. Preserve those IDs and setting
  ownership when editing embedded docs or Ask citations.

## Tools and dependency guidance

Use `mix usage_rules.docs MODULE` / `mix usage_rules.search_docs "term" -p PACKAGE`
for the installed dependency's API. The generated links below point to its
usage rules; read the relevant package before using it. Keep them linked so
upgrades cannot re-embed entire manuals here.

Tidewave is dev-only at `/tidewave/mcp`; `.mcp.json` uses
`${IXWAY_PORT:-4000}`. Match that client's startup environment to the server's
`PORT`. Do not start or restart a serving instance just to obtain tools.

<!-- usage-rules-start -->
<!-- llm_db-start -->
## llm_db usage
_LLM model metadata catalog with fast, capability-aware lookups._

[llm_db usage rules](deps/llm_db/usage-rules.md)
<!-- llm_db-end -->
<!-- phoenix:ecto-start -->
## phoenix:ecto usage
[phoenix:ecto usage rules](deps/phoenix/usage-rules/ecto.md)
<!-- phoenix:ecto-end -->
<!-- phoenix:elixir-start -->
## phoenix:elixir usage
[phoenix:elixir usage rules](deps/phoenix/usage-rules/elixir.md)
<!-- phoenix:elixir-end -->
<!-- phoenix:html-start -->
## phoenix:html usage
[phoenix:html usage rules](deps/phoenix/usage-rules/html.md)
<!-- phoenix:html-end -->
<!-- phoenix:liveview-start -->
## phoenix:liveview usage
[phoenix:liveview usage rules](deps/phoenix/usage-rules/liveview.md)
<!-- phoenix:liveview-end -->
<!-- phoenix:phoenix-start -->
## phoenix:phoenix usage
[phoenix:phoenix usage rules](deps/phoenix/usage-rules/phoenix.md)
<!-- phoenix:phoenix-end -->
<!-- req_llm-start -->
## req_llm usage
_req_llm_

[req_llm usage rules](deps/req_llm/usage-rules.md)
<!-- req_llm-end -->
<!-- sobelow-start -->
## sobelow usage
_Security-focused static analysis for Elixir & the Phoenix framework_

[sobelow usage rules](deps/sobelow/usage-rules.md)
<!-- sobelow-end -->
<!-- usage_rules-start -->
## usage_rules usage
_A config-driven dev tool for Elixir projects to manage AGENTS.md files and agent skills from dependencies_

[usage_rules usage rules](deps/usage_rules/usage-rules.md)
<!-- usage_rules-end -->
<!-- usage_rules:elixir-start -->
## usage_rules:elixir usage
[usage_rules:elixir usage rules](deps/usage_rules/usage-rules/elixir.md)
<!-- usage_rules:elixir-end -->
<!-- usage_rules:otp-start -->
## usage_rules:otp usage
[usage_rules:otp usage rules](deps/usage_rules/usage-rules/otp.md)
<!-- usage_rules:otp-end -->
<!-- usage-rules-end -->
