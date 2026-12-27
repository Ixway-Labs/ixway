# Architecture decisions

Start with the question you need to answer. Each guide explains a choice,
the alternative we considered and the cost of keeping that choice. For
current module boundaries see [architecture](../architecture.md). The
[operator guides](../documentation-map.md) own procedures and defaults.
The [roadmap](../roadmap.md) identifies unfinished work.

| Question | Decisions |
|---|---|
| Who can authorize a read or a change? | [Core and authority](core-and-authority.md) |
| What must survive a proxy request? | [Gateway and protocols](gateway-and-protocols.md) |
| Which targets can serve the work? | [Routing and capacity](routing-and-capacity.md) |
| What evidence survives a failure? | [Observation and storage](observation-and-storage.md) |
| Which numbers can be reconciled? | [Usage and accounting](usage-and-accounting.md) |
| What can be learned without retaining bodies? | [Intelligence and privacy](intelligence-and-privacy.md) |
| How do people review changes and inspect results? | [Configuration and experience](configuration-and-experience.md) |
| What do tests and recovery drills establish? | [Operations and reliability](operations-and-reliability.md) |

## Recording a change

Add an ADR when reversing a choice would change trust, compatibility,
recovery, economics or a comparably durable contract. Use the next unused
number above the highest entry. Keep the heading stable. Explain the problem,
decision, rejected alternative and consequences. State which earlier clauses
change, link both ways, and update the affected guide and tests. Distinguish
accepted design from implemented and qualified behavior. Keep operational
evidence, private issue references and release diaries out of the record.

## Decision lookup

Find an ADR number from code, a test or a migration below. Each entry links
to the rationale that applies today. Numbers in bold preserve the meanings
of cited clauses. **Alias** marks a historical name or section reference.
Some references originated in companion design notes. These explanations
let readers follow them from the source tree alone.

Numbers 0137 and 0140 were never assigned in this registry and remain
reserved. Entries through 0303 summarize the earlier record, including
retired assumptions and proposals. A proposal alone gives no assurance that
the feature is available.

### ADR-0001

Supervised request processes hand work to a separate observation pipeline so storage
latency stays off the ordinary relay path.
[Relay and durable observation](observation-and-storage.md#relay-and-durable-observation)

### ADR-0002

Forward matching dialects faithfully. Translate across dialects through the
normalized representation and report what could not be preserved.
[Wire fidelity and translation](gateway-and-protocols.md#wire-fidelity-and-translation)

### ADR-0003

A common conversation model supports translation. Preserve dialect-specific data
outside the common fields for faithful forwarding.
[Wire fidelity and translation](gateway-and-protocols.md#wire-fidelity-and-translation)

### ADR-0004

Authentication, budgets and routing read local snapshots. Postgres stays off the
ordinary gateway request path.
[A bounded request path](gateway-and-protocols.md#a-bounded-request-path)

### ADR-0005

Effective-dated prices record provenance. Synchronize catalogs separately so an
external lookup cannot delay a request.
[Prices with provenance](usage-and-accounting.md#prices-with-provenance)

### ADR-0006

Use provider usage and explicit cache inclusion semantics for billing. Local token
estimates only divide work.
[Authority for usage](usage-and-accounting.md#authority-for-usage)

### ADR-0007

Prefix continuity, session headers and idle time answer different questions.
[ADR-0282](#adr-0282) covers breaks within a thread.
[Threads without bodies](observation-and-storage.md#threads-without-bodies)

### ADR-0008

Body retention is time-limited and policy-controlled. The original off default
changed. See [ADR-0278](#adr-0278) and [ADR-0280](#adr-0280) for structural evidence
and privacy.
[Capture and privacy](intelligence-and-privacy.md#capture-and-privacy)

### ADR-0009

Compare savings once against a recorded baseline. [ADR-0270](#adr-0270) changes the
default and [ADR-0303](#adr-0303) retires new savings-share documents.
[Savings and comparison](usage-and-accounting.md#savings-and-comparison)

### ADR-0010

A latched preference can influence placement within the eligible set. It cannot grant
admission.
[Ranking and fallback](routing-and-capacity.md#ranking-and-fallback)

### ADR-0011

Keep transactional evidence and reads in Postgres. A replaceable ingest sink must
preserve settlement guarantees under [ADR-0268](#adr-0268).
[Storage under load](observation-and-storage.md#storage-under-load)

### ADR-0012

Batch ledger writes separately from durable derivation jobs. Schedule derivation once
the inputs are stored.
[Relay and durable observation](observation-and-storage.md#relay-and-durable-observation)

### ADR-0013

Derive the flame tree from work and timing evidence. Cached presentation data can be
rebuilt.
[Threads without bodies](observation-and-storage.md#threads-without-bodies)

### ADR-0014

Compare paired gateway and direct runs to detect overhead regressions separately from
absolute latency.
[Performance evidence](operations-and-reliability.md#performance-evidence)

### ADR-0015

Audit invariants against authorized recorded traffic. Fixtures alone cannot qualify a
deployment.
[Metrics and audit](operations-and-reliability.md#metrics-and-audit)

### ADR-0016

Shared component conventions constrain the dashboard. The Telemetry design system in
[ADR-0208](#adr-0208) owns their presentation.
[Readable evidence](configuration-and-experience.md#readable-evidence)

### ADR-0017

Correct settled amounts by appending a revision with its cause and predecessor.
Preserve the original chain.
[Financial history](usage-and-accounting.md#financial-history)

### ADR-0018

Key rate limits use approximate fixed-minute counters. [ADR-0302](#adr-0302) changes
the response to a spent budget.
[Admission and refusals](gateway-and-protocols.md#admission-and-refusals)

### ADR-0019

Export metrics through OpenMetrics and OTLP without giving a monitoring system
control over admission.
[Metrics and audit](operations-and-reliability.md#metrics-and-audit)

### ADR-0020

Schedule load independently of completion. Validate ceilings against a deliberately
slowed control.
[Performance evidence](operations-and-reliability.md#performance-evidence)

### ADR-0021

Task benchmarks compare completed outcomes against a baseline. The gateway supplies
usage and price evidence.
[Reproducible qualification](operations-and-reliability.md#reproducible-qualification)

### ADR-0022

Published benchmark claims need reproducible manifests. A distribution proposal for a
separate harness establishes no availability guarantee.
[Reproducible qualification](operations-and-reliability.md#reproducible-qualification)

### ADR-0023

Pin model revisions on fingerprints. Compare representations only within compatible
generations and keep local ML off the request path.
[Evidence for improvement](intelligence-and-privacy.md#evidence-for-improvement)

### ADR-0024

Distributed notifications wake workers. Postgres retains durable job state,
uniqueness and coordination.
[Restart and coordination](operations-and-reliability.md#restart-and-coordination)

### ADR-0025

Native Responses ingress maintains client protocol semantics alongside shared
routing.
[Discovery and protocol boundaries](gateway-and-protocols.md#discovery-and-protocol-boundaries)

### ADR-0026

Pair tool calls with results and preserve causal nesting using structural evidence,
including spawn relationships.
[Tool evidence and lineage](observation-and-storage.md#tool-evidence-and-lineage)

### ADR-0027

Composition and the flame graph use compatible work categories so the two views can
be reconciled.
[Threads without bodies](observation-and-storage.md#threads-without-bodies)

### ADR-0028

Optional provider token counts refine allocation weights. Preserve the measured total
when distributing it.
[Authority for usage](usage-and-accounting.md#authority-for-usage)

### ADR-0029

Calibration of attribution checks must respect the evidence available for each
measurement method.
[Metrics and audit](operations-and-reliability.md#metrics-and-audit)

### ADR-0030

Deterministic detectors establish work products. A configured labeler can describe
them, with recursion guards for internal traffic.
[Labels and their anchors](intelligence-and-privacy.md#labels-and-their-anchors)

- **5** The original sampled policy selected high-token, failed or listed calls and
  [ADR-0077](#adr-0077) now makes all eligible calls the default.
- **Alias L2** The insights view groups labeled work by recurrence, category and
  output evidence.
- **Alias slice3** A labeling backend turns a digest into a validated and normalized
  label.
- **Alias slice5** Structural role checks keep extraction traffic from producing new
  labeling work.

### ADR-0031

Distinguish retained bodies, transient analysis and durable labels.
[ADR-0278](#adr-0278) and [ADR-0279](#adr-0279) revise threading and labeling
defaults.
[Capture and privacy](intelligence-and-privacy.md#capture-and-privacy)

### ADR-0032

Resolve settings with explicit precedence. Consent for a sensitive capability must be
checked at the point of use.
[Settings and review](configuration-and-experience.md#settings-and-review)

### ADR-0033

One content label may describe many occurrences. Keep a separate anchor for each
turn.
[Labels and their anchors](intelligence-and-privacy.md#labels-and-their-anchors)

### ADR-0034

Schedule session summaries after activity settles and deterministic aggregation
completes. [ADR-0279](#adr-0279) changes the default.
[Labels and their anchors](intelligence-and-privacy.md#labels-and-their-anchors)

### ADR-0035

Retain the distinction between a historical label and a label whose source can still
be inspected.
[Labels and their anchors](intelligence-and-privacy.md#labels-and-their-anchors)

### ADR-0036

Recognize conversation structure in rendered Completions prompts when there is
evidence for it.
[Threads without bodies](observation-and-storage.md#threads-without-bodies)

### ADR-0037

Apply the label and occurrence split to tool calls so repeated calls retain their own
attribution.
[Labels and their anchors](intelligence-and-privacy.md#labels-and-their-anchors)

### ADR-0038

Translate reasoning controls by intent while retaining compatible native settings.
[Wire fidelity and translation](gateway-and-protocols.md#wire-fidelity-and-translation)

### ADR-0039

Schedule turn labeling from observed activity and a quiet interval to avoid premature
or repeated work.
[Labels and their anchors](intelligence-and-privacy.md#labels-and-their-anchors)

### ADR-0040

An idle conversation can end while the terminal identity continues. Keep the two
boundaries separate.
[Threads without bodies](observation-and-storage.md#threads-without-bodies)

### ADR-0041

A session summary can lag later traffic. Expose staleness and refresh after activity
settles.
[Labels and their anchors](intelligence-and-privacy.md#labels-and-their-anchors)

### ADR-0042

Reprice recommendations against observed work and qualify any proposed model
downgrade independently.
[Evidence for improvement](intelligence-and-privacy.md#evidence-for-improvement)

### ADR-0043

A learned latency estimator needs a held-out improvement across relevant buckets
before replacing the analytical fallback.
[Judgment under uncertainty](routing-and-capacity.md#judgment-under-uncertainty)

### ADR-0044

Compare routing alternatives on identified sessions and use a consistent ledger basis
to assess the outcome.
[Savings and comparison](usage-and-accounting.md#savings-and-comparison)

### ADR-0045

Use compiled extensions at defined interfaces. [ADR-0291](#adr-0291) clarifies which
enforcement stays in core.
[One organization per installation](core-and-authority.md#one-organization-per-installation)

### ADR-0046

Multiple management surfaces use a shared domain API and durable event identities for
safe webhook delivery.
[Control and discovery](configuration-and-experience.md#control-and-discovery)

### ADR-0047

Build native components for the runtime ABI and smoke-test the packaged release.
[Upgrades and recovery](operations-and-reliability.md#upgrades-and-recovery)

### ADR-0048

Delivery failures in the mail subsystem must stay outside the request path.
[Restart and coordination](operations-and-reliability.md#restart-and-coordination)

### ADR-0049

Application execution telemetry belongs to a project. Correlation to a gateway
request confers no extra access.
[Identity and attribution](core-and-authority.md#identity-and-attribution)

### ADR-0050

Accept bounded OTLP input and project it into an owned event contract.
[Metrics and audit](operations-and-reliability.md#metrics-and-audit)

### ADR-0051

Combine trace context with gateway request identity to correlate executions without
trusting a trace as a credential.
[Identity and attribution](core-and-authority.md#identity-and-attribution)

### ADR-0052

Interpret application outcomes within a named rubric. Comparing different rubrics can
produce meaningless rankings.
[Evidence for improvement](intelligence-and-privacy.md#evidence-for-improvement)

### ADR-0053

Resolve explicit routing intents inside the caller’s policy and preserve session
continuity where eligible.
[Eligibility before placement](routing-and-capacity.md#eligibility-before-placement)

### ADR-0054

Require evidence before turning an observed cache or routing opportunity into an
active optimization.
[Evidence for improvement](intelligence-and-privacy.md#evidence-for-improvement)

### ADR-0055

Economic admission depends on evidence. [ADR-0159](#adr-0159) separates eligible
model choice from replica placement.
[Local capacity and custody](routing-and-capacity.md#local-capacity-and-custody)

### ADR-0056

Preserve application topology and indicate missing evidence when execution telemetry
is sampled.
[Tool evidence and lineage](observation-and-storage.md#tool-evidence-and-lineage)

### ADR-0057

A small standalone client speaks the gateway protocol without embedding gateway
policy.
[Discovery and protocol boundaries](gateway-and-protocols.md#discovery-and-protocol-boundaries)

### ADR-0058

Provider identity, transport and wire dialect can vary independently.
[Discovery and protocol boundaries](gateway-and-protocols.md#discovery-and-protocol-boundaries)

### ADR-0059

The catalog expresses ingress compatibility so discovery and routing agree about
eligible models.
[Discovery and protocol boundaries](gateway-and-protocols.md#discovery-and-protocol-boundaries)

### ADR-0060

A harness can discover integration choices while the operator retains authority to
issue credentials.
[Control and discovery](configuration-and-experience.md#control-and-discovery)

### ADR-0061

Reject unsupported model selections explicitly and give machine clients structured
failures.
[Discovery and protocol boundaries](gateway-and-protocols.md#discovery-and-protocol-boundaries)

### ADR-0062

Harness telemetry is explicit and bounded. A client-reported event remains evidence
supplied by that client.
[Metrics and audit](operations-and-reliability.md#metrics-and-audit)

### ADR-0063

The early assumption that every signed-in user administers the instance is retired.
Check current capabilities under [ADR-0149](#adr-0149) and [ADR-0214](#adr-0214).
[Current grants and disclosure](core-and-authority.md#current-grants-and-disclosure)

### ADR-0064

Encode dashboard filters as a single conjunctive tree and preserve representable
conditions across links.
[Views and navigation](configuration-and-experience.md#views-and-navigation)

- **Alias R5** Preserve unsupported filter conditions as visible ignored chips when
  the reader edits the remaining filters.
- **Alias P3-A** Scope reports through shared URL filters and distinguish filtered
  reads from unfiltered snapshots.
- **Alias 2.4** Application comparison and path links narrow the runs view while
  preserving its existing scope.
- **Alias 2.6** Composition rows link to the contributing turns or narrow the current
  report by bucket.
- **Alias 2.8** Savings links lead to the requests behind each amount or mechanism
  under the same filters.
- **Alias 2.9** Fleet links lead to the corresponding backend, model or alias
  details.
- **Alias 2.10** Configuration links connect keys and prices to the relevant scoped
  usage records.
- **Alias 8** Aggregate drill links resolve to contributing turns or sessions.

### ADR-0065

Principals and memberships belong to the organization. Resolve attribution at read
time and keep asserted identities distinct from authority.
[Identity and attribution](core-and-authority.md#identity-and-attribution)

- **Alias D1** One person may have several keys, devices or account identities linked
  to a single human principal.
- **Alias D2** Record the asserted user and its source for attribution only and keep
  authentication, billing and limits bound to the credential.

### ADR-0066

Individual disclosure controls also constrain per-person reports. Evaluate them
together with scope and capabilities under [ADR-0214](#adr-0214). [ADR-0305](#adr-0305) settles the self-view for efficiency
findings: the controls never hide a person's own.
[Current grants and disclosure](core-and-authority.md#current-grants-and-disclosure)

### ADR-0067

Derive durable outputs from observed tool calls independently of any later
descriptive label.
[Tool evidence and lineage](observation-and-storage.md#tool-evidence-and-lineage)

- **Alias D6** Track each concrete output separately from a work label and retain
  locators only where disclosure permits.
- **Alias R7** Use a shared filtered index and detail pattern to present recorded
  outputs and coverage.
- **Alias slice1** Store a durable derived record for each evidenced output.
- **Alias slice2** Link outputs to labels and reports through recorded evidence and
  scoped detail views.
- **Alias 7.2** Show output counts and repository coverage alongside scoped spend.
- **Alias 7.3** Provide a filterable output index with links to individual records.
- **Alias 7.4** Show an output’s locator, evidence and producing turn where access
  permits.

### ADR-0068

Use published read-only views and a structured query representation. Historical
section references below identify the corresponding presentation contracts.
[Queries and Ask](intelligence-and-privacy.md#queries-and-ask)

- **Alias 4** The historical presentation section described a query builder and
  shared result shapes over the same scoped query specification.
- **Alias 4.3** The historical presentation section covered saving, pinning,
  exporting and drilling into queries under the viewer’s current scope and limits.
- **Alias D4** The filter tree is the canonical query representation with a URL
  subset and no raw SQL escape.
- **Alias D5** Test generated query plans for allowed views, bound literals and the
  absence of writes or session commands.
- **Alias 1.4** Expose only declared dimensions, measures and joins through approved
  query views.
- **Alias 2a** The structured query specification is the common representation used
  by the planner.
- **Alias 2b** Parse the text grammar into the same specification and apply identical
  planning and authorization checks.

### ADR-0069

Ask uses the checked query surface and records its own model calls through the
gateway.
[Queries and Ask](intelligence-and-privacy.md#queries-and-ask)

- **Alias audit** Each Ask question has an append-only audit row linked to its
  gateway requests for cost and coverage checks.
- **Alias 2.2** The Ask prompt names its role, query method, evidence limits and
  treatment of untrusted content.
- **Alias 3.4** A single validated query gives models without reliable tool use a
  bounded alternative to a multi-step agent.

### ADR-0070

Call labeling waits for the evidence its criteria require, including whether a result
has arrived.
[Labels and their anchors](intelligence-and-privacy.md#labels-and-their-anchors)

### ADR-0071

Allocate costs using estimated token weights for blocks. Text length alone distorts
relative contributions.
[Authority for usage](usage-and-accounting.md#authority-for-usage)

### ADR-0072

Bounded ephemeral analysis can drop excess work. [ADR-0278](#adr-0278) and
[ADR-0279](#adr-0279) extend threading and labeling without stored bodies.
[Capture and privacy](intelligence-and-privacy.md#capture-and-privacy)

### ADR-0073

Anchor an ephemeral label to the request that made its completed turn observable.
[Labels and their anchors](intelligence-and-privacy.md#labels-and-their-anchors)

### ADR-0074

Group related requests into turns and distinguish inferred boundaries from observed
ones.
[Labels and their anchors](intelligence-and-privacy.md#labels-and-their-anchors)

### ADR-0075

Use a shared dialect projection for classification and threading so they agree on
message boundaries.
[Threads without bodies](observation-and-storage.md#threads-without-bodies)

### ADR-0076

Redact once before hashing. Persist the protected bytes whose identity settlement
computed.
[Protected identities and retention](observation-and-storage.md#protected-identities-and-retention)

### ADR-0077

Cover eligible calls by default and distinguish deliberate sampling from incomplete
observation.
[Labels and their anchors](intelligence-and-privacy.md#labels-and-their-anchors)

### ADR-0078

Recompute affected attribution spans when a better block count arrives, preserving
pinned evidence and totals.
[Authority for usage](usage-and-accounting.md#authority-for-usage)

### ADR-0079

Evaluate Ask against independently derived answers to avoid grading the query surface
with its own errors.
[Evidence for improvement](intelligence-and-privacy.md#evidence-for-improvement)

### ADR-0080

Anchor calendar windows to calendar boundaries. Rolling windows move with the
evaluation time.
[Views and navigation](configuration-and-experience.md#views-and-navigation)

### ADR-0081

Strategies rank a prefiltered list. Shadow results supply evidence before a strategy
can affect dispatch.
[Ranking and fallback](routing-and-capacity.md#ranking-and-fallback)

- **1** A routing profile can select a compiled strategy that receives filtered
  candidates and returns a ranking with replay evidence or declines.
- **2** Strategies may only reorder eligible candidates and the gateway falls back to
  declared order if a ranking fails or changes membership.
- **3** Shadow mode records the proposed order while dispatch follows the existing
  policy until the operator enables enforcement.
- **4** A configured deterministic strategy can enforce by operator choice while
  learned parameters still require held-out evidence.
- **5** Profiles pin sessions by default for prefix reuse and can disable pinning for
  per-turn decisions subject to the switch audit.
- **6** Clients can name a profile and operators can set defaults for ordinary model
  requests under the later precedence rules in [ADR-0086](#adr-0086),
  [ADR-0090](#adr-0090) and [ADR-0250](#adr-0250).
- **7** Declared order supplies the baseline and both native stage scoring and an
  external router use the same ranking interface.
- **8** A required capability class admits described targets at or above the floor
  and excludes unclassified targets.
- **9** Gateway-funded routing inference is recorded as gateway usage and deducted
  before reporting net savings.

### ADR-0082

An external advisor can recommend a ranking within an approved pool. Its advice
conveys no routing authority.
[Judgment under uncertainty](routing-and-capacity.md#judgment-under-uncertainty)

- **1** An external strategy declares a client, capable and efficient tiers, and
  either advisory or inline operation.
- **2** Match an external choice by the stable backend and model target key against
  already eligible candidates and decline unmatched choices.
- **3** Advisory ranking reads one cached session and profile verdict and falls back
  on a miss without calling a service during dispatch.
- **4** Refresh advisory verdicts after settlement using background jobs and the
  bounded handoff in [ADR-0283](#adr-0283).
- **Alias §4** The historical generator reference points to the stage router and its
  capable and efficient target mapping in decision 8.
- **5** Send a minimal projection of the open turn drawn first from memory under
  [ADR-0283](#adr-0283) with stored material as fallback.
- **6** Scrub sensitive text in both advisory and inline projections before sending
  it to an external router.
- **7** Inline ranking requires an explicit profile choice and a separate latency
  benchmark for the synchronous external call.
- **8** The reference configuration generator maps the two stage router tiers to
  eligible targets without sharing provider credentials.
- **9** A stage decision uses no inference tokens and an independently funded
  external judge falls outside the gateway usage ledger.
- **10** Operators can deploy a separate router from a pinned checkout through an
  optional Compose overlay.

### ADR-0083

The requested model normally sets a tier floor. See [ADR-0088](#adr-0088) for the
bounded hint exception.
[Eligibility before placement](routing-and-capacity.md#eligibility-before-placement)

- **1** A default profile normally preserves the higher of the requested model’s
  declared class and the profile floor, subject to [ADR-0088](#adr-0088).
- **2** Operator policy determines whether an unclassified requested model bypasses
  the default profile or is refused.
- **3** Record a model seen through the permissive unknown-model policy without
  assigning it a capability class.
- **4** Audit default routes below the requested class and exempt only an eligible
  enforced strategy choice under [ADR-0088](#adr-0088).
- **5** Operators must declare classes for the models their clients request to ensure
  the default profile can route them.

### ADR-0084

Compare capability percentiles within a compatible cohort and retain score
provenance.
[Eligibility before placement](routing-and-capacity.md#eligibility-before-placement)

- **1** Keep source measurements, variants and provenance separately from the derived
  capability projection.
- **2** Compare normalized percentile ranks within matching benchmark cohorts while
  retaining raw measurements in their original units.
- **3** Record the method used to match a source model name and withhold unconfirmed
  fuzzy matches from routing.
- **4** Each source starts disabled and the operator chooses whether to accept its
  terms and enable its data.
- **5** Each import adapter explicitly maps supported benchmarks to the task classes
  and evidence they can substantiate.
- **6** Routing reads a local score projection by model, task and complexity without
  querying storage.
- **7** Put adequate candidates first in declared order and preserve the original
  order when evidence is incomplete or none qualifies.
- **8** Scores can suggest capability classes but only an authorized declaration can
  establish one.

### ADR-0085

Reuse the recorded decision inputs for offline replay. Treat outcome evidence
separately from simulated rankings.
[Ranking and fallback](routing-and-capacity.md#ranking-and-fallback)

- **1** Prefer a strategy’s offline replay callback when re-evaluating a recorded
  decision.
- **2** Rebuild routing context from the recorded facts and leave missing inputs
  unknown.
- **3** Report agreement, switches, costs and outcome coverage separately to avoid
  implying a single quality score.
- **4** Keep feedback and session outcomes distinct from the work-product evidence
  added in [ADR-0139](#adr-0139).
- **5** Only the credential that made the request may submit feedback for its
  disclosed decision identifier.
- **6** Reserve the gateway’s versioned extension prefix for authenticated
  application routes such as feedback.

### ADR-0086

Resolve inherited routing defaults before selection. [ADR-0090](#adr-0090) and
[ADR-0250](#adr-0250) constrain who may override them.
[Eligibility before placement](routing-and-capacity.md#eligibility-before-placement)

- **1** Resolve explicit profiles, permitted mappings and aliases before inherited
  defaults, subject to overrides, project policy and observe-only mode.
- **2** Inherit routing policy from the principal bound to the key and ignore client
  assertions about the user.
- **3** Project principal and unit profile defaults into a local map keyed by the
  credential.
- **4** Warm policy projections at boot, apply changes atomically and bound staleness
  with periodic reconciliation.
- **5** Record the policy source and identifiers and use the same requested-tier
  checks for each inherited default.
- **6** Audit dangling defaults, sourcing conflicts and downgrades while reporting
  attribution differences separately.
- **7** With no inherited default configured, ordinary routing keeps its prior
  behavior and remains subject to the overhead gate.

### ADR-0087

Distinguish a switch forced by a new capability floor from a discretionary routing
change.
[Ranking and fallback](routing-and-capacity.md#ranking-and-fallback)

### ADR-0088

An explicitly enforced strategy may treat a requested tier as a hint. Reinstate the
floor if that strategy falls back. This narrows [ADR-0083](#adr-0083).
[Eligibility before placement](routing-and-capacity.md#eligibility-before-placement)

- **1** The requested tier is a floor unless an enforced profile explicitly treats it
  as a hint and actually makes a choice.
- **2** Reject a hint policy in shadow mode because declared order alone cannot
  justify lowering the tier.
- **3** Record the requested class, hint policy and any reason for reinstating the
  floor.
- **4** Only an enforced hint decision without a strategy fallback is exempt from the
  downgrade audit.
- **5** Use existing model and decision disclosures to identify the selected target
  and inspect why it was chosen.

### ADR-0089

Classify the current ask and bound first-request work. [ADR-0283](#adr-0283) allows
deferred judgments without stored content.
[Judgment under uncertainty](routing-and-capacity.md#judgment-under-uncertainty)

- **Alias Context** The classifier estimates whether the efficient model can complete
  the task and a live judgment adds latency to the request.
- **1** The classifier compares its success forecast against a threshold to reorder
  eligible targets and records replay evidence.
- **2** Operators own the classifier prompt, efficient model card and threshold and
  revisions distinguish changes.
- **3** A profile can disable classification, request a blocking judgment or use the
  default deferred judgment with the memory handoff in [ADR-0283](#adr-0283).
- **4** Blocking classification caches a session’s first verdict for later requests.
- **5** A synchronous classifier call requires explicit deployment consent and a
  separate measured latency budget.
- **6** A deferred forecast can guide later requests only and a cold cache restores
  the requested floor under [ADR-0088](#adr-0088).
- **7** Pinning preserves prefix reuse while unpinned sessions can change tiers after
  a deferred verdict.
- **8** Include classifier inference in gateway spend before calculating net savings.

### ADR-0090

Explicit authority at the principal or unit can override a subordinate routing
default.
[Eligibility before placement](routing-and-capacity.md#eligibility-before-placement)

- **1** A principal or unit can explicitly override more specific defaults except
  where observe-only mode suppresses default routing.
- **2** The highest applicable override wins before ordinary defaults, with the
  project level added in [ADR-0250](#adr-0250).
- **3** Resolve override precedence off the request path and consult the local
  projection before the key default.
- **4** Record the overriding policy and any displaced key default while applying the
  winning profile’s tier rules.
- **5** The managed topology document must represent and validate every supported
  routing profile field.
- **6** The configuration file bootstraps routing and a saved topology document takes
  precedence.

### ADR-0091

Compare strategies over the same recorded candidate population and keep any offline
relaxation of a floor visible.
[Evidence for improvement](intelligence-and-privacy.md#evidence-for-improvement)

- **1** Store an offline classifier forecast once per session, profile and judge
  configuration including revisioned inputs.
- **2** Replay may use a compatible stored forecast when the original decision lacks
  one and must report missing evidence.
- **3** Offline floor comparisons may restore candidates excluded solely by the
  requested tier while preserving other eligibility checks.
- **4** Show the ledger cost of forecasts used alongside the projected cost change.
- **5** State corpus limits and avoid recommending enforcement from a narrow
  evaluation sample.

### ADR-0092

Evaluate a completed response between requests before escalating later work.
[ADR-0283](#adr-0283) permits a transient projection.
[Judgment under uncertainty](routing-and-capacity.md#judgment-under-uncertainty)

### ADR-0093

Refuse new escalation state at capacity to avoid evicting active commitments.
[Judgment under uncertainty](routing-and-capacity.md#judgment-under-uncertainty)

### ADR-0094

Project each dialect according to its wire semantics. Under [ADR-0283](#adr-0283) a
deferred judge can use memory before stored evidence.
[Projections and judgments](intelligence-and-privacy.md#projections-and-judgments)

### ADR-0095

Preserve custom tool identity and completed items when replaying Responses history.
[Wire fidelity and translation](gateway-and-protocols.md#wire-fidelity-and-translation)

### ADR-0096

Prepare economic plans off the request path, reserve live capacity at dispatch and
track durable batch work separately.
[Pools and deferred work](routing-and-capacity.md#pools-and-deferred-work)

### ADR-0097

Schedule against finite price windows and fence dynamically allocated capacity.
[Pools and deferred work](routing-and-capacity.md#pools-and-deferred-work)

### ADR-0098

Make automation settings visible. Changing a routing preference cannot silently grant
consent for another capability.
[Provider and routing editors](configuration-and-experience.md#provider-and-routing-editors)

### ADR-0099

A managed subscription account is a distinct economic target even when several
accounts serve one model.
[Pools and deferred work](routing-and-capacity.md#pools-and-deferred-work)

### ADR-0100

Group settings by the decisions operators need to make while keeping advanced
controls accessible.
[Settings and review](configuration-and-experience.md#settings-and-review)

### ADR-0101

Distinguish queueing observed at the gateway from unreported provider queue depth.
[Local capacity and custody](routing-and-capacity.md#local-capacity-and-custody)

### ADR-0102

Bind managed profiles to the caller’s authority and preserve the source of observed
latency.
[Ranking and fallback](routing-and-capacity.md#ranking-and-fallback)

### ADR-0103

Review discovered models before incorporating them into the managed fleet.
[Provider and routing editors](configuration-and-experience.md#provider-and-routing-editors)

### ADR-0104

Filter large inventories without losing edit context. [ADR-0248](#adr-0248) governs
changes that require review.
[Provider and routing editors](configuration-and-experience.md#provider-and-routing-editors)

### ADR-0105

Resolve recurring tariff windows before scheduling and distinguish a durable turn
from an explicit native batch submission.
[Pools and deferred work](routing-and-capacity.md#pools-and-deferred-work)

### ADR-0106

Rank independent allowance owners. Multiple routes to the same allowance do not
increase the pool.
[Pools and deferred work](routing-and-capacity.md#pools-and-deferred-work)

### ADR-0107

Harness discovery reflects the caller’s authenticated routes and available
configuration.
[Control and discovery](configuration-and-experience.md#control-and-discovery)

### ADR-0108

Delegate agent sequencing, tool dispatch and transcript handling to the shared agent
library while retaining gateway authority.
[Queries and Ask](intelligence-and-privacy.md#queries-and-ask)

- **1** Use one supervised agent runtime for turn sequencing, tools, transcripts and
  request limits.
- **2** Use bounded native sessions for off-path inference including
  OpenAI-compatible extraction under [ADR-0119](#adr-0119).
- **3** Keep the agent runtime out of proxy dispatch, deterministic extraction and
  local model serving.
- **4** Ixway controls prompts, consent, scope, grounding, pricing and audit while
  the runtime enforces request counts.
- **5** Isolate each invocation in memory, expose only authorized tools and stop its
  tasks when the caller exits or the deadline passes.
- **6** Use native provider transport with gateway identity and cost attribution,
  leaving durable retries to the job queue.
- **7** At the Ask data-call limit request a final answer without tools and stop if
  the model still requests one.
- **8** The amended distribution decision uses the published agent runtime package
  with its version and checksum locked.

### ADR-0109

Incomplete stream usage leaves cost unknown even when a client received some output.
[Authority for usage](usage-and-accounting.md#authority-for-usage)

- **1** Complete Anthropic stream usage requires confirmed input and final output
  counts plus a terminal signal.
- **2** Retain reported inputs and raw usage evidence while withholding provisional
  output and reasoning counts.
- **3** Incomplete usage leaves the token total unpriced even when
  [ADR-0115](#adr-0115) allows individual known charges to be shown.
- **4** Token completeness rules leave independent duration pricing and other
  transport usage contracts unchanged.
- **5** Audit priced incomplete usage and distinguish older rows whose completeness
  cannot be established.

### ADR-0110

Attribute an unserved request to the responsible boundary so a policy decision
remains distinct from an upstream failure.
[Admission and refusals](gateway-and-protocols.md#admission-and-refusals)

### ADR-0111

A declared model list is a literal allowlist. An alternative provider name cannot
expand it.
[Eligibility before placement](routing-and-capacity.md#eligibility-before-placement)

### ADR-0112

Normalize tool definitions at ingress so downstream readers compare the same
representation.
[Tool evidence and lineage](observation-and-storage.md#tool-evidence-and-lineage)

- **1** Normalize dialect-specific tool definitions to one canonical shape at
  ingress.
- **2** Convert parameter schemas to the canonical field while retaining unfamiliar
  tool metadata.
- **3** Translate supported function tools and record incompatible hosted tools as
  translation losses.
- **4** Preserve free-form custom tools without inventing JSON schemas and retain
  native calls on supported Responses paths under [ADR-0224](#adr-0224).
- **5** Map explicit tool choices through the canonical vocabulary into the
  provider’s supported spelling.
- **6** Omit unsupported tool directives so the backend’s default can apply.
- **7** Matching dialects relay the original wire representation without rebuilding
  it from normalized tools.

### ADR-0113

Use one tool vocabulary and retain explicit client assertions about agent
relationships as evidence.
[Tool evidence and lineage](observation-and-storage.md#tool-evidence-and-lineage)

### ADR-0114

Expose a common effort vocabulary only where routing can preserve the requested
behavior.
[Discovery and protocol boundaries](gateway-and-protocols.md#discovery-and-protocol-boundaries)

### ADR-0115

An interruption can establish wasted input while leaving answer usage unknown.
[Authority for usage](usage-and-accounting.md#authority-for-usage)

### ADR-0116

Compare tool calls using a signature that excludes the per-invocation ID. Preserve
distinct occurrences for billing and lineage.
[Tool evidence and lineage](observation-and-storage.md#tool-evidence-and-lineage)

### ADR-0117

Return machine-readable errors on API routes even for failures before gateway
dispatch.
[Admission and refusals](gateway-and-protocols.md#admission-and-refusals)

### ADR-0118

Disable automatic provider retries inside agent sessions. Durable retries belong to
the job queue so the caller sees the original error and controls the request budget.
[Restart and coordination](operations-and-reliability.md#restart-and-coordination)

### ADR-0119

A catalog identifies a model independently of the selected endpoint. Keep served
identity separately under [ADR-0295](#adr-0295).
[Discovery and protocol boundaries](gateway-and-protocols.md#discovery-and-protocol-boundaries)

- **1** The runtime revision update was followed by the published package adoption
  recorded in [ADR-0108](#adr-0108).
- **2** Disable transport and agent-session retries separately so durable jobs retain
  control of retries.
- **3** Ask declares its own retry policy and distinguishes repeat attempts from new
  iterations.
- **4** Run OpenAI-compatible extraction through the native agent runtime with an
  explicit Chat transport.
- **5** Read the gateway’s request, backend and resolved model identifiers only from
  allowed response metadata.
- **6** Keep outbound credentials independent of response observation and remove
  authentication headers on anonymous requests.

### ADR-0120

Keep provider cache observations separate from the rules for pricing cached work.
[Authority for usage](usage-and-accounting.md#authority-for-usage)

### ADR-0121

Apply cache controls only within authorized policy and record the evidence behind
optimization decisions.
[Ranking and fallback](routing-and-capacity.md#ranking-and-fallback)

### ADR-0122

Version System One judgments so changed inputs cannot reuse incompatible verdicts.
[ADR-0287](#adr-0287) adds Task Intent.
[Judgment under uncertainty](routing-and-capacity.md#judgment-under-uncertainty)

### ADR-0123

Link shadow and canary judgments to independently observed outcomes before widening a
rollout.
[Evidence for improvement](intelligence-and-privacy.md#evidence-for-improvement)

### ADR-0124

Bind a quote to eligible routes, the request and reviewed tariff evidence. The
eventual receipt describes execution.
[Prices with provenance](usage-and-accounting.md#prices-with-provenance)

### ADR-0125

[ADR-0277](#adr-0277) narrows the original rejection of conditional catalog rates.
Accept only components that can be represented faithfully.
[Prices with provenance](usage-and-accounting.md#prices-with-provenance)

- **1** Accept representable catalogue prices without filling missing structured
  rates from legacy fields, including the standard-request exceptions in
  [ADR-0277](#adr-0277).
- **2** Retire obsolete or duplicate catalogue prices without disturbing negotiated
  rates, overrides or unrelated backends.
- **3** Serialize catalogue updates in one transaction and refresh serving snapshots
  after committing each effective revision.
- **4** A dry run previews changes and rejection reasons without reserving prices or
  writing rows.
- **5** Preserve bounded source evidence and its digest separately from the effective
  date of a route tariff.
- **6** Explicit conditions govern price applicability and a tariff proposal must
  reject any condition it cannot represent exactly.
- **7** Withhold a total when billing conditions remain unresolved and use documented
  provider defaults where [ADR-0277](#adr-0277) allows them.
- **8** Bind quotes and settlements to the evaluator version and reject a mismatch
  before dispatch.

### ADR-0126

An API equivalent is a comparison. [ADR-0130](#adr-0130) makes the reference
available on the key’s receipt.
[Subscription and local costs](usage-and-accounting.md#subscription-and-local-costs)

### ADR-0127

Base explicit cache writes on a versioned prefix decision so changes remain
explainable.
[Wire fidelity and translation](gateway-and-protocols.md#wire-fidelity-and-translation)

### ADR-0128

Omit an unusable credential path from discovery even when a catalog lists the model.
[Discovery and protocol boundaries](gateway-and-protocols.md#discovery-and-protocol-boundaries)

### ADR-0129

Report a release date only on agreement across eligible targets. Scope
account-specific suggestions to that account.
[Discovery and protocol boundaries](gateway-and-protocols.md#discovery-and-protocol-boundaries)

### ADR-0130

Carry the subscription comparison on the owning key’s receipt with its evidence.
[Subscription and local costs](usage-and-accounting.md#subscription-and-local-costs)

### ADR-0131

Evaluate a captured tariff consistently across pricing readers and preserve the
revision used.
[Prices with provenance](usage-and-accounting.md#prices-with-provenance)

### ADR-0132

Separate permissions for financial review and activation. [ADR-0303](#adr-0303)
retires new savings-share documents while preserving price approvals.
[Financial history](usage-and-accounting.md#financial-history)

### ADR-0133

Apply reference pricing only with sufficient condition evidence.
[ADR-0276](#adr-0276) defines the standard subscription request.
[Subscription and local costs](usage-and-accounting.md#subscription-and-local-costs)

- **1** Calculate a subscription request’s conditional token equivalent only from
  complete usage and supported catalogue conditions.
- **2** Use a standard nonregional API request for managed coding subscription
  comparisons, with the Anthropic comparison added by [ADR-0276](#adr-0276).
- **3** Evaluate request-level price bands separately and aggregate conditional rates
  only where [ADR-0276](#adr-0276) establishes equivalence.
- **4** Display the catalogue comparison separately from billed cost and distinguish
  the estimated settlement policy in [ADR-0300](#adr-0300).

### ADR-0134

Record policy refusals with their dimension. [ADR-0302](#adr-0302) replaces the
former budget status without changing historical classifications.
[Admission and refusals](gateway-and-protocols.md#admission-and-refusals)

- **1** Record authenticated budget refusals as body-free ledger errors with cause,
  window and reset information.
- **2** Count gateway refusals by reason while keeping unauthenticated attempts out
  of the ledger.
- **3** Identify policy refusals from the existing gateway error status and
  recognized refusal dimension.
- **4** Count refusals within errors and subtract them when reporting faults.
- **5** Explain the refusal and reset time using 429 for spent budgets under
  [ADR-0302](#adr-0302) while mixed authorization rechecks retain 403.

### ADR-0135

Present the count of unpriced work alongside an aggregate of known money.
[Authority for usage](usage-and-accounting.md#authority-for-usage)

### ADR-0136

Keep a consistent error envelope on gateway-owned APIs and preserve client dialects
on provider routes.
[Admission and refusals](gateway-and-protocols.md#admission-and-refusals)

- **1** Gateway-owned errors use a stable type, actionable message and optional
  structured details with status determined by type.
- **2** Return field validation failures as HTTP 422 with structured messages for
  each invalid field.
- **3** Preserve established machine codes as error types and normalize ambiguous or
  prose-only values.
- **4** Keep provider-compatible model routes in their native error dialect.
- **5** Document gateway and provider error formats separately in OpenAPI and
  identify plain-text exceptions.
- **6** Preserve machine-readable failures through request parsing and avoid HTML
  error responses on machine routes.

### ADR-0138

Ask draws from results already held. Access to stored content requires an authorized
row and separate disclosure.
[Queries and Ask](intelligence-and-privacy.md#queries-and-ask)

### ADR-0139

Bind detector-backed work products to the routing decisions that served the turn.
[Labels and their anchors](intelligence-and-privacy.md#labels-and-their-anchors)

### ADR-0141

Supply Ask with server-verified page context and recheck authority as the reader
navigates.
[Queries and Ask](intelligence-and-privacy.md#queries-and-ask)

- **1** Mount Ask as a persistent panel inside the authenticated dashboard session.
- **2** Keep the page interactive while the complementary Ask panel is open.
- **3** Share the question interface between the standalone page and drawer with
  separate element identifiers.
- **4** The server derives page context from the browser location and validates the
  supported filters.
- **5** Show the context that would reach the model and let the reader remove
  individual fields.
- **6** Present authorized page context to the conversation as its first tool result.
- **7** Save the structured context used for the question in the audit record without
  storing a full transcript.
- **Alias 5.2** The historical presentation reference describes an Ask drawer
  available across dashboard pages.

### ADR-0142

Coalesce changes into cross-node snapshots to avoid multiplying per-request traffic
by cluster size.
[Restart and coordination](operations-and-reliability.md#restart-and-coordination)

### ADR-0143

Serialize the ledger chain update while preparing independent evidence outside the
critical section.
[Relay and durable observation](observation-and-storage.md#relay-and-durable-observation)

### ADR-0144

Reuse settled history without storing redundant copies of the same evidence.
[Storage under load](observation-and-storage.md#storage-under-load)

### ADR-0145

Load the inputs for a derivation together and group writes of its findings.
[Storage under load](observation-and-storage.md#storage-under-load)

### ADR-0146

A logical sequence can reuse a base and store only its suffix. Preserve the base
until dependants are released.
[Threads without bodies](observation-and-storage.md#threads-without-bodies)

### ADR-0147

The former bundled PostgreSQL 18 choice was replaced by [ADR-0292](#adr-0292).
External 18 databases and retained rollback volumes remain relevant.
[Upgrades and recovery](operations-and-reliability.md#upgrades-and-recovery)

### ADR-0148

Standalone serves one organization. [ADR-0291](#adr-0291) places reusable isolation
in core and leaves organization selection to deployment adapters.
[One organization per installation](core-and-authority.md#one-organization-per-installation)

- **1** One standalone installation serves one organization across its users,
  projects and nodes.
- **2** Hosted organization selection and provisioning stay external while
  [ADR-0291](#adr-0291) assigns reusable tenant enforcement to core.
- **3** Bind a verified tenant before checking current actor, resource and disclosure
  authority under [ADR-0291](#adr-0291).
- **4** Keep standalone boot and operation independent of hosted services and refuse
  shared admission until isolation is qualified under [ADR-0291](#adr-0291).

### ADR-0149

Access depends on present authority, project scope and disclosure.
[ADR-0214](#adr-0214) refines roles and configuration capabilities.
[Current grants and disclosure](core-and-authority.md#current-grants-and-disclosure)

- **1** Derive authority from current accounts and grants and check disclosure
  separately under [ADR-0214](#adr-0214).
- **2** Check admission and persisted authentication evidence under the updated
  enrollment and freshness rules in [ADR-0169](#adr-0169), [ADR-0181](#adr-0181) and
  [ADR-0251](#adr-0251).
- **3** Bind key custody to authenticated ownership and project at issuance and treat
  asserted identities as attribution only.
- **4** Apply current scope throughout reads, sharing and delivery with the
  disabled-project history rules in [ADR-0253](#adr-0253).
- **5** Recheck authority at delivery and lock sensitive commands with revision
  checks while ordinary display events follow [ADR-0247](#adr-0247).
- **6** Authenticate gateway traffic from a leased local authority snapshot and
  refuse expired state without a request-time database call.
- **7** Use named scoped automation credentials and protect stored secrets with a
  versioned keyring independent of browser signing keys.

### ADR-0150

Authorize a command before dispatch and report success only after commit.
[Current grants and disclosure](core-and-authority.md#current-grants-and-disclosure)

### ADR-0151

Recheck authority on descendant dispatch and reserve global privacy changes for the
appropriate scope.
[Current grants and disclosure](core-and-authority.md#current-grants-and-disclosure)

### ADR-0152

Keep development bootstrap conveniences separate from production owner assurance.
[Assurance and credentials](core-and-authority.md#assurance-and-credentials)

### ADR-0153

Bootstrap the first owner explicitly and expose management discovery within its
intended authority.
[Assurance and credentials](core-and-authority.md#assurance-and-credentials)

### ADR-0154

Protect the acting account during account administration and offboarding.
[Assurance and credentials](core-and-authority.md#assurance-and-credentials)

### ADR-0155

Browsing settings and committing sensitive writes require different assurance checks.
[Assurance and credentials](core-and-authority.md#assurance-and-credentials)

### ADR-0156

Reconnecting a subscription account replaces login material while preserving policy.
[ADR-0210](#adr-0210) extends recovery.
[Assurance and credentials](core-and-authority.md#assurance-and-credentials)

### ADR-0157

Separate platform management authority from inference credentials. A key for one
purpose cannot substitute for the other.
[Assurance and credentials](core-and-authority.md#assurance-and-credentials)

### ADR-0158

Make expiry a deliberate credential decision subject to the project’s lifetime
limits.
[Assurance and credentials](core-and-authority.md#assurance-and-credentials)

### ADR-0159

Choose an eligible model before placing it on a local replica.
[Local capacity and custody](routing-and-capacity.md#local-capacity-and-custody)

### ADR-0160

Attribute live runtime evidence and resource handoffs to the engine that actually
owns the work.
[Local capacity and custody](routing-and-capacity.md#local-capacity-and-custody)

### ADR-0161

Compare calibrated performance only within the conditions represented by reviewed
fleet evidence.
[Local capacity and custody](routing-and-capacity.md#local-capacity-and-custody)

### ADR-0162

Avoid redundant attribution and capture writes while preserving the logical record.
[Storage under load](observation-and-storage.md#storage-under-load)

### ADR-0163

Compress eligible captures for storage. Readers must support the representation
before writers enable it.
[Protected identities and retention](observation-and-storage.md#protected-identities-and-retention)

### ADR-0164

Prepare protected content before checking out storage resources to shorten the
transaction.
[Protected identities and retention](observation-and-storage.md#protected-identities-and-retention)

### ADR-0165

Close the HTTP/1 connection on a generic error fallback to prevent reuse of stale
reader state.
[Streams and connection ownership](gateway-and-protocols.md#streams-and-connection-ownership)

### ADR-0166

Hold pipeline credit through an accepted writer commit so concurrent work remains
bounded.
[Relay and durable observation](observation-and-storage.md#relay-and-durable-observation)

### ADR-0167

Size the bundled database’s shared-memory ceiling separately from the memory it
actually consumes.
[Upgrades and recovery](operations-and-reliability.md#upgrades-and-recovery)

### ADR-0168

Completing reauthentication must satisfy the assurance required by the destination.
[Assurance and credentials](core-and-authority.md#assurance-and-credentials)

### ADR-0169

Separate authenticator enrollment from the checks a particular operation requires.
[Assurance and credentials](core-and-authority.md#assurance-and-credentials)

### ADR-0170

Resolve a Codex model against its specific catalog entry, falling back to the
matching OpenAI description.
[Discovery and protocol boundaries](gateway-and-protocols.md#discovery-and-protocol-boundaries)

### ADR-0171

Send refusals on the connection returned by the latest body read.
[Streams and connection ownership](gateway-and-protocols.md#streams-and-connection-ownership)

### ADR-0172

Prefer available accounts over cooling ones. Wait for an account check and retain a
fallback when all are cooling.
[Pools and deferred work](routing-and-capacity.md#pools-and-deferred-work)

### ADR-0173

A committed response reports failure within its own streaming protocol.
[Streams and connection ownership](gateway-and-protocols.md#streams-and-connection-ownership)

### ADR-0174

Preserve the reader’s disclosure state during live refresh.
[Views and navigation](configuration-and-experience.md#views-and-navigation)

### ADR-0175

Use stream-compatible keepalives during silence and carry the updated connection into
later writes.
[Streams and connection ownership](gateway-and-protocols.md#streams-and-connection-ownership)

### ADR-0176

Drain active requests before stopping the services they need.
[Restart and coordination](operations-and-reliability.md#restart-and-coordination)

### ADR-0177

Strip intermediary forwarding headers before constructing the upstream request.
[Wire fidelity and translation](gateway-and-protocols.md#wire-fidelity-and-translation)

### ADR-0178

Separate evaluation evidence from the model under test when qualifying extraction.
[Evidence for improvement](intelligence-and-privacy.md#evidence-for-improvement)

### ADR-0179

Use Cloudflare’s native transport for Clef and validate identity and answers under
the shared System One contract. Live qualification is separate.
[Judgment under uncertainty](routing-and-capacity.md#judgment-under-uncertainty)

### ADR-0180

Retain field-level provenance when deterministic and model-based extraction
contribute to one result. [ADR-0273](#adr-0273) revises scope.
[Projections and judgments](intelligence-and-privacy.md#projections-and-judgments)

### ADR-0181

Enforce the organization’s assurance policy at save time and surface a refusal to the
person making the change.
[Assurance and credentials](core-and-authority.md#assurance-and-credentials)

### ADR-0182

Use native dialogs for row editing to preserve keyboard behavior and focus ownership.
[Settings and review](configuration-and-experience.md#settings-and-review)

### ADR-0183

Synchronize attached backend models when account policy changes.
[Provider and routing editors](configuration-and-experience.md#provider-and-routing-editors)

### ADR-0184

Start model configuration from standard capabilities and make overrides explicit.
[Provider and routing editors](configuration-and-experience.md#provider-and-routing-editors)

### ADR-0185

Use Chat Completions for Ask where usage arrives after the answer text.
[Queries and Ask](intelligence-and-privacy.md#queries-and-ask)

### ADR-0186

Separate replayable content from the structural record of work. [ADR-0278](#adr-0278)
enables threading without retained bodies.
[Threads without bodies](observation-and-storage.md#threads-without-bodies)

### ADR-0187

Keep credential storage independent of the provider’s authentication scheme.
[Assurance and credentials](core-and-authority.md#assurance-and-credentials)

### ADR-0188

Auxiliary analysis has its own eligibility checks and must stay separate from primary
traffic.
[Capture and privacy](intelligence-and-privacy.md#capture-and-privacy)

### ADR-0189

Associate ephemeral auxiliary analysis with the request whose bytes were examined.
[Labels and their anchors](intelligence-and-privacy.md#labels-and-their-anchors)

### ADR-0190

Use position for unmatched spawn relationships only until stronger evidence arrives.
[Tool evidence and lineage](observation-and-storage.md#tool-evidence-and-lineage)

### ADR-0191

Show which tool shapes and observations support a work report so readers can judge
coverage.
[Readable evidence](configuration-and-experience.md#readable-evidence)

### ADR-0192

Inferred work context can describe activity without conferring project authority.
[ADR-0299](#adr-0299) distinguishes repositories and topics.
[Identity and attribution](core-and-authority.md#identity-and-attribution)

### ADR-0193

Core owns basic findings and review. Optional external analysis has its own consent
boundary.
[Evidence for improvement](intelligence-and-privacy.md#evidence-for-improvement)

### ADR-0194

Carry work context across compatible views without changing the reader’s authorized
scope.
[Views and navigation](configuration-and-experience.md#views-and-navigation)

### ADR-0195

Use repository identity for the work-project selector. [ADR-0299](#adr-0299) retains
inferred topics separately.
[Views and navigation](configuration-and-experience.md#views-and-navigation)

### ADR-0196

At the drain deadline, signal a stream failure in-band and submit the observed
attempt for settlement.
[Streams and connection ownership](gateway-and-protocols.md#streams-and-connection-ownership)

### ADR-0197

OpenAI Chat exposes translated reasoning when present. Anthropic, Responses and
Gemini each require the corresponding display request. Record withheld reasoning as a
translation loss.
[Wire fidelity and translation](gateway-and-protocols.md#wire-fidelity-and-translation)

### ADR-0198

Render instants in the viewer’s local time and retain unambiguous underlying
timestamps.
[Readable evidence](configuration-and-experience.md#readable-evidence)

### ADR-0199

Bound local dashboard timing samples so instrumentation cannot grow with the full
lifetime of a process.
[Metrics and audit](operations-and-reliability.md#metrics-and-audit)

### ADR-0200

Use recorded test history to choose bounded diagnostic runs and preserve failures as
evidence.
[Reproducible qualification](operations-and-reliability.md#reproducible-qualification)

### ADR-0201

Tie replay findings to current occurrences and retain independent review of the
proposed improvement. [ADR-0305](#adr-0305) moves the disclosure checks from
detection to reading and lets a person see their own findings under any floor.
[Evidence for improvement](intelligence-and-privacy.md#evidence-for-improvement)

### ADR-0202

Resume scans over retained evidence with a bounded cadence to avoid restarting the
whole history. [ADR-0305](#adr-0305) reverses the rule that a scan borrows the
authority of the person who enabled it, and replaces the full nightly reread.
[Evidence for improvement](intelligence-and-privacy.md#evidence-for-improvement)

### ADR-0203

Combine recommendations within their evidence and custody scope. A shared pattern
cannot widen disclosure. [ADR-0305](#adr-0305) supplies the separate policy that
organization-wide patterns needed.
[Evidence for improvement](intelligence-and-privacy.md#evidence-for-improvement)

### ADR-0204

A common setup flow produces the credentials and native configuration each harness
requires.
[Control and discovery](configuration-and-experience.md#control-and-discovery)

### ADR-0205

Sending an improvement prompt outside the installation is an explicit export of
metadata. [ADR-0305](#adr-0305) drops the aggregate-export requirement for a
prompt about the person's own work.
[Capture and privacy](intelligence-and-privacy.md#capture-and-privacy)

### ADR-0206

Preserve client-reported harness origin as an assertion with provenance.
[Identity and attribution](core-and-authority.md#identity-and-attribution)

### ADR-0207

Start efficiency analysis from quantities and bound allocations by the cost actually
recorded.
[Authority for usage](usage-and-accounting.md#authority-for-usage)

### ADR-0208

Telemetry defines shared visual and interaction conventions. Keep the source and
component examples together.
[Readable evidence](configuration-and-experience.md#readable-evidence)

### ADR-0209

The mark and the type system are separate choices. [ADR-0211](#adr-0211) replaces the
original heading face.
[Readable evidence](configuration-and-experience.md#readable-evidence)

### ADR-0210

Recover guided subscription sign-in according to the stage reached and preserve the
account’s policy.
[Assurance and credentials](core-and-authority.md#assurance-and-credentials)

### ADR-0211

Use Outfit for display headings and figures. [ADR-0218](#adr-0218) covers the
supporting typefaces.
[Readable evidence](configuration-and-experience.md#readable-evidence)

### ADR-0212

Separate dashboard spaces by reader task and keep configuration in one location.
[Views and navigation](configuration-and-experience.md#views-and-navigation)

- **1** Separate personal, organizational and gateway views according to the data
  each reader can access.
- **2** Give each shared configuration object one editor and link to it from
  monitoring pages.
- **3** Use consistent headings, landing pages and icons to identify navigation
  concepts.
- **4** Remember whether the account prefers a single space or all spaces together.
- **5** Place shared tools in the header and personal options in the user menu.
- **6** Separate incurred spend, baseline savings and potential improvements by
  accounting basis.
- **7** Retire old pages from active navigation and point readers to their
  replacements before removal.
- **8** Apply consistent placement and navigation rules when adding pages or
  controls.
- **Alias O1** Keep one editor for each shared object under Configure.
- **Alias O3** The selected space frames the question. Every page enforces current
  data scope independently of navigation.
- **Alias O13** Place a setting with the object it controls.

### ADR-0213

Lead with the chart and keep definitions and caveats accessible alongside it.
[Readable evidence](configuration-and-experience.md#readable-evidence)

### ADR-0214

Role presets bundle permissions. Evaluate capability, scope and disclosure
separately, including access to the audit reader.
[Current grants and disclosure](core-and-authority.md#current-grants-and-disclosure)

- **1** Combine permitted actions, data scope and disclosure to decide access.
- **2** Finance, leadership and security administration carry distinct permissions
  and leader detail views remain scoped under [ADR-0301](#adr-0301).
- **3** Split configuration access by area with fresh assurance for changes and a
  separate sign-in capability under [ADR-0260](#adr-0260).
- **4** Admit a page only when its data model honors the viewer’s scope and the
  viewer has the required disclosure.
- **5** An access preset expands into ordinary roles, grants and disclosure choices
  the administrator can inspect.
- **6** Owners and security administrators can review access history and inspect the
  credentials, grants and sessions affected by offboarding.

### ADR-0215

A business unit can bound visibility. [ADR-0301](#adr-0301) extends detail navigation
inside the leader’s authorized scope.
[Current grants and disclosure](core-and-authority.md#current-grants-and-disclosure)

- **1** A unit grant covers that unit and its current descendants with expiry and
  audit checks.
- **2** A unit grant scopes reporting without granting configuration powers or
  changing routing policy.
- **3** Enforce unit scope on reads and admit leader detail views only under the
  reach checks in [ADR-0301](#adr-0301).
- **4** Apply minimum group size and narrative disclosure inside the scoped
  population.
- **5** Keep unattributed spend outside unit reports and reserve it for
  organization-wide readers.

### ADR-0216

Keep entity detail independent of dashboard space and preserve a route back to the
originating view.
[Views and navigation](configuration-and-experience.md#views-and-navigation)

### ADR-0217

Save the view’s address and rerun its query with the viewer’s current grants.
[Views and navigation](configuration-and-experience.md#views-and-navigation)

### ADR-0218

Use Figtree for interface text and JetBrains Mono for values alongside the display
face.
[Readable evidence](configuration-and-experience.md#readable-evidence)

### ADR-0219

Animate the traffic mark from observed activity so decoration cannot imply traffic on
an idle installation.
[Readable evidence](configuration-and-experience.md#readable-evidence)

### ADR-0220

The earlier Debian image choice is historical. Current builds use a pinned Wolfi base
and verified build inputs.
[Upgrades and recovery](operations-and-reliability.md#upgrades-and-recovery)

### ADR-0221

The proposed exception policy called for expiring risk reviews. Check the actual
release gates before relying on any exception.
[Upgrades and recovery](operations-and-reliability.md#upgrades-and-recovery)

### ADR-0222

Preserve native Codex tools and the session cache key in streamed Responses.
[Wire fidelity and translation](gateway-and-protocols.md#wire-fidelity-and-translation)

### ADR-0223

Forward explicit generation controls through compatible translations and report
unsupported mappings.
[Wire fidelity and translation](gateway-and-protocols.md#wire-fidelity-and-translation)

### ADR-0224

Buffered Responses require a complete terminal item. Preserve native calls and usage
or report the failed attempt.
[Wire fidelity and translation](gateway-and-protocols.md#wire-fidelity-and-translation)

### ADR-0225

Determine stream completion from protocol events. A transport close alone cannot
establish success.
[Streams and connection ownership](gateway-and-protocols.md#streams-and-connection-ownership)

### ADR-0226

Preserve opaque reasoning, assistant phase and custom tools across native multi-turn
Responses.
[Wire fidelity and translation](gateway-and-protocols.md#wire-fidelity-and-translation)

### ADR-0227

Keep instruction boundaries stable when preparing a cacheable Codex prefix.
[Wire fidelity and translation](gateway-and-protocols.md#wire-fidelity-and-translation)

### ADR-0228

Scope subscription usage observations to the model key’s authority and the relevant
allowance owner.
[Pools and deferred work](routing-and-capacity.md#pools-and-deferred-work)

### ADR-0229

The installation identity proposal separates management scope from the identity of an
individual workload.
[One organization per installation](core-and-authority.md#one-organization-per-installation)

### ADR-0230

Originally proposed. Preserve evidence returned during external sign-in so a later
session check can apply current policy.
[Assurance and credentials](core-and-authority.md#assurance-and-credentials)

### ADR-0231

Originally proposed. Managed authorization retains its original expiry across
subsequent use.
[Assurance and credentials](core-and-authority.md#assurance-and-credentials)

### ADR-0232

Originally proposed. Deployment-owned infrastructure and membership settings must
remain distinct from customer-editable gateway policy.
[One organization per installation](core-and-authority.md#one-organization-per-installation)

- **1** Classify managed settings and operations explicitly and deny unclassified
  changes even for locally privileged actors.
- **2** Enforce ownership on writes, resets and effective reads and validate
  deployment settings at boot.
- **3** Deployment authority controls infrastructure with the bounded customer
  configuration exceptions in [ADR-0252](#adr-0252).
- **4** External management controls managed membership and ownership while local
  grants can further restrict access.
- **5** Managed mode disables the legacy administrator bearer and keeps scoped
  automation separate from signed management.
- **6** Restrict customer secrets to provider use and bind credential purpose and
  destination under [ADR-0261](#adr-0261).
- **7** A managed portal link must use a verified HTTPS origin and cannot convey
  identity or authority.

### ADR-0233

Originally proposed. Treat external owner grants as explicit and revocable. A stale
assertion cannot recreate a revoked grant.
[Assurance and credentials](core-and-authority.md#assurance-and-credentials)

### ADR-0234

Originally proposed. Optional composition reuses core enforcement. Standalone
operation must work with deployment adapters absent.
[One organization per installation](core-and-authority.md#one-organization-per-installation)

### ADR-0235

Originally proposed. Readiness depends on setup and current authority. A running
process alone is insufficient.
[One organization per installation](core-and-authority.md#one-organization-per-installation)

### ADR-0236

Verify management TLS against the original connection before trusting its transport
properties.
[Assurance and credentials](core-and-authority.md#assurance-and-credentials)

### ADR-0237

Reevaluate federated sessions against the current identity-provider connection
policy.
[Assurance and credentials](core-and-authority.md#assurance-and-credentials)

### ADR-0238

Originally proposed. Durable usage receipts and local preflight admission provide
separate evidence about completed and prospective work.
[Financial history](usage-and-accounting.md#financial-history)

### ADR-0239

Originally proposed. Optional deployment custody can require a commit before
dispatch. A failed transfer denies execution without retrying dispatch.
[Pools and deferred work](routing-and-capacity.md#pools-and-deferred-work)

### ADR-0240

After offline restore, reestablish independent authority before the restored
installation can serve traffic.
[Upgrades and recovery](operations-and-reliability.md#upgrades-and-recovery)

### ADR-0241

Register NVIDIA-hosted chat as a distinct provider while reusing compatible transport
behavior.
[Discovery and protocol boundaries](gateway-and-protocols.md#discovery-and-protocol-boundaries)

### ADR-0242

Imported model cards are bounded, reviewed snapshots with provenance. A linked page
grants no permission to fetch it.
[Provider and routing editors](configuration-and-experience.md#provider-and-routing-editors)

### ADR-0243

Historical demonstration design used observed work to illustrate product behavior. It
supplies no production qualification.
[Reproducible qualification](operations-and-reliability.md#reproducible-qualification)

### ADR-0244

Retain native harness and workspace evidence with its source. Neither establishes
access rights.
[Identity and attribution](core-and-authority.md#identity-and-attribution)

### ADR-0245

Separate offline rehearsal from live work that needs an explicit reservation and
admission.
[Reproducible qualification](operations-and-reliability.md#reproducible-qualification)

### ADR-0246

Size sessions by observed spend. A session associated with a pull request can only
estimate that change’s cost.
[Readable evidence](configuration-and-experience.md#readable-evidence)

### ADR-0247

Recheck display authority on interaction without turning each read into a privileged
mutation or security event.
[Current grants and disclosure](core-and-authority.md#current-grants-and-disclosure)

### ADR-0248

Stage typed configuration edits for one review and enforce current authority again on
save.
[Settings and review](configuration-and-experience.md#settings-and-review)

- **1** Group configuration pages by task and show only the areas the current reader
  may access.
- **2** Stage edits together and show their scope and consequences in one review
  before an explicit save.
- **3** Select controls from the declared value type so equivalent settings behave
  consistently across pages.
- **4** Show each setting’s purpose, scope, state and history and explain locks or
  unavailable actions.
- **5** Routing strategy cards explain readiness and identify what prevents a
  strategy from deciding.
- **6** Use plain routing terminology in the interface while preserving stored
  identifiers and API fields.
- **7** Setup links readiness gaps to their owning controls and guides operators to a
  first priced request.

### ADR-0249

Inspect a profile visually and replay it before enforcing a change.
[Provider and routing editors](configuration-and-experience.md#provider-and-routing-editors)

- **1** Separate profile editing, routing policy, judges and experiments into
  distinct routing views.
- **2** Show the saved profile’s recent decisions, declines, restored floors and
  actual dispatches.
- **3** Present strategy readiness and experimental status beside the strategy’s own
  configuration options.
- **4** Let operators order models within quality bands without silently changing
  declared capabilities.
- **5** Preview routing changes against recorded requests and distinguish cost and
  switch estimates from evidence of quality.
- **6** Explain effective defaults, locks, missing profiles and which keys or
  principals reach each profile.
- **7** Keep gateway-wide routing choices and the profiles they override in the
  routing policy view.

### ADR-0250

Projects delegate model choice, profile management and limits within boundaries set
by organization administrators.
[Current grants and disclosure](core-and-authority.md#current-grants-and-disclosure)

- **1** Organization administrators define model access, delegation and project
  limits, with direct requests covered by [ADR-0269](#adr-0269) and observe-only
  behavior by [ADR-0271](#adr-0271).
- **2** Project administrators can tighten limits within their grants while
  hierarchical budget allocation remains a separate decision.
- **3** Project-built profiles use a project namespace and only permitted models,
  while keys may name profiles on their allowlist.
- **4** Project defaults sit between team and organization in the local projection
  and broader locked defaults take precedence.
- **5** Projects separate workloads and delegated authority while teams organize
  people for reporting and routing.
- **6** The project editor limits delegated administrators to authorized projects and
  changes within their assigned limits.

### ADR-0251

The old sliding reauthentication controls are retired. Browser idle expiry and
verification for protected actions are separate checks.
[Assurance and credentials](core-and-authority.md#assurance-and-credentials)

- **1** Browser sessions now use an inactivity timeout in place of the earlier
  sliding or fixed reauthentication choice.
- **2** Interactive browser activity restarts the inactivity timer while polling,
  heartbeats and reconnects leave it unchanged.
- **3** An absolute session lifetime and any earlier identity-provider expiry bound
  continued access even during activity.
- **4** Restore supported drafts through checked sign-in and require explicit review
  after browser session expiry.

### ADR-0252

Show managed settings with their ownership and effective values. Apply current
session policy under [ADR-0251](#adr-0251).
[One organization per installation](core-and-authority.md#one-organization-per-installation)

- **1** A managed installation shows relevant host-owned settings as read-only and
  hides internal tuning controls.
- **2** The shared configuration interface adapts its visibility and editing controls
  to standalone or managed ownership.
- **3** Managed customers may configure supported providers and routing within host
  limits while executable modules and host credentials stay protected.
- **4** Customer-supplied destinations must pass egress checks before use.
- **5** Managed customers can set browser inactivity policy while the absolute
  session lifetime remains outside their control.
- **6** Export destinations and delivery credentials remain under deployment control.

### ADR-0253

Disabled projects remain part of authorized deployment totals. Disabling admission
does not rewrite history.
[Current grants and disclosure](core-and-authority.md#current-grants-and-disclosure)

### ADR-0254

Present request shaping as compression and describe which bytes it can change.
[Readable evidence](configuration-and-experience.md#readable-evidence)

### ADR-0255

Isolate synthetic replay in its own organization and database. Preserve the origin of
every fixture.
[Reproducible qualification](operations-and-reliability.md#reproducible-qualification)

### ADR-0256

Exercise ordinary personas against a frozen demonstration state without granting live
inference access.
[Reproducible qualification](operations-and-reliability.md#reproducible-qualification)

### ADR-0257

Keep wire rehearsal and recovery on a fresh copy independent so a fixture cannot
stand in for a successful restore.
[Reproducible qualification](operations-and-reliability.md#reproducible-qualification)

### ADR-0258

Exception handlers carry the current connection through body reads and writes,
including the error path.
[Streams and connection ownership](gateway-and-protocols.md#streams-and-connection-ownership)

### ADR-0259

Package the guided sign-in helper with supported images so operators can complete the
flow without an extra toolchain.
[Upgrades and recovery](operations-and-reliability.md#upgrades-and-recovery)

### ADR-0260

Accepted after proposal. Sign-in policy has a separate configuration capability with
organization-wide scope.
[Current grants and disclosure](core-and-authority.md#current-grants-and-disclosure)

### ADR-0261

Bind a managed credential to its declared use and destination through storage and
dispatch.
[Assurance and credentials](core-and-authority.md#assurance-and-credentials)

### ADR-0262

Expiring task grants bound strict local placement by the resources actually reserved.
[Local capacity and custody](routing-and-capacity.md#local-capacity-and-custody)

### ADR-0263

Fence native trials to an engine incarnation so a stale completion cannot free a
newer reservation.
[Local capacity and custody](routing-and-capacity.md#local-capacity-and-custody)

### ADR-0264

Make queued inference visible through metadata and bound result collection.
[Pools and deferred work](routing-and-capacity.md#pools-and-deferred-work)

### ADR-0265

Check project access and current custody when operating on durable work.
[Pools and deferred work](routing-and-capacity.md#pools-and-deferred-work)

### ADR-0266

Reserve fallback models for their named triggers. They do not participate in ordinary
ranking.
[Ranking and fallback](routing-and-capacity.md#ranking-and-fallback)

### ADR-0267

Keep attributable security history separate from aggregate product analytics, with
independent retention and disclosure.
[Metrics and audit](operations-and-reliability.md#metrics-and-audit)

### ADR-0268

A storage redesign must remove measured work while preserving settlement, reference
integrity and recovery.
[Storage under load](observation-and-storage.md#storage-under-load)

### ADR-0269

The project model list limits direct requests and project-built profiles. Authorized
organization profiles keep their own targets even when selected by a default or
mapping.
[Eligibility before placement](routing-and-capacity.md#eligibility-before-placement)

### ADR-0270

Default the savings baseline to the requested model. A declaration can supply a
fallback or explicit override. This amends [ADR-0009](#adr-0009).
[Savings and comparison](usage-and-accounting.md#savings-and-comparison)

### ADR-0271

Observe-only projects preserve requested routing within the admission and provider
constraints that still apply.
[Eligibility before placement](routing-and-capacity.md#eligibility-before-placement)

### ADR-0272

A model-specific concurrency threshold guides diversion within a backend. Admission
limits remain separate. Apply reasoning defaults per attempt.
[Local capacity and custody](routing-and-capacity.md#local-capacity-and-custody)

### ADR-0273

New classification policies can cover all keys. Existing policies without a scope
retain listed-key coverage and their original generation. This extends
[ADR-0180](#adr-0180).
[Projections and judgments](intelligence-and-privacy.md#projections-and-judgments)

### ADR-0274

A separately configured labeling gateway requires an appropriate credential for that
destination. Never send a local bootstrap assertion there.
[Assurance and credentials](core-and-authority.md#assurance-and-credentials)

### ADR-0275

Preview a directory import against current state, then recheck the same proposed
changes before applying them together.
[Plans and delegated control](core-and-authority.md#plans-and-delegated-control)

### ADR-0276

Use standard-request assumptions for the subscription API equivalent and distinguish
it from the subscription fee.
[Subscription and local costs](usage-and-accounting.md#subscription-and-local-costs)

### ADR-0277

Price supported standard-request components and measured fees. Preserve partial
coverage when a component remains unpriced. This amends [ADR-0125](#adr-0125).
[Prices with provenance](usage-and-accounting.md#prices-with-provenance)

- **1** Seed supported standard token rates, cache-duration rates and per-call search
  fees and reject conditions the price table cannot represent.
- **2** Determine the billed mode from provider usage first, then captured request
  facts and documented API defaults.
- **3** Keep standard price-table totals unavailable for nonstandard modes unless a
  separate applicable tariff supplies the price.
- **4** Normalize provider-reported search counts and charge them at the catalogue’s
  per-call rate.
- **5** Keep an unmetered priced fee visible as partial coverage, count the priced
  floor toward budgets and leave total cost and savings unknown.
- **6** Record the pricing evaluator version on settlements and reject outstanding
  quotes from incompatible versions.
- **7** Reseeding changes future prices while preserving settled ledger values,
  hashes and higher-priority agreed rates.

### ADR-0278

Stored block identities support threads and tool pairing without retained bodies.
Readable replay still needs content. This revises [ADR-0031](#adr-0031) and
[ADR-0072](#adr-0072).
[Threads without bodies](observation-and-storage.md#threads-without-bodies)

### ADR-0279

A configured backend can label eligible calls from memory and summarize sessions.
[ADR-0280](#adr-0280) supplies a narrower opt-out. This revises the defaults in
[ADR-0034](#adr-0034) and [ADR-0072](#adr-0072).
[Capture and privacy](intelligence-and-privacy.md#capture-and-privacy)

### ADR-0280

Privacy mode on a key or project prevents new body storage and labeling. Structural
and accounting evidence remains. [ADR-0305](#adr-0305) extends it to efficiency
detection.
[Capture and privacy](intelligence-and-privacy.md#capture-and-privacy)

### ADR-0281

The control MCP acts for a person. Every plan needs browser approval against current
authority and state.
[Plans and delegated control](core-and-authority.md#plans-and-delegated-control)

- **1** Isolate the control MCP on the management plane from inference and the
  separate retrieval endpoint.
- **2** Use a maintained MCP implementation for protocol handling while Ixway retains
  authorization and tool policy.
- **3** Bind control access to one person through a scoped expiring personal token or
  an explicitly enabled OAuth grant.
- **4** Recheck the person’s authority, credential scope, project access, disclosures
  and consent on every tool call.
- **5** Every plan requires browser approval and atomic revision checks. Keys need a
  budget and expiry. Capture off leaves privacy mode unchanged.
- **6** Keep secret values outside the transcript and use a short-lived browser flow
  for credential entry.
- **7** Exclude privacy policy changes, identity administration, credential
  disclosure and privileged maintenance from harness automation.
- **8** Offer scoped query and efficiency reads without giving the harness captured
  prompts or authority to make changes.
- **9** Remediation remains separate work requiring a recorded change and comparable
  before-and-after evidence beyond a review disposition.
- **10** Audit sensitive MCP activity by actor and action without retaining arguments
  and apply stricter limits to plans and writes.

### ADR-0282

A prefix break within a session need not start a new thread. Advance labeling when a
turn finishes.
[Threads without bodies](observation-and-storage.md#threads-without-bodies)

### ADR-0283

Project eligible requests into a bounded, transient handoff for deferred judges.
Exclude private traffic and recheck on read. This revises [ADR-0082](#adr-0082),
[ADR-0089](#adr-0089) and [ADR-0092](#adr-0092).
[Projections and judgments](intelligence-and-privacy.md#projections-and-judgments)

### ADR-0284

A judge can generate missing capability cards. Keep their provenance distinct from
supplied descriptions.
[Judgment under uncertainty](routing-and-capacity.md#judgment-under-uncertainty)

### ADR-0285

Read nested calls inside supported code-mode programs without executing the program.
Distinguish definitions from actual use.
[Tool evidence and lineage](observation-and-storage.md#tool-evidence-and-lineage)

### ADR-0286

Correlate optional Codex telemetry with nested calls to establish outcomes beyond
what the wire request shows.
[Tool evidence and lineage](observation-and-storage.md#tool-evidence-and-lineage)

### ADR-0287

Task labels can be judged, carried for a bounded interval or obtained through an
explicitly enabled first-request judgment.
[Judgment under uncertainty](routing-and-capacity.md#judgment-under-uncertainty)

### ADR-0288

A read-only flow explains profile execution. Editing remains with the typed
configuration controls.
[Provider and routing editors](configuration-and-experience.md#provider-and-routing-editors)

- **1** List and flow views share one profile draft and one review and save path.
- **2** Build the graph from the server’s draft with the route-only layout introduced
  by decision 8.
- **3** The canvas allows arrangement under decision 9 while the profile editor
  retains control of changes to routing.
- **4** Pin the graph component and integrate its styles and interaction states with
  the dashboard design system.
- **5** Allow only routing operations supported by the gateway and exclude arbitrary
  wiring or conditional paths.
- **6** Task lane controls stage checked editor actions with keyboard alternatives
  and refuse cross-lane drag operations.
- **7** Show seven days of aggregate saved-profile activity separately from draft
  replay and distinguish missing data from a measured zero.
- **8** Draw the actual routing path on the canvas and present policy settings
  alongside it.
- **9** Moving a node changes its visual position only and cannot change which route
  a request takes.

### ADR-0289

Attribute skills, workflows and agent types to invocation evidence. Keep proposed
digest work separate from recorded calls.
[Tool evidence and lineage](observation-and-storage.md#tool-evidence-and-lineage)

- **1** Read invocation names from blocks in memory and retain them with identity
  even when bodies are discarded.
- **2** Recognize explicit skill, workflow and agent-type calls and qualifying skill
  file reads without treating searches or edits as activations.
- **3** Keep command and skill-body markers in user text distinct from actual tool
  invocations.
- **4** Derive an agent’s type and confidence through its current spawning call.
- **5** Expose bounded invocation names like tool names and keep arguments and
  instruction text subject to content disclosure.
- **6** Attribute later calls to the latest same-turn activation or a supported spawn
  link with bounded confidence and leave unsupported calls unattributed.
- **7** The shared turn digest for stored and ephemeral invocation evidence remains
  planned. See the roadmap for its completion criteria.

### ADR-0290

Device reports establish facts about resources. The contract alone cannot enroll a
device, grant placement authority or authorize project traffic.
[Local capacity and custody](routing-and-capacity.md#local-capacity-and-custody)

### ADR-0291

Core owns reusable tenant enforcement. Full shared application admission remains
closed. This supersedes the division of ownership in [ADR-0148](#adr-0148) and
qualifies [ADR-0045](#adr-0045).
[One organization per installation](core-and-authority.md#one-organization-per-installation)

### ADR-0292

Bundle PostgreSQL 19. Keep external PostgreSQL 18 support distinct from restoring an
old volume during rollback. This replaces the bundled major in [ADR-0147](#adr-0147).
[Upgrades and recovery](operations-and-reliability.md#upgrades-and-recovery)

### ADR-0293

Relay embeddings through a dedicated passthrough ingress outside conversation
threading and labeling.
[Discovery and protocol boundaries](gateway-and-protocols.md#discovery-and-protocol-boundaries)

### ADR-0294

Native Gemini ingress supports API-key authentication. Transport compatibility does
not imply other credential types.
[Discovery and protocol boundaries](gateway-and-protocols.md#discovery-and-protocol-boundaries)

### ADR-0295

Record the model a provider reports serving separately from requested and routed
identity. Preserve unknowns on older rows.
[Authority for usage](usage-and-accounting.md#authority-for-usage)

### ADR-0296

Keep provider-declared MCP origin, transport and authentication mode even without
body capture. Never infer a successful tool invocation.
[Tool evidence and lineage](observation-and-storage.md#tool-evidence-and-lineage)

### ADR-0297

Separate operator declarations in the bill of materials from components observed in
traffic.
[Tool evidence and lineage](observation-and-storage.md#tool-evidence-and-lineage)

### ADR-0298

Compare tool and skill definitions using versioned hashes where definitions were
available.
[Tool evidence and lineage](observation-and-storage.md#tool-evidence-and-lineage)

### ADR-0299

Identify a work project by repository and keep inferred topics separate from both
that identity and access grants.
[Identity and attribution](core-and-authority.md#identity-and-attribution)

### ADR-0300

Apply the operator’s recorded policy only to undeclared local and subscription
prices. Declared rates take precedence.
[Subscription and local costs](usage-and-accounting.md#subscription-and-local-costs)

### ADR-0301

Leaders can open detail pages inside their authorized scope. Content still requires
separate disclosure. This extends [ADR-0215](#adr-0215).
[Current grants and disclosure](core-and-authority.md#current-grants-and-disclosure)

### ADR-0302

A spent model-route budget returns 429 with retry suppression and reset information.
Mixed post-admission authorization checks can still return 403. This amends
[ADR-0018](#adr-0018) and [ADR-0134](#adr-0134).
[Admission and refusals](gateway-and-protocols.md#admission-and-refusals)

### ADR-0303

Keep route price approvals and historical verification. Decline new savings-share
agreements, statements and adjustments. This limits the approval workflow in
[ADR-0132](#adr-0132).
[Financial history](usage-and-accounting.md#financial-history)

### ADR-0304

Refuse a request that continues stored Responses state another project created
through a shared credential. Ownership is a bounded in-memory record on each
node, rebuilt from the ledger; an unknown id passes. This applies
[ADR-0004](#adr-0004) to an ownership check.
[Stored state behind a shared credential](gateway-and-protocols.md#stored-state-behind-a-shared-credential)

### ADR-0305

Detect efficiency findings for the organization. Permissions decide only what each
reader sees.
[Who detection works for](intelligence-and-privacy.md#who-detection-works-for)

**Problem.** A scan ran with the grants of the person who enabled it and stopped when
they left. It also obeyed the display settings, so a minimum group size above one
stopped detection and hid people's findings about their own work from them.

- **1** Detection asks whether Ixway may analyze a project: the organization's
  `efficiency.detection` setting, the project's own choice, and privacy mode. It
  ignores personal grants, `insights.*` and `query.enabled`. This reverses the
  borrowed authority in [ADR-0202](#adr-0202) and moves the disclosure checks of
  [ADR-0201](#adr-0201) to reading.
- **2** Detection acts under an identity that labels audit entries and holds no
  access. It stays inside one installation's organization, reads metadata only and
  writes no row a reader can open without their own check.
- **3** People always see findings on their own personal keys. Other people's need
  aggregate and people access, individual insight and a floor of one. Findings on
  shared keys name nobody and show to organization-wide readers. This settles the
  self-view [ADR-0066](#adr-0066) left open.
- **4** Organization roll-ups show to organization-wide readers only, as banded
  counts over at least `max(5, insights.min_group_size)` people, in steps of five,
  and a quarter of those active on the harness, while at least three active people
  are unaffected. Only analyzed projects count. New work moves them once a day.
  They carry no names, totals or mention of
  what was withheld. This is the policy [ADR-0203](#adr-0203) required first.
- **5** A prompt about the person's own work needs no aggregate-export permission.
  Every other populated prompt still does, amending [ADR-0205](#adr-0205). Both are
  audited, under different actions.
- **6** Turning detection off hides results at once and deletes them. Keys and
  projects in privacy mode are never analyzed, extending [ADR-0280](#adr-0280).
- **7** New installations detect in every active project. An installation that
  upgrades keeps the projects it was still scanning until an owner widens it.
- **8** Recurring scans start only where requests changed. The nightly pass rereads
  from the earliest request processed late, not the whole retained window.

**Rejected.** Keeping a person as custodian ties the organization's results to one
account and copies that person's disclosure rules into storage. Filtering at
detection time makes a later policy change miss or expose what was already stored.
A fixed service account would need standing read access to everything.

**Consequences.** Findings about a person can exist before anybody may read them, so
every read surface must pass through one custody filter and be tested against it. The
owner's switch, not a missing grant, is what stops analysis. Consent for fingerprints
([ADR-0193](#adr-0193)) and labeling ([ADR-0279](#adr-0279)) is unchanged.
