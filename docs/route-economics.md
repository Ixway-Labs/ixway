# Route economics and typed inference

Ixway can answer what a pending request through **this key** may cost, constrain
its dispatch to that answer, and return a key-owned settlement receipt.
Calculated USD amounts are decimal strings; embedded upstream pricing graphs
retain LLMDB's numeric rate representation. Missing economics remain unknown,
including a missing cache rate; they never mean free inference.

## Operator setup

Open **Settings → Model Pricing → Prices** (`/configure/pricing?tab=prices`), the
**Route prices** section. The saved list contains operator
declarations; an empty list does not mean the LLMDB catalog has no pricing.
Select the exact route to see its catalog pricing before importing anything.
Catalog rules are review material, not an activated price for your account.
The **Route inspector** section of **Gateway → Routing → Activity** shows how each route prices once a route price exists,
including the profile routes a route price leaves expecting one.

Use **Load the catalogue's proposal** to load the complete supported document.
If the source field is empty, the first catalog source reference fills it; an
explicit operator reference is preserved. Confirm the effective UTC date,
coverage and billing context in the complete document, then stage it. Staging
writes nothing: the page's review bar saves it. Changing routes clears the
previous route's draft to avoid assigning its prices to another model.

For manual declarations, record the published price list/contract reference and
effective UTC date, and enter input/output/cache rates. Optional threshold rates reprice the whole request
when **total prompt tokens, including cache**, cross the threshold. A new
route price has no coverage: choose **Tokens only** unless you have verified that all
applicable charges are represented, in which case choose **Whole request**. Advanced JSON supports cache write TTLs, marginal input bands,
service/region conditions, effective end and declared provider limits.

“Load the catalogue's proposal” preserves supported conditions and loads an
editable proposal; saving is a separate action. Source annotations, a document revision
and the adapter version are retained in `catalog`. Its `sources_checked_at`
records source verification, not price effectiveness. `mode` is descriptive;
`applies_when` / `excludes_when` establish applicability. Integer `<` / `>=`
whole-request thresholds convert exactly to the supported `<=` / `>` form.
Simple documents use Ixway's decimal evaluator. Richer USD documents retain the
complete upstream component graph for the pinned ReqLLM evaluator, including
modifiers, derived rates, cache durations and billing-period conditions. Unknown
rules, missing threshold charge scope and non-USD prices still refuse import.
`source` may reference a public publication or private contract identifier.
Keep secrets out of that field. Import does not activate or verify a route price.

### Review and refresh legacy catalog prices

The [provider pricing guide](configure/pricing.md#refreshing-provider-pricing)
lists the token, cache-duration and web-search rates the table can seed for a
standard request. Preview shows which conditions and fees the rows omit and
which models require a reviewed route price.

Use **Settings → Model Pricing → Prices → Refresh provider pricing → Dry run** to inspect
planned inserts/closes and refused models inside the serving application. The
normal operation applies them and refreshes the local price projection; other
nodes converge via broadcast or their existing periodic sweep. Deploying this
code alone does not reseed stored prices.

The equivalent CLI is `mix ixway.pricing.seed --dry-run`, followed by
`mix ixway.pricing.seed` to apply. Avoid starting a second development Mix VM
beside a live server; use the operator operation or its in-process
`Ixway.Pricing.Seeder.run(dry_run: true)` API. These are control-plane actions.
A preview reserves nothing and must be repeated if the configuration changes.

Changing a document changes its content-hash revision and invalidates outstanding
quotes. Existing receipts retain the captured document. Route identities use the JSON encoding of `[backend, model]` internally, so
slashes in either identifier cannot collide. Settings edits are
transactional/audited and propagated by the existing Settings projection.

### Shared pricing evaluator

`mix.lock` records ReqLLM's source revision and LLMDB's Hex version and
checksum. `Ixway.Economics.SharedPricing.version/0` records the evaluator pair
with pricing results, including the exact commit when ReqLLM is installed
from Git. Dependency updates keep that identity and the compatibility tests aligned.

`Ixway.Economics.SharedPricing` isolates the call to `ReqLLM.Billing.calculate(usage, model, context)`.
That upstream module remains internal, so changing its pin requires compatibility
checks and a pricing-version change. It evaluates the reviewed graph captured at
dispatch, without inference or a lookup of the latest catalog. Quotes, soft-budget
estimates and settlement call the same adapter. Existing simple route prices keep
Ixway's decimal evaluator and their separately validated bound support.

A shared proposal has `evaluator: "req_llm"`, the complete `upstream_pricing`
document, retained `pricing_metadata`, and a `pricing_context` object for
operator-confirmed route/account facts. For example, a reviewed OpenAI Responses
route may require:

```json
"pricing_context": {
  "api": "responses",
  "service_tier": "default",
  "regional_processing": false
}
```

Confirm these values against the actual endpoint and account before saving.
They are not defaults: missing context stays unknown. Requested `auto` cannot
establish a billed tier; a local clock cannot establish a provider billing
period. A batch pricing context cannot price an interactive dispatch. Eligibility
notes in `pricing_metadata` remain review obligations, not proof that an account
qualifies. Tool/media requests and unconfirmed nonstandard modes still lack
request-level coverage. Non-USD catalogs cannot enter USD ledger fields.

The calculator selects whole-request thresholds using prompt tokens including
cache, evaluates derived rates before modifiers, and prices mixed cache writes
by their reported duration. Translation retains usage completeness, input/cache
semantics, reasoning flags and available tool/image/storage meters. Some pinned
ReqLLM decoders still pad absent counters with zero before normalization; those
ambiguous translated zero counts remain incomplete. Positive, complete translated
usage and Ixway's existing raw passthrough usage can both reach shared settlement.
An unfinished translated stream cannot claim complete usage.

ReqLLM rounds **each component to six USD decimal places**. Ixway stores those
rounded amounts as Decimal lines and their sum as the calculated total. Receipts
retain component quantities/rates, context, route price revision, evaluator version
and rounding policy. This is a route price calculation, not provider invoice
reconciliation. Do not compare it to an unrounded legacy total as if the two
rounding policies were identical.

Shared-evaluator route prices provide estimates but **no guaranteed dollar bound**. A quote
with a hard dollar cap is refused before dispatch when this is its only pricing
basis. The [roadmap](roadmap.md#routing-providers-and-economic-evidence) tracks remaining provider
qualification, complete billed-mode evidence, richer guarantees and the public
upstream evaluator seam. No stored route price or legacy catalog row is changed by
the dependency upgrade itself; use the review and refresh workflows above.

### Conditional document example

This is an **illustrative schema example**, not a provider's current price list:

```json
{
  "currency": "USD",
  "source": "contract/model-v1/2026-09",
  "effective_from": "2026-09-01T00:00:00Z",
  "effective_to": "2026-10-01T00:00:00Z",
  "coverage": "tokens",
  "components": [
    {"id":"input-short","meter":"input","rate":"2","per":1000000,"charge_scope":"full_request","when":{"input_tokens_lte":200000,"service_tier":"standard","api":"interactive"}},
    {"id":"input-long","meter":"input","rate":"4","per":1000000,"charge_scope":"full_request","when":{"input_tokens_gt":200000,"service_tier":"standard","api":"interactive"}},
    {"id":"output-short","meter":"output","rate":"10","per":1000000,"charge_scope":"full_request","when":{"input_tokens_lte":200000}},
    {"id":"output-long","meter":"output","rate":"15","per":1000000,"charge_scope":"full_request","when":{"input_tokens_gt":200000}},
    {"id":"read","meter":"cache_read","rate":"0.2","per":1000000,"charge_scope":"full_request"}
  ]
}
```

Meters: `input`, `output`, `cache_read`, `cache_write`, `cache_write_5m`,
`cache_write_1h`. `input` is uncached input. Conditions can use
`input_tokens_gt`, `input_tokens_lte`, `service_tier`, `api`, and `region`.
`charge_scope: "marginal"` supports contiguous, nonoverlapping input bands;
unknown allocation across cache tiers declines pricing. Overlapping applicable
components cannot price a request. `per` is a positive token denominator.
Decimal rates and API amounts accept exponents from -18 through 18.

Waste and compression estimates weight each visible message meter by its
recorded tokens and charges across marginal bands and message sampling
iterations. Compaction iterations stay on the receipt. When the message
iterations cannot explain the top-level cache counts, the reports withhold
the input estimate. Re-deriving eligible pre-v11 requests refreshes stored
waste estimates from their original charge lines.

A dollar bound additionally requires `coverage: "request"` and
`bounds: {"input_tokens": N, "output_tokens": M, "source": "enforced limits reference"}`.
These must be verified provider limits, not observed averages or token estimates.
Every possible input threshold/cache outcome must have a rate. Media,
provider tools, multiple completions (`n` or `best_of` greater than one), unknown
service modes and unsupported requests have no bound.
The first release quotes standard interactive text and typed System One calls;
native-batch, subscription and on-premises amounts retain their existing bases.
Requested `auto`, Flex, Priority or Fast processing does not establish the mode
actually billed. Such requests have no known total or bound until that evidence
survives both egress paths. Missing condition context cannot select a base rate
while another potentially applicable component remains unresolved.
Client-passthrough credentials have unknown route prices because a quote does
not establish that external account's negotiated prices.

## 1. Quote before dispatch

Use the same virtual key as inference (`x-ixway-key`, `x-api-key` or Bearer).

```http
POST /v1/ixway/quotes
Content-Type: application/json
X-Ixway-Key: <virtual-key>

{
  "dialect": "openai_chat",
  "scope": "fixed_target",
  "headers": {"x-ixway-session-id": "session-123"},
  "request": {
    "model": "ixway/balanced",
    "messages": [{"role":"user","content":"Summarize this text."}],
    "max_tokens": 300
  }
}
```

`data` contains `schema_version`, `quote_id`, `token`, `expires_at`,
`route_version`, `pricing_version`, `scope`, `routes`, `terms` and `cost`. Each
route contains its exact backend/model, route price (including source/effective interval/revision),
estimate and bound when available. `cost.kind` is `upper_bound`, `estimate` or
`unknown`; `amount` is null for unknown. Estimates use request bytes divided by
four plus the supplied output limit. They are not token measurements.

Supported dialects: `openai_chat`, `anthropic`, `responses`, `system_one`.
`fixed_target` disables fallback beyond its one target. `bounded_targets`
permits only the returned candidates; its bound includes **all permitted
attempts**, not just the most expensive successful attempt. Paid inline routing
and blocking classification currently refuse preflight rather than bill silently.
Quotes do not create/touch session pins or make inference calls.

Send the returned token on the **identical parsed request**, same dialect and
routing headers, using `x-ixway-quote`. JSON whitespace/key order can differ.
Quoted dispatch refuses query parameters. Tickets also bind the pricing evaluator
version; an older or missing `pricing_version` requires a new quote, even when
configuration is unchanged. The maximum lifetime is thirty seconds, shortened by
route price expiry. A changed route/configuration/key scope, incompatible
session pin, expiry or tampering produces 409 before upstream dispatch. Requote;
do not silently remove the quote to bypass a dollar gate. Tickets can be reused
until expiry: every dispatched request can bill independently.

To enforce a per-request ceiling, send `x-ixway-max-cost-usd: 0.05` with the quote.
The server requires a sufficient `upper_bound`; an estimate or unknown fails
closed. Optionally pass `max_cost_usd` in preflight to test the same condition.
This reserves neither funds nor capacity. It is distinct from the existing soft
key budget and does not implement a shared, atomic account balance.

## 2. Reconcile after dispatch

Successful dispatch discloses these headers before the response body/SSE:

- `x-ixway-request-id`: canonical ledger identity.
- `x-ixway-receipt-url`: `/v1/ixway/requests/{id}`.
- `x-ixway-receipt-token`: same-key proof for a pending receipt lookup.

GET the receipt with the originating key. `data.state: "settled"` means the
observation row exists; it **does not mean the price is known**. Inspect
`usage_complete`, `usage`, actual `route`, `quote`, and `cost.state`.
The line items, route price revision, source and cost basis explain the amount. `invoice_verified` is false: this is
provider-reported usage priced against the applicable route price, not a settled
provider invoice. Local/subscription cost bases must not be mistaken for a
provider charge.

`cost.state` is `known`, `estimated`, `unknown` or `partial`. `estimated`
(basis `estimated_api_equivalent`, ADR-0300) is the pricing policy's
API-catalogue estimate, never an invoice. `partial` (basis
`catalog_partial`, ADR-0277) means settlement could price only part of the request. For example, a Chat
Completions request can enable web search without reporting a count. Its `amount`
is the floor its tokens and metered fees came to, `coverage` is
`tokens_and_metered_fees`, `reason` is `fee_unmetered` and
`details.unmetered` names the fees. It is at least that much, never a total.
A request in a billed mode the catalogue rows do not price (US-only
inference, a priority or flex tier, fast mode) is `unknown` with basis
`catalog_mode_unpriced` and the mode as its `reason`, for example
`inference_geo_us_unpriced`.

For a settled subscription request, `data.api_equivalent` gives a separate,
illustrative comparison at the **currently installed API catalog token rates**.
`state: "estimated"` carries a USD decimal-string `amount`; `state: "unknown"`
carries `amount: null` and a `reason`. `basis` is always
`api_catalog_token_equivalent` and `billed` is always `false`. The object names
its `reference_provider` and `reference_source` when available and lists the
subscription fee and possible API tool/storage charges under `excludes`.
Incomplete or interrupted usage, missing catalog rates, and uncertain earlier
attempts cannot produce a request-level amount. The number can change after an
API catalog update because it is recomputed on receipt read. It is not the
subscription charge, a budget debit or a saving.

For example, a client receiving `x-ixway-receipt-url` can fetch it with the
originating key and display the comparison separately from `data.cost`:

```json
{
  "cost": {"state": "unknown", "amount": null, "basis": "subscription_unallocated"},
  "api_equivalent": {
    "state": "estimated",
    "amount": "0.01338",
    "currency": "USD",
    "basis": "api_catalog_token_equivalent",
    "billed": false,
    "reference_provider": "openai",
    "reference_source": "llm_db <version> openai/<model> <rate-digest>",
    "reason": null,
    "excludes": ["subscription_fee", "api_tool_fees", "api_storage_fees"]
  }
}
```

The Lemieux Ixway adapter uses this same-key lookup for its optional subscription comparison notice.

If an earlier fallback attempt may have billed without complete usage, total
cost is unknown and coverage is `final_attempt_only`. Interrupted or incomplete
usage is explicitly unknown. Do not sum partial lines into a request total.

If persistence is pending, include the returned `x-ixway-receipt-token`.
The same-key lookup returns **202**, `pending_or_unavailable`, and `Retry-After: 1`.
The token lasts up to one day. A missing/unowned request without valid proof is
404. Asynchronous persistence failure/retention may also leave a receipt
unavailable; clients must bound polling and retain unknown accounting.

## 3. Public System One API

In **Gateway → Routing → Judges → Public System One API access**, enable the
API and select authorized virtual keys. The profile must be enabled with a
pinned model. Discovery returns only that key's authorized models:

```http
GET /v1/ixway/system-one/models
X-Ixway-Key: <virtual-key>
```

A model includes its protocol, endpoint, question types, residency, request
limits, profile revision and applicable route price. If multiple authorized profiles
claim the same model, it is hidden/refused until the operator resolves the
ambiguity. Discovery is configuration, not proof of upstream entitlement.

```http
POST /v1/systemone
Content-Type: application/json
X-Ixway-Key: <virtual-key>

{
  "model": "jev-1.13.0",
  "state": "The proposed summary preserves all outstanding tasks.",
  "questions": {
    "preserves_tasks": {"type":"noul","instructions":"Does the state explicitly say outstanding tasks are preserved?"}
  }
}
```

The unary response has `model`, `answers`, `usage`. Noul, Choice and Score are
semantically validated; distributions and Score legends survive unchanged.
There is no streaming, automatic retry or model fallback. State and questions
are sent only to the selected provider. Raw state and answer bodies are never
captured; usage, timing, attribution and economics are settled under the caller's
key. These calls neither become internal routing evidence nor incur a background
campaign allocation. Configure a route price for `system_one:<profile>/<model>` to
publish their economics; internal judge rate fields do not establish public
request coverage. Missing usage remains unknown, not zero.

Public calls use key rate limits/soft budgets, the node overload valve, and
per-node profile concurrency/rate limits. Background campaign reservation and
daily-spend controls govern background work separately. Metrics
`ixway_system_one_api_seconds{stage="total"|"provider"}` report public latency;
provider time is included in total. Deferred `ixway_system_one_stage_seconds`
remains a separate measurement.

The provider-neutral HTTP contract belongs to Ixway. The currently pinned SDK
is an internal adapter; clients do not need an Elixir SDK dependency.

## 4. Optional compaction advice

POST `/v1/ixway/compaction-advice` with a valid `quote` token, `input_tokens`,
`after_input_tokens`, `expected_output_tokens`, `summary_cost_usd`, optional
`decision_cost_usd` and `minimum_savings_usd`. Counts and costs are caller estimates.
The answer is `compact_now`, `keep` or `unknown`, carries the quote's scope/expiry,
and assumes **uncached** input and one subsequent turn. For multiple targets it
compares the cheapest before-case with the most expensive after-case. Summary
and decision costs are subtracted. Quality remains unevaluated; do not use this
answer as a guarantee of savings in a warm-cache session. Clients may separately
ask the typed API about logical context. Ixway never executes compaction.

## Lemieux adapter handoff

1. Discover these features at `/.well-known/ixway`; load the versioned
   `/conformance/v1/economics-contract.json` and OpenAPI as needed.
2. Construct the final outgoing payload and routing headers, then quote it with
   the same key and dialect. Validate currency, cost kind, scope and expiry.
3. For a dollar gate, accept only a sufficient upper bound; keep estimate/unknown
   explicit. Forward the quote and optional cap headers on actual dispatch.
4. Preserve the three receipt headers from nonstream/stream transport. Reconcile
   only through the configured Ixway origin, with bounded same-key polling.
5. Account for incomplete/unknown costs and ambiguous transport outcomes. Never
   automatically retry a billable typed call or strip a stale quote to make it pass.
6. Make/execute any compaction decision in Lemieux; requote the changed request.

Ixway's Python, TypeScript and Elixir clients provide explicit helpers for these
operations.

## Financial authority and hosted pricing

[ADR-0132](adr/architecture-decisions.md#adr-0132) separates
operational estimates from approved financial documents. Self-hosted deployments
retain direct route price editing by default. A deployment that resells
inference to its own customers can opt into hosted billing mode, an optional
seam that is off unless configured. It locks direct price edits and makes route
prices reviewed proposals:

```sh
export IXWAY_BILLING_MODE=hosted
export IXWAY_BILLING_GRANTS='{"PROJECT_UUID":{"user:CUSTOMER_USER_UUID":["view","propose","customer_approve"],"user:PLATFORM_USER_UUID":["view","propose","platform_approve","activate","retire"]}}'
```

Replace the IDs with existing project/user IDs. Grants are deployment configuration,
not an editable setting. Restart every node with consistent configuration. Hosted
mode without grants denies financial commands. This is financial authorization;
it does not establish general tenant isolation or dashboard access control.

1. In **Settings → Model Pricing → Prices**, review the route's catalog conditions and
   stage a route price; saving the review submits it as a proposal for the project
   financial scope. Hosted mode cannot save
   a route price directly. Complete request coverage requires explicit confirmation.
2. Open **Price approvals** (`/billing`, linked from Model Pricing in hosted
   mode or when the installation holds any financial document). Inspect the
   complete document and revision. Customer and platform approvers must be distinct
   in hosted mode. Activation needs both approvals. Generic admin status is not a
   financial grant. A self-hosted owner may perform both approvals.
   Moving to hosted mode requires new proposals and hosted approvals for existing
   self-hosted documents; old approval events never gain hosted authority.

Financial projections converge via PubSub and a 30-second sweep. A node's snapshot
expires after 90 seconds without refresh. Requests then have unavailable approved
pricing; proxy availability does not depend on a database read. Already captured
requests retain their original documents. Both shared clusters and dedicated
installations use the same mechanism.

### Savings agreements and statements from earlier releases

Earlier releases could also record savings-share agreements, quarterly
statements and statement adjustments.
[ADR-0303](adr/architecture-decisions.md#adr-0303) retired those three kinds:
no new one can be proposed, approved or activated, and the request is refused
with `retired_document_kind`. Their tables are unchanged. A document an earlier
release recorded stays readable on **Price approvals** and through the API
below, and can be retired. An active agreement keeps pricing the requests it
covers, and those requests still capture it.

An active statement stays verifiable. Its detail response re-runs the quarter
against the agreement and reports `reconciliation_status`: `current`, or
`requires_adjustment` when a later ledger row, pruned history or a pricing
version change no longer reproduces the frozen report. The fee formula those
statements used is frozen so that they keep verifying:
`max(0, sum(customer baseline − actual) − sum(Ixway costs))` for the whole
quarter, multiplied by the agreement's share rate. The inner difference is
`net_savings_usd` and the floored figure `billable_savings_usd`.

### Financial review API

These endpoints use the existing admin bearer token. Its financial actor is
`service:admin_api`; grant only its required actions under the project ID. Body
fields cannot impersonate a user. Customer gateway keys and public typed inference
credentials cannot use these commands.

| Method and path | Body / result |
| --- | --- |
| `GET /api/admin/billing/:scope_id` | Last 200 document summaries with complete immutable bodies and states |
| `POST /api/admin/billing/:scope_id` | `{ "kind": "tariff", "body": {...} }`; proposed document. Any other kind is refused |
| `GET /api/admin/billing/:scope_id/:id` | Document, approval events and current reconciliation status for active statements |
| `POST /api/admin/billing/:scope_id/:id/transition` | `{ "action": "customer_approve\|platform_approve\|activate\|retire", "revision": "..." }`; a retired kind takes only `retire` |
| `POST /api/admin/billing/:scope_id/preview` | `agreement_id`, `from`, `to` and `evidence` of an existing agreement's quarter; reasons, priced subtotals and eligibility |

A route price proposal (`kind: "tariff"`) body is `{ "route": {"backend": "...", "model": "..."},
"tariff": { ...complete route price... } }`.

`Savings.statement/3` and `/savings` are provisional diagnostics, not
financial documents. They subtract Ixway's own use before the zero floor:

| Figure | Savings field / CSV item | Definition |
| --- | --- | --- |
| **Saved** | `gross_saving_usd` / `saved_vs_baseline_usd` | Customer baseline cost minus spend. May be negative |
| **Saved, net of gateway use** | `net_saving_usd` / `saved_net_of_gateway_use_usd` | Saved minus the cost of Ixway's own requests. Not floored |
| **Saved, after the zero floor** | `billable_saving_usd` / `saved_after_zero_floor_usd` | `max(0, net)` |

Ixway's own requests are the self-traffic classes. `/savings` sums the prices
each request recorded, over customer requests priced on both sides, in any
window and filter, and leaves unpriced rows out while counting them. An
unpriced Ixway request makes the net and floored figures unknown. The
`share_rate`, `estimated_share_usd` and `share_usd` fields of
`Savings.statement/3` are retired: they are always null in this release and
will be removed in a later one. Public request receipts expose
`savings_billing.state: "provisional"` and the captured agreement ID when an
earlier release's agreement priced the request. A calculated request charge is
still not a reconciled provider invoice.

## Anthropic compaction usage

For Messages responses reporting `usage.iterations`, token-table pricing sums
all message and compaction sampling iterations, including cache-read and each
cache-write lifetime, at the request's effective-dated rates. It does not add
main-message usage again. Stored top-level `usage` and verbatim `usage_json`
remain available; cost lines carry the iteration index and type. Interrupted or
malformed iteration evidence has no complete total. Conditional tariffs remain
UNPRICED until their per-iteration context tiers and request-fee allocation are
qualified; multiplying an entire request tariff by the iteration count is unsafe.
This applies to both custom component tariffs and catalog-backed conditional
tariffs, including message-only beta responses that carry an iteration list.
Pricing version 5 also refuses incomplete billing evidence in custom tariffs;
ordinary responses without sampling evidence keep their existing pricing.
Requests declaring context management also receive no complete custom-tariff
estimate or single-iteration cost bound. A response paused after compaction can
report zero top-level input/output tokens and still carry billable iteration
and cache charges.
Malformed nested counters and cache usage exceeding the entire iteration
breakdown also leave the total unknown; reported cache charges cannot disappear.
Nullable cache/output detail objects retain their provider-defined meaning;
null optional details do not invalidate authoritative token totals.
See [Anthropic's usage contract](https://platform.claude.com/docs/en/build-with-claude/compaction-threshold#understanding-usage).

Before considering historical corrections, inventory affected rows with an
operator-authorized read-only query (the aggregate contains no captured content):

```sql
SELECT unpriced, cost_basis, count(*) AS requests
FROM gateway_requests
WHERE usage_json ? 'iterations'
  AND NOT (coalesce(usage, '{}'::jsonb) ? 'billing_iterations')
GROUP BY unpriced, cost_basis;
```

This includes compaction-beta responses with only a message iteration; inspect
coverage before deciding which requests need correction. Re-derivation does not
rewrite immutable ledger money; refreshing or reseeding prices does not repair
those historical charges. Any correction needs a separately reviewed accounting
reconciliation that retains original rows and receipts. This change performs no
historical mutation; never silently reprice rows or replace missing charges with
zero.
