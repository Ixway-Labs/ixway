# Roadmap

**Build** marks source work. **Evidence** identifies a claim that still needs
qualification. **Trigger** names the adopter, workload or infrastructure
that would justify the work.

## Configuration, access and everyday use

| Work | Kind | Completion boundary |
|---|---|---|
| Hierarchical budgets | Build / decision | Define organization → project → key/person accounting, temporary overrides and concurrency semantics; enforce from off-path projections. Project allocation UI depends on this contract. |
| Remaining scoped reports and Ask entry points | Build / evidence | Personal, scoped Explore/Ask and unit Overview/People readers exist. Extend the remaining deployment-wide Sessions, Spend, Composition, Fleet and Routing readers to the intended populations; qualify facets, drills and Ask for member/unit readers. Expand page-heading Ask access consistently with current capabilities. |
| Organization roster and views | Build | Lead Organization with unclaimed identities/account linking; add organization-published saved views with disclosure, moderation/audit and copy, then Jump to, measure params and remaining page codecs. Dashboards stay hidden until independently useful. |
| Retired UI pages | Decision / build | Rule on each `IxwayWeb.Archive` entry: revive or remove its route/module/tests/banner/manifest row together. |
| Table, replay and display gaps | Build | Finish in-memory money-table sorting, a shared Replay/Timeline/Flame cursor and the remaining display-rule ratchets. Check rendered SVG/replay labels against the 12px floor on narrow screens. |
| Measure presentation | Build | Views follow [How each measure is shown](design-system.md#how-each-measure-is-shown), and the display, design and navigation-registry tests hold it; their ratchet baselines list the sites still to bring into line. Remaining views: scoped Sessions, Spend and Composition reports for project leads and unit leaders, built on the shared components so they inherit the rules (with the scoped-reports row above); one limits view of budget against actual and quota and rate-limit headroom, once hierarchical budgets exist; and month-over-month change on Spend. A mostly unpriced deployment needs no view of its own: the lead-unit fallback puts tokens in the lead when fewer than half the requests in scope are priced. |
| Design-card behavior | Decision / build | Prioritize useful preview proposals in `design/telemetry/components/` against actual operator journeys: connection tests, tail controls, org/identity reads, setup progress and chart interaction. Check current source before assigning work; an unbuilt visual affordance is not automatically a product requirement. |
| Onboarding and role journeys | Evidence | Independent empty/populated browser journeys: failed provider save/correction, long-lived drafts, one-time receipts and actual client use, Connect discovery, pre-setup Ask, stale-login return, reporting-key scope, invitations/MFA/offboarding. Include each preset, narrow layouts, keyboard and both themes. Earlier synthetic studies are not human failure rates. |
| Production multi-user recovery | Evidence | Named release, clean-host setup, mail/TLS/DB privileges, encrypted backup/restore with declared RPO/RTO, concurrent readers and cross-node revocation/rolling deploy. Source, upgrade drills and local dummy restores are narrower evidence. |
| Project-scoped rollups | Trigger | A deployment needs disabled-project history excluded from organization totals. Add provenance to rollups before promising that exclusion. |
| Dashboard concurrency | Decision | A real dashboard workload justifies raising the current one-query-per-principal limit. |
| Control MCP interoperability | Evidence | Run protocol conformance and record scoped reads from Claude Code, Codex and Cursor. Use the [harness setup guide](configure/coding-harness-mcp.md). |
| Control MCP setup qualification | Evidence | Starting from a fresh install, approve a harness plan and reach a first priced request. Verify that provider secrets and issued inference keys stay out of the harness transcript. [Approval flow](configure/coding-harness-mcp.md#plans). |
| Control MCP OAuth interoperability | Evidence | Record real Claude and ChatGPT connector sign-in behind TLS, scoped reads, revocation and a plan with browser approval. [Connector sign-in](configure/coding-harness-mcp.md#oauth) |

## Scale and reliability

The relay, observation writer, derive workers and database have different
ceilings. Earlier same-host/stub measurements do not qualify production capacity
or resolve the intermittent seconds-scale client-body stall.

| Work | Kind | Completion boundary |
|---|---|---|
| Shared runtime enforcement | Build / evidence | The shared-runtime enforcement work still needs tenant-bound browser sessions and the broader gateway, capture coverage, Derive and job custody, populated selective recovery and deletion, and measured shared capacity. Extend the [two-tenant qualification](workload-qualification.md#qualifying-a-shared-tenant-inference-path) beyond the metadata-only text-chat path and its per-assignment and tenant-wide SQL/WAL witnesses. |
| Observation backpressure | Build | One byte-denominated account through producer, preparation and Writer; shedding precedes accepted billing/capture loss. Preserve accepted-call credit ownership and qualify restart recovery. |
| Derive debt and maintenance | Build / evidence | Bound queue age/debt under sustained arrivals while preserving captures, offered success, settlement lag and positive Tokenize/Repin service. Compare all-in-one and optional worker placement at equal total resources, then attribute queue lifecycle cost before changing job execution. [Qualification](workload-qualification.md#compare-worker-placement-and-sizing). |
| Dedicated-host and multi-node load | Evidence | Use the [fixed-replica campaigns](workload-qualification.md#repeat-resource-and-node-campaigns) to screen resource/load/session envelopes, then run realistic session ramps with Postgres and the load generator on dedicated hosts. Establish a minimum container with cold boot, soak and positive maintenance service. Qualify active joins/scale-down under constant offered load, provider allowance fencing, authority refresh, stream drain and recovery before making autoscaling claims. |
| Observation write amplification | Build / evidence | Compare request-row update reductions, accreting/rebuild, hot-session lock and indexed-row costs against qualified throughput and drain. Compare a narrow mutable relation when measured work limits the deployment; inventory readers/constraints and qualify conservation, populated upgrade, recovery and total write/read cost. Select an optional analytical store for measured work it retires, with export/replay, revision, deletion and current-authority contracts. [Decision](adr/architecture-decisions.md#adr-0268). |
| Ingress tail attribution | Evidence | Reproduce with encoded-byte/proxy-ACK anchors, receiver targets and bounded clocks on separate driver/receiver hosts. Separate delivery from receiver wakeup; a fast admitted trace is not a fix. Qualify memory, pool and capture limits separately. |
| Cluster fan-out and rollups | Build | Coalesce the remaining settlement-tail fan-out per Writer batch; avoid every node upserting each hourly row. Any PubSub pool-size change needs its two-step rolling migration. |
| Pricing snapshot reads | Build | Project agreement dates once and avoid rereading and rebuilding the full tariff map for each candidate during capture. Preserve the scoped tariff documents stored with each request. |
| Strategy costs | Build / evidence | Bound or refuse blocking External/Classifier outside intended enforce/sampling use; isolate External's short-timeout pool/breaker; window signal scans, single-flight classifier calls, avoid transient-failure caching and memoize System One fingerprints per generation. Measure actual costs. |
| Optional feature costs | Build | Use bounded cache-control splicing, bound semantic-cache memory without retaining body sub-binaries, pack chunk timings and resolve immutable settings per change without weakening current authority. |
| Dispatch, autoscaling and cache cliffs | Build | Preserve fast dispatch with queued work; split limits by membership rather than generated node names; bound session tables by size and TTL and evict full System One/Escalation caches (System One's also holds Task intent's per-ask `kind` and per-session carried entries, which alone expire by sweep). |
| Session continuity across nodes | Build / operator contract | Replicate required pins/advisory state or qualify/document balancer affinity. A shared database is insufficient. |
| Test-history effectiveness | Evidence | Review real CI divergence and recording health over retention; measure focused-probe/peer cost and coverage. Qualify provider-error preservation and combined-coverage cadence without treating coverage or local passes as stability proof. [Workflow](testing.md). |
| Container rollout | Evidence | Qualify soak and rollout for the exact Wolfi image digest. Start from a [verified build](deployment.md#versions-and-verified-builds). |

## Routing, providers and economic evidence

[The qualification protocol](routing-qualification.md) keeps mechanical safety,
held-out quality and economics separate. No gate below is closed by fixture
accuracy, catalog metadata, a generic strategy label or a counterfactual alone.

| Work | Kind | Completion boundary |
|---|---|---|
| Conditional fallback costs | Build / evidence | Real policy errors, buffered refusals and overloads; account for every potentially billed attempt across models before publishing complete combined costs/receipts. Preserve monetary inspection guards and UNPRICED totals. Streaming inspection/native-batch retry needs its own bounded design. |
| Per-request capability complexity | Build / evidence | Calibrate a resolver against independently reviewed difficulty bands; the current intent option is static. Keep missing-evidence fallback. |
| Routing quality and thresholds | Evidence | Week-long real shadow traffic with declared classes and requested-floor audit; independently labeled session-held-out Stage/Capability/Classifier/System One and measured-intent evaluations, causal dispatch and peer rollback. Tune only on calibration data. |
| Routing economics and inline costs | Evidence | Price judge/model/cache-switch effects and failed attempts on the actual workload. Measure real inline External latency; add a truly serializing control before arming external/classified concurrency ratios. |
| Cache and admission models | Evidence | Real-provider prompt-cache modes/TTLs and negative cohorts; held-out net-cost/outcome wins before cache-aware enforcement. Semantic cache needs near-miss false-hit and overhead evidence. Economic admission needs a learned-latency win and three real depth strata of 50 observations each; absent evidence keeps analytic/admit behavior. |
| Learned latency and local intelligence | Evidence | At least 200 training/50 held-out eligible snapshots per backend and a learned-versus-analytic evaluation ID; session-split fingerprint coverage/accuracy on labeled traffic. Run evaluators in the configured process. |
| Real provider matrix | Evidence | Current source/dependency with a non-OpenAI API-key provider and a cloud-identity provider; buffered/stream/tool/error/usage loops. Refresh NVIDIA native/translated evidence separately; disposition earlier audit/client-inspection failures. Catalog presence is not entitlement or invoice proof. |
| Reasoning translation | Upstream / evidence | Provider support for requested summaries plus live effort mapping through Ollama and Codex. Preserve native Responses controls/state; socket fidelity does not prove model efficacy. |
| Billing and public tariffs | Evidence / build | Closed real invoices with no unmapped/unexplained delta; provider/account/threshold/cache/service-mode and all charge-surface coverage. Qualify the shared evaluator and replace its internal upstream call when a supported API exists. Dollar guarantees need provider-enforced bounds. |
| Catalogue fee coverage | Build | Preserve returned billed-mode facts and streamed tool counts across translation. Meter hosted web searches from Responses passthrough. Keep a priced floor when a fee cannot be reconstructed and qualify partial-floor aggregation before adding it to rollups. [Catalogue settlement](configure/pricing.md#catalogue-settlement). |
| Quote consumers | Evidence / cross-repo build | Qualify quote-bound dispatch, same-key cost reconciliation and local dollar gates together in Lemieux. [Client contract](route-economics.md#lemieux-adapter-handoff). |
| External quality/serving integration | Trigger | A selected pinned model/compatible endpoint and deployment hardware; qualify schema, credentials/residency, cancellation, latency and quality. Native external server packages remain outside core. |

## Local engines, subscriptions and durable work

| Work | Kind | Completion boundary |
|---|---|---|
| Inference-device onboarding | Build / evidence | Implement consumers of the [versioned contract](architecture.md#inference-device-control-boundary): approved pairing/scoped credentials, inventory, recipes, separately packaged attach/manage companion, authenticated serving, reviewed evidence, fenced publication and explicit project exposure. Qualify clean-Mac installation and real drain/reboot/revocation/partition recovery; pure schema/transition tests do not establish those outcomes. |
| Native local qualification | Evidence | Real harness/task adequacy, independent output grading, owned-engine completion/cancellation, deployed grant withdrawal and recovery. Existing finite workflow/consumer evidence uses a deterministic fixture; a shared Ollama engine stays attach/observe. [Current limits](local-inference-fleet.md#finite-local-qualification). |
| Heterogeneous replica placement | Evidence | Scrape-capable engine and equivalent replicas; held-load comparison against declared order with cold weights, stale/shared observations, pins, cloud failures and partitions. Check Fleet explanations against actual outcomes; imported declarations are not hardware measurements. |
| Physical local economics | Evidence | Interval-level allocation and measured power/utilization before hardware-derived per-request costs. Separate marginal, utilization-amortized and saturated bases; gateway reservations do not prove exclusive host use. |
| Durable queue defaults/reporting | Build | Reviewed profile collection defaults with client precedence and deadline/completion admission; durable settlement joins for actual/projected job economics; retention for trends. Unit-only reports need trusted unit attribution, not project-wide count disclosure. |
| Deployed queue and provider batches | Evidence | Mixed-key collection/load, recovery/cancel/expiry across gateways, actual engine batch formation, throughput/wait/completed-task cost and provider-native cancellation acknowledgement/retention/invoice results. Prove external-fence recovery on real infrastructure. |
| Engine bulk and cross-key coalescing | Trigger | Define custody, cancellation, retention and billing before adding adapters or combining provider work. |
| Subscription accounts and usage | Evidence | Explicitly owned accounts, entitlement/quota/reset schemas, rotation, stream/tool loops, exhaustion, notification thresholds, mixed priorities and peer restart/partition. Exercise the producer through deployed Ixway and a consuming client; quota thresholds are not exact reservations. Reservations across gateways still need a design. |
| Codex lifecycle and new transports | Evidence / build | Qualify browser consent, discovered account models, live inference, OAuth refresh/cancel/error and coherence-bound revocation. Check reset-aware batch placement against observed provider behavior. WebSocket, native compact, provider-stored continuation and allocating a subscription's fixed fee across its users remain open. A dedicated ChatGPT pairing transport needs a quota/admission contract. [Account operations](codex-pooling.md). |
| Managed installation completion | Build / evidence | Constrained customer provider onboarding, rejoin/owner recovery and standalone shell binding; deployed multi-node/clock/load revocation, real provider registrations and recovery. Pre-dispatch custody also needs durable storage/fencing/crash proof; missing receipts cannot imply free capacity. [Contract](management.md). |
| Harness setup distribution | Evidence / release | Extend tested CLI versions to IDE/desktop, OpenCode V2, provider-owned login and actual companion invocation; Cursor's reachable manual handoff; managed/project/env precedence and supported OS rotation/recovery. Pin/checksum public artifacts, qualify clean installation and marketplace delivery. [Connect](https://github.com/Ixway-Labs/ixway/blob/main/sdk/connect/README.md). |
| Clean-host and comparison evidence | Evidence | Promoted digest on a pristine host, empty migration/admin/gateway smoke; unchanged pinned Bifrost comparison on one quiet host; the lossy matrix on an actually on-device Ollama model. None is established by publication or Cloud-model fixtures. |

## Analysis, efficiency and retained history

| Work | Kind | Completion boundary |
|---|---|---|
| Turn/session labels and model pilots | Evidence | Independently label representative work, calibrate then freeze session/content-disjoint held-out tests. Review abstentions/truncation, sparse and non-coding categories, summaries and products. Agreement between judges and earlier valid-response cohorts are not independent accuracy. |
| Local extraction serving and total economics | Evidence | Usable hardware/configuration before candidate quality comparisons; include prose, retries, queue throughput, local serving and unknown costs. Hybrid decision calls without avoided generation do not imply savings. [Extraction settings](configure/intelligence.md). |
| Work-context and taxonomy | Build / evidence | Correct inferred-name/path boundaries and independently validate harness/non-coding cases, workspace changes and abstentions. Custom taxonomies need scoped IDs/authority, immutable revisions, rollback, provenance and historical semantics. Relabeling needs an explicit retained-content/consent scope. |
| Efficiency actionability and interventions | Evidence / build | Independently review unnecessary exposure versus needed references, remediation ownership and completed-task equivalence. Qualify organization/project/app/harness interventions separately from evidence custody; include outcome, retries, cache warm-up and analysis cost. |
| Efficiency cost/coverage | Evidence | Qualify deferred tools, multimodal/transformed inputs and result cache placement before widening avoidable-dollar estimates. Observe recurring backfill/cursor completion, restart and sustainable independent-node load before claiming retained-corpus coverage. |
| Ask and internal-agent rollout | Evidence | Real local translated labeling; broader models for content reads within scope/byte bounds, changed session chips, paginated weekly work reports and result-bound displays. One repaired artifact or local answer does not establish semantic accuracy. |
| Skill and workflow attribution | Build | [ADR-0289](adr/architecture-decisions.md#adr-0289) decision 7: a turn-digest section shared by the stored and ephemeral tiers. Decision 6 (call attribution, session panel, Composition split) is built; workflow children still need a link to their `Workflow` call. Qualify on Claude Code workflow traffic. |
| Application/identity/agent evidence | Evidence | Real mixed gateway/application traces and delayed outcomes, asserted-user reads and a custom harness with actual parent/child traffic; confirm nested lanes and audit. A child that never called a provider supplies no lineage evidence. |
| Historical maintenance | Deployment-specific | Inventory before repair: stale call/session anchors, pre-canonical Chat threads, interrupted-waste and cache-TTL-clock (pre-v9) and requested-TTL-tier (pre-v10) derive versions, unsigned old calls and ambiguous incomplete-stream usage. Use existing memo/reingest/signature paths, retain unavailable content and restore pins. Do not copy old corpus counts or rewrite immutable money. |
| Integration and live reporting | Evidence | Fresh complete traffic audit after deployment, with historical findings/timeouts dispositioned; real diversion compared to Fleet and sustained local/cloud/batch/cancel traffic compared to its map. |
| New detectors and delivery | Trigger | Replay, tool-definition exposure and `retry_streak` run; definition exposure is an inventory until provider loading/deferral is observed. `retry_streak` covers agent tool calls only (identical input digest, no observed success); calibrate its attempt threshold and exclusions per tool from reviewed findings, and add gateway/transport layers once they carry attempt IDs. Next basic types: `repeated_call` (separate shared-first-carrier pairs from executed repeats) and `cache_prefix_churn` (with priced cache-reporting traffic). Request-level types need a non-position occurrence identity. Reviewed examples/telemetry for near-duplicates and advanced types. An optional external analysis service needs approved consent/residency/budget/export and scope/import tests. Harness remediation over the control MCP (ADR-0281 decision 9) needs per-harness templates, an append-only remediation record and fingerprint-keyed before/after comparison first. |

## Triggered extensions and decisions

These are deferred options, not active feature commitments:

- **Reporting:** slow real queries justify crossed/insight rollups or a failover
  expression index; an AST that cannot answer a real question justifies a scoped
  SQL escape hatch. A cost-per-merged-PR need justifies output resolution and
  request-level attribution with an explicit unclaimed-spend rule.
- **Integrations:** a second harness/CI reporter justifies artifact ingestion;
  an enterprise adopter justifies SCIM or IdP group sync as a second producer of the ADR-0275 import plan; a licensed benchmark
  consumer justifies another capability adapter. Confirm the benchmark harness's own corpus
  work there before assigning it to Ixway.
- **Routing:** raw-payload external routing needs separate content consent;
  new wrapper literals need captured wire evidence. Task intent's judged,
  carried and blocking labels (ADR-0287) need live label-quality, added
  latency and net-cost evidence on real traffic before enforcement is
  recommended; another synchronous judge needs its own contract. Policy
  display on Workforce waits for an operator need.
- **Client delivery:** browser enrollment must authenticate the person, obtain
  scoped consent and bind a secure return/device flow; an inference key is not
  account authentication. Automatic outage bypass needs transport hooks,
  independent credentials and an explicit enforcement/replay decision.
- **Other sensors:** vendor compliance, endpoint/browser and data-egress sources
  need a concrete adopter. The next sensor must prove source-neutral derivation,
  mixed-source audit and project isolation. Embeddings/media expansion and
  Vault/cloud-secret rotation follow observed demand.
- **Analysis policy:** compression/intent savings basis, source-price cadence,
  append-only money corrections, holdout consent/baseline drift/quality guards, no-content fingerprinting and long-session
  segmentation wait for their named contract, invoice, retention or quality
  pressure. Keep extraction consent separate from fingerprint contribution.

When work ships, update its owning guide/module/tests and remove or narrow the
row here. Retain dated evidence by immutable identity rather than growing this
file into a second delivery history.
