# Pricing

Pricing decides what each request cost and what it would have cost without
ixway. Both numbers are computed once, when the request settles, from the
usage the provider reported and the prices in force when the request was made.
Neither is recomputed later. A request no rule can price is recorded as
unpriced, never as $0. A local request with no token rate, and a request
served under a subscription, cost what the
[pricing policy](#undeclared-prices) you choose says: unpriced, $0.00, or an
estimate at the API catalogue rate.

Settings › Model Pricing has two tabs. **Prices** holds the provider
catalogue, price feeds, route prices (formerly route tariffs) and overrides.
**Baseline** declares the
savings baseline. How each route is priced, and where each rate came from,
is read on **Gateway › Routing › Activity**. On Prices, each section lists what is in force; its
**Add** button or a click on a row opens the form in a dialog, and a row's ⋯
menu holds the rest (**Remove feed**, an override's **View requests**). Every change on these tabs is
staged and saved from the page's review bar. Hardware costs and subscription fees are declared on the
backend: see [providers and models](providers-and-models.md). Where pricing
sits among a request's other steps is on the
[request path](a-requests-path.md) page.

## How a request is priced {: #how-a-request-is-priced}
<!-- doc: summary="The cost basis a settled request uses, in the order settlement checks them: hardware, subscription, route price, then the price table." keys="" keywords="cost basis precedence order settlement price table subscription hardware route price tariff how priced" access="configure_pricing" -->

Settlement picks one cost basis per request. It checks them in this order and
uses the first that applies. The Route inspector reads the same choice
(`Ixway.Pricing.Basis.choose/1`), so it shows the basis settlement would use.

1. **Recorded hardware allocation.** A request whose attempt recorded local
   resource evidence on a backend that declares hardware facts is priced only
   when that evidence proves a serialized allocation on one resource. A shared
   resource group, more than one request in flight, or a budget edited since
   dispatch leaves it unpriced, with the reason in its breakdown.
2. **Judge.** A judge request is priced at the judge's declared rates.
3. **Subscription.** A request served under a subscription, such as a managed
   Codex account, costs what the subscription
   [pricing policy](#undeclared-prices) says. By default it is unpriced: the
   fee is not split across requests, and the basis is
   `subscription_unallocated`.
   A `client_passthrough` backend counts too when the sender's own sign-in is
   a plan: any request to ChatGPT's Codex endpoint, and a Claude request that
   forwards a subscription OAuth token rather than an API key. Quota and
   admission are unchanged.
4. **Route price.** When any candidate route in the request's routing profile
   had a route price, route prices were captured at dispatch, and the request
   is priced from the captured route price for the route that served it. See
   [route prices](#route-tariffs).
5. **Native batch.** A provider batch submission is priced from the price
   table, times the declared batch price multiplier.
6. **Hardware.** A backend that declares hardware facts is priced from them,
   as an amortized share of capital and idle power at the utilization ixway
   observed (provenance `amortized`). Without enough utilization history the
   request is unpriced.
7. **Price table.** Everything else is priced from the price table.

Self-hosted inference is priced at the input and output rates per million
tokens you declare for the backend in **Settings › Model Pricing**; include
electricity and hardware depreciation in them to count those. A local meter
with no declared rate costs what the local
[pricing policy](#undeclared-prices) says, $0.00 by default. Complete provider
usage is still required for a request total. Historical requests keep their
recorded prices.

### The price table {: #price-table}

The price table holds effective-dated rows: a model pattern, a usage type, a
rate per million tokens, a provenance and, optionally, a backend.
The usage types are `input` (uncached), `output`, `cache_read`,
`cache_write`, `cache_write_5m` and `cache_write_1h`. A pattern is a model id,
or a prefix ending in `*`.

| Provenance | Written by |
|---|---|
| `catalog` | **Refresh provider pricing** (the llm_db catalogue), and price feeds |
| `override` | An operator, with a source reference |
| `negotiated` | An operator, with a contract reference |
| `amortized` | The hardware cost model |

For one model and usage type at the request's own timestamp,
`Ixway.Pricing.Table.resolve/4` keeps the rows in effect and picks by:

1. a row scoped to the serving backend, over an unscoped row;
2. an exact pattern, over a wildcard;
3. provenance: `negotiated`, then `override`, then `amortized`, then
   `catalog`;
4. the newest `effective_from`.

Scope is decided before provenance, so a catalogue row scoped to the serving
backend beats an unscoped override. To override a backend's catalogue rate,
scope the override to that backend.

## The Route inspector {: #route-inspector}
<!-- doc: summary="Pick a routing profile or a route to see how it is priced on each path, each rate's source, and its recent priced share." keys="" keywords="route inspector priced share rate source scope revision outranked unpriced split traffic" access="configure_pricing" -->

**Gateway › Routing › Activity** answers "which price does this route use, and
how much of its traffic was priced". A route is one model on one provider.
Nothing on it is edited; for a reader who may edit prices, each source links
to where it is. It shows rates, spend and savings, so it opens to readers of
organization spend and to holders of `configure_pricing`. Its old address,
Pricing › Route inspector, opens it.

- **Pick a routing profile or a route.** Pick a backend and one of its models. In
  profile mode the choices are limited to that profile’s targets. The selected
  route shows its pricing basis and priced share over 24 hours, 7 days or 30 days.
- **Pricing Paths** shows the basis on each path. A request that names the
  model carries economics only if its own route has a route price, while one routed
  through a profile carries them once any candidate has one, so the same route
  can price two ways. See [known limits](#tariff-limits).
- **Current Rates** lists each meter's rate, its source, its scope (this
  provider or any provider), its start, its row and where it is edited, and
  the rows it outranks.
- **Recent Traffic** splits the window by how each request settled: priced
  from the table or a route price, by the [pricing policy](#undeclared-prices)
  ($0.00 or an estimate, counted apart from **Priced**), or unpriced with its
  reason.
- **Savings Baseline** shows the baseline cost of the requests priced by a
  declared rate, their actual cost and the saving. The policy-costed and
  unpriced ones have a baseline cost and no saving, and are listed apart.

A standalone Ollama route with ordinary token billing reads **Local token
rates** when you declared its rates. Without them, it names the local
[pricing policy](#undeclared-prices)'s outcome: **$0.00 by policy**,
**estimated API spend** with the catalogue row it estimates from, or **no
rate**. The inspector shows any applicable custom rates alongside their
sources.

## Unpriced is never $0 {: #unpriced}
<!-- doc: summary="What makes a request unpriced, why it is never recorded as $0, and how totals count unpriced requests." keys="" keywords="unpriced zero free missing price null cost unknown ollama counterfactual coverage" access="configure_pricing" -->

A request is **unpriced** when any usage component with a positive token count
has no price in effect. A partial total is never recorded as a total: the cost
is null and the request is flagged. Incomplete usage, as from a cancelled
stream, is also unpriced. Its priceable components are kept as line items,
because the prompt was billed, but there is no request total.

A request is also unpriced when:

- its route expected a route price and none was captured (`tariff_missing`);
- its route price cannot cover the whole request (see
  [coverage](#tariff-coverage));
- it was served under a subscription and the subscription
  [pricing policy](#undeclared-prices) is **Unpriced** (`subscription_unallocated`);
- it ran locally with no declared token rate and the local pricing policy is
  **Unpriced** (`local_price_undeclared`), or **Estimated API spend** found no
  catalogue rate (reason `no_api_equivalent`);
- it ran on hardware without enough utilization history.

Unpriced requests are left out of cost totals and counted beside them. On the
query surface, every summed cost carries an `unpriced_<measure>` column that
counts them.

Don't clear an unpriced label with a guessed rate. Declare a reviewed override
or route price, or leave the request unpriced.

**The counterfactual is still recorded.** An unpriced request still records
what the baseline would have cost. Its saving is null, not the whole baseline
cost.

## Requests without a declared price {: #undeclared-prices}
<!-- doc: summary="Choose what a local request with no token rate, and a subscription request, cost: unpriced, $0.00 by policy, or an estimated API equivalent." keys="pricing.local_tokens pricing.subscription_requests" keywords="pricing policy local tokens free zero subscription unpriced api equivalent estimate estimated policy_zero estimated_api_equivalent ollama homelab" access="configure_pricing" -->

Two settings on **Settings › Model Pricing › Prices** decide what a request
with no declared price costs. Each is instance-wide, takes effect for requests
settled from then on, and is recorded in the settings history with who
changed it and when.

| Setting | Applies to | Default |
|---|---|---|
| **Local tokens without a rate** | A self-hosted request whose model has no declared token rate | $0.00 |
| **Subscription requests** | A request served under a subscription | Unpriced |

Each takes one of three values:

- **Unpriced.** The cost is unknown and counted beside totals (see
  [unpriced](#unpriced)). The basis names why: `local_price_undeclared` or
  `subscription_unallocated`.
- **$0.00.** The cost is $0.00 with provenance and basis `policy_zero`. It is
  your recorded choice, not a measured price.
- **Estimated API spend.** The cost is the served model's API catalogue rate
  for the request's usage, with provenance and basis
  `estimated_api_equivalent`. It is labelled estimated wherever cost shows,
  and receipts report its state as `estimated`, never as an invoice. A
  subscription compares against the API catalogue its connection names, as the
  API equivalent always has. A local model uses the price table's catalogue
  listing for its model id: one scoped to no provider, or provider listings
  that agree on the rate. With none, the request stays unpriced with the
  reason `no_api_equivalent`, never $0.

**Declared prices win for local tokens.** Overrides, negotiated rows, route
prices, hardware allocation, a judge's rates and a local backend's own rates
are chosen first; the local policy fills only a meter with no declared rate.
Under **$0.00**, a request with declared input and output rates but no cache
rate keeps its declared total and basis, and only the cache line is marked as
the policy's. Under **Estimated API spend**, the same request's cache line is
an estimate, so its whole total is labelled `estimated_api_equivalent`: a
total that includes an estimate is an estimate.

**Subscription requests always follow their policy.** A subscription is
recognised [before route prices and the price table](#how-a-request-is-priced),
because its fee is what was paid, so an override or catalogue row for the
model does not price it. To give subscription traffic a per-request cost,
choose $0.00 or Estimated API spend here.

**Where policy outcomes show.** A spend total that includes them says so
beside the amount: "incl. $X estimated, not billed" for an estimate, and how
many requests it counts at $0.00 by pricing policy. Spend (its tiles, tables
and budget panel), the Organization overview, People, the Gateway overview,
Waste, Recurring work and the AI bill of materials label them this way.
Requests from before the policy existed, priced at the old $0.00 local
default, count as $0.00 by policy too.

- **Savings** counts `policy_zero` and `estimated_api_equivalent` requests on
  their own coverage rows and records no saving for them: a $0.00 by policy
  would otherwise count the whole baseline as saved.
- **The Route inspector** counts them as "By pricing policy", apart from
  Priced, so its actual cost, baseline and saving describe the same requests.
- **Reconcile** leaves them out of Computed and counts them beside it.
- **Budgets:** an estimate counts toward key budgets, and the budget panel on
  Spend shows the estimated part.
- **Exports:** the Spend CSV has `declared_usd`, `estimated_usd` and
  `policy_zero_requests` columns beside `spend_usd`, which is declared plus
  estimated. The Savings, Reconcile and AI bill of materials exports carry the
  estimated amount in their own column. The query surface splits by
  `cost_provenance`.

Hour buckets written before these parts were counted read them as zero, so an
estimate from then reads as declared spend until the rollups are rebuilt
(**Settings › Instance › Operations › Rebuild rollups**, or `mix ixway.rollups.rebuild`).
`mix ixway.audit` reports the gap until then.

**What never sees the policy.** Routing, quotes, System One judges and the
`x-ixway-max-cost-*` headers read declared prices only. An undeclared local
route stays unknown to them whatever the policy.

## Price overrides {: #overrides}
<!-- doc: summary="Override and negotiated price rows: what they outrank, why they need a source, and why they are never edited in place." keys="" keywords="override negotiated price row exception contract rate source reference supersede edit" access="configure_pricing" -->

An override or negotiated row is a hand-entered rate for a model pattern and
usage type, optionally scoped to one backend. Use `negotiated` for a contract
rate and `override` for any other exception.

- **A source reference is required:** the contract, amendment or ticket the
  number came from.
- **A row is never edited in place.** A new rate closes the open row with the
  same pattern, usage type, backend and provenance at the new row's start, so
  one rate was in force at any instant. A negotiated row does not close a
  catalogue row; provenance rank decides between them. Clicking a row
  opens the form filled from it, and names the rate the new row will close.
- **It takes effect when saved,** for requests made after that instant.
- **An override cannot be ended without replacing it.** Declare another row.

Refreshing the catalogue never retires an override or a negotiated rate.

## Price feeds {: #price-feeds}
<!-- doc: summary="HTTPS feeds that write time-limited, backend-scoped list prices into the price table every five minutes." keys="routing.tariff_sources" keywords="price feed tariff source https openrouter litellm windows weekly freshness poll import" access="configure_pricing" -->

**Price feeds** (`routing.tariff_sources`) poll HTTPS sources for list prices
and write them into the price table as `catalog` rows scoped to one backend.
It defaults to no feeds. Despite its `routing.` prefix, it is edited on
Model Pricing › Prices, as a form rather than a document, and needs
`configure_pricing`.

Each feed names an `adapter` (`windows` for explicit UTC intervals, `weekly`
for a calendar in a named time zone, or `openrouter` or `litellm` for current
list prices), the `backend` its rows are scoped to, and `models`, mapping each
local model name to the source's. `freshness_seconds` bounds how far ahead a
fetched price stays valid; it defaults to 3,600 and accepts 300 to 86,400. An
optional `token_env` names the environment variable holding a credential,
which is never stored or logged. The credential is sent to the feed's URL, so
adding or changing a `token_env` (or the URL of a feed that has one) needs
`configure_gateway`, the capability that governs provider credentials, as well
as `configure_pricing`; an account with only `configure_pricing` still manages
prices and feeds without a credential, and can edit the rest of a feed whose
URL and `token_env` it leaves unchanged. The variable must be one of your own:
the names Ixway boots from (`SECRET_KEY_BASE`, `DATABASE_URL`, `RELEASE_COOKIE`,
the `IXWAY_ENCRYPTION_*`, `IXWAY_ADMIN_*`, `IXWAY_OIDC_*` and similar variables)
are refused when saved and never resolve at fetch time.

Feeds are fetched every five minutes, off the request path. Each
model needs both an input and an output rate.

- A failed or invalid fetch keeps the previous prices until they expire.
- A successful fetch replaces only that feed's present and future rows.
- Feed rows are `catalog` provenance, so an override or negotiated row at the
  same scope still wins.
- When a feed price expires, any other valid row for the model applies again.

Feeds carry list prices, never off-peak forecasts or batch discounts.

## Refreshing provider pricing {: #refreshing-provider-pricing}
<!-- doc: summary="Refresh provider pricing reloads llm_db catalogue rates; what it accepts, what it retires, and why coverage can drop." keys="" keywords="refresh provider pricing catalogue catalog llm_db seed dry run reseed coverage" access="" -->

With a hosted provider configured, Ixway checks LLMDB hourly for a new published snapshot. Each gateway keeps
serving its last verified catalogue during a download or provider outage.
Every 15 minutes Ixway checks for a change to the catalogue or the models
served by your connections. On installations that own their prices, it applies
published standard rates for hosted connections through **Refresh provider pricing**. Managed pricing
follows its approval policy. The Prices panel shows the active snapshot date
and the last completed refresh.

A hosted connection set to **Follow the provider catalogue** picks up new
generation models and stops serving delisted or retired IDs. For an explicit
selection, a complete authenticated model list from the provider takes
precedence, including for an ID absent from LLMDB. An unavailable or partial
list preserves the last complete result for that credential. Without a
confirmed list the gateway uses the catalogue. A newly retired or delisted
model needs fresh provider confirmation before Ixway can serve it again. A confirmed model with no
published rate stays available and its spend stays unpriced. Self-hosted
connections keep their declared IDs, and subscriptions follow their own
entitlements. Set `IXWAY_CATALOGUE_UPDATES=false` to disable scheduled external
catalogue and provider-list requests. Local reconciliation still runs.

- **It never rewrites history.** A changed rate closes the current row and
  opens a new one now; an unchanged rate is left alone.
- **It loads the standard request's rates**:
  explicit USD token rates, the 5-minute and 1-hour cache writes, and the web
  search fee as a per-search meter. A 1-hour rate the catalogue states as twice
  the input rate is computed as stated, and its row's source says it was
  derived. A missing cache rate is never inferred.
- **It sets aside what the rows cannot carry,** and names it. Other fees (file
  search, code interpreter) are not metered. Billed modes with their own
  multiplier (Batch API, US-only inference, fast mode, a priority or flex
  service tier) are not priced by these rows; a request in one of those modes
  settles unpriced. A model whose rates depend on prompt length, an unknown
  condition, another currency or a pricing note nobody has reviewed is refused
  whole.
- **It scopes each row to a backend,** seeding only models a configured
  backend serves, so two providers that both publish `model-x` cannot price
  each other's traffic.
- **It retires stale rows:** obsolete meters and old unscoped fallback rows.
  Overrides, negotiated rates and other backends' rows are untouched.

A dry run lists what would be inserted, closed and refused, without writing.

A refresh can reduce pricing coverage, for example for a model whose rates
depend on prompt length.
Model Pricing › Prices lists each model a refresh loaded with what its rows leave
out, and each model it did not load and why; the Route inspector says the
same for one route. Declare a reviewed route price rather than restoring a
guessed flat rate.

Only a backend that declares its `provider` is seeded. A passthrough backend
that forwards the client's own credential needs one too, or its models keep
whatever unscoped rows an older refresh left, and lose them when a refresh
retires those rows.

Run it from **Model Pricing › Prices**: **Preview changes** is a dry run, and
**Refresh provider pricing** stages the operation in the page's review, which
starts it when saved. It needs `configure_pricing` or the maintenance
permission, so Finance may run it: it only appends effective-dated catalogue
rows. It also stays under Instance › Operations.

:::standalone
The command is `mix ixway.pricing.seed --dry-run`, then
`mix ixway.pricing.seed`. Prefer the operation in the serving application: a
`mix` task is a second node, and serving nodes see its rows only at their next
sweep, within about a minute.
:::

## How a catalogue price settles {: #catalogue-settlement}
<!-- doc: summary="What a catalogue-priced request records: a total for the standard request, unpriced for another billed mode, a floor when a fee was not metered." keys="" keywords="catalogue settlement partial floor web search fee unmetered billed mode inference_geo us service tier fast catalog_partial catalog_mode_unpriced budget receipt" access="" -->

Catalogue rows price the standard request. Settlement reads each
request's billed mode from the provider's reported usage, then the request's
own parameters, then the API default:

- **A standard request** totals its token lines and any reported web
  searches, at the `web_search` meter's rate per search.
- **Another billed mode** (US-only inference, a priority or flex service tier,
  fast mode) keeps its token lines but settles unpriced, basis
  `catalog_mode_unpriced`, with the mode as the reason. Declare a route price
  with that mode in its pricing context to price it.
- **A fee the catalogue prices but nothing counted,** such as a Chat
  Completions web search (including OpenRouter's `openrouter:web_search` tool
  or `web` plugin) or an OpenAI hosted file search, makes the request
  partial: unpriced, basis `catalog_partial`, with the priced floor and the
  unmetered fees recorded. The Request page shows "≥ $X · partial", receipts
  report `partial` with the floor, and budgets count the floor. Spend still
  counts the request as unpriced, and savings stay empty.

A hosted tool the catalogue does not price, such as web fetch, is not a fee.
Batch requests ixway submits itself keep their own batch basis.

## Route prices {: #route-tariffs}
<!-- doc: summary="Conditional, versioned route prices for one exact backend and model, captured at dispatch, and the profile-wide rule they trigger." keys="pricing.tariffs" keywords="route price route tariff conditional rate threshold quote receipt revision capture profile tariff missing coverage tools" access="configure_pricing" -->

**Route prices** (`pricing.tariffs`) are reviewed price documents for one
exact backend and model. It defaults to none. A route price expresses what a flat
row cannot: whole-request thresholds on total input including cache, marginal
input bands, service tier, API and region conditions, cache-write lifetimes,
an effective interval and a coverage.

A route price is captured when a request is dispatched. Quotes, soft budget
estimates and settlement all price from the captured document, so a later
edit never reprices a request in flight. Each document has a content-hash
revision; changing it invalidates outstanding quotes. A catalogue import is a
proposal to review, not an activated price.

On a standalone installation, choose **Delete** from a route price's ⋯ menu,
then review and **Save**. Future requests and quotes use other applicable
pricing; missing prices remain unpriced. Requests already dispatched keep
their captured document. Discard keeps the route price. In hosted mode a
route price stays in its approval workflow.


Ollama, hardware-priced and subscription backends cannot carry a route price; they
keep their own cost basis. A backend that uses the client's own credential
has an unknown route price, since ixway cannot know that account's prices. The
quote and receipt API is described in the route economics guide.

### Coverage {: #tariff-coverage}

- **Tokens only** (`tokens`) prices the token meters but never gives a request
  total. The token cost is kept in the breakdown and the request stays
  unpriced, with the reason `non_token_coverage_unknown`.
- **Whole request** (`request`) gives a total, but only for a request the
  route price vocabulary fully covers.

A new route price has no coverage chosen: you pick one before it can be staged.

A request is fully covered only when it is standard-tier, text-only and has
no tools. Any tools, images, audio, web search, a requested speed or a
non-standard tier leave it uncovered and unpriced under every route price. Most
agent traffic carries tools, so most agent traffic is unpriced under every
route price today.

### Known limits {: #tariff-limits}

- **One route price in a profile moves the whole profile onto route prices.**
  Once any candidate in a routing profile has a route price, dispatch captures
  route prices for every candidate. A cloud route in that profile with none then settles
  unpriced with `tariff_missing`, even when the price table has a rate for it.
  Ollama, hardware and subscription routes are exempt. This is deliberate:
  falling back to the price table would be a billing change.
  Model Pricing › Prices names the routes this leaves without one.
- **Tokens only never gives a total,** and **tools mean uncovered**; see
  [coverage](#tariff-coverage).
- **A shared-evaluator route price gives estimates, never a guaranteed dollar
  bound,** so a hard per-request dollar cap is refused when it is the route's
  only pricing basis.

## The savings baseline {: #savings-baseline}
<!-- doc: summary="What every saving is measured against: by default the model each request asked for, with a declared model as fallback or override." keys="" keywords="baseline counterfactual savings requested declared model provider fallback override cap reference methodology saving what-if" access="configure_pricing" -->

A request's saving is its baseline cost minus its actual cost. By default the
baseline is **the model the request asked for**: absent ixway, the request
would have gone where its client sent it. A deployment can also declare one
provider and model, which is the **fallback** for requests that named no
priceable model, or, if chosen, the **override** for every request.

`Ixway.Pricing.Counterfactual.compute/4` re-prices the request's **actual
measured usage** at the baseline's rates, tier for tier: cache reads at the
cache-read rate, writes at the write rates. It never simulates the baseline's
tokenizer. The row records its inputs: usage, price rows, the provider, the
basis, any declaration reference and a methodology version: 4 for the
requested basis, fallbacks included, and 3 for the declared override.

How the requested model is priced (`Ixway.Pricing.BaselineBasis`):

1. **A routing profile or an alias names no model.** The declared baseline
   stands in for it.
2. **Otherwise the requested model is priced where it would have gone.** The
   first scope with an input or output rate for it wins: the backend that
   served the request, then each backend that serves the model by name, then
   rows scoped to no provider. A meter the scope lacks leaves the baseline
   unpriced.
3. **A rerouted request for a model with no rate anywhere** falls back to the
   declared baseline.
4. **A request served by exactly the model it asked for never falls back.**
   It saves nothing, or, with no rate for its model, its baseline is unpriced.
   That is correct, not a defect.

Each request records its basis (the model asked for, the declared fallback or
the declared model) and, for a fallback, why. The request page shows it, and
the Savings page counts the rows priced on each basis.

A declaration has a provider and model, a start and end, a reference naming
the declaration, and optional monthly caps in dollars or tokens. Caps are
recorded, not enforced. Outside its effective window it prices nothing: in
the override, the request records no counterfactual; as a fallback, the
request's baseline is unpriced.

- **No priced baseline, no saving.** A request that named a profile, an
  alias or an unpriced model, with no declaration to stand in, reads as
  unknown, not zero.
- **A saving needs both sides priced.** An unpriced actual leaves it null.
- **The declared baseline is priced at its provider's rates.** It reads the
  rows scoped to the provider it names, as a request to that route would. A
  baseline declared before it named a provider reads only rows with no
  provider; Refresh provider pricing writes none, so after a refresh it is
  unpriced until it names one.
- **Savings are provisional.** The Savings page reports the gross saving,
  ixway's own inference spend and the net, with counts of requests left out.
  It is a diagnostic, not an invoice.
- **An earlier release's agreement takes precedence.** New savings
  agreements can no longer be made. When an active one an earlier release
  recorded covers a request, its frozen baseline prices the counterfactual.

### Editing the baseline {: #baseline-editor}

**Model Pricing › Baseline** is the baseline's editor. **Price savings against**
chooses the basis: each request's model (recommended, the default) or one
declared model for everything. Pick the declared provider and model from a
searchable list that shows how many meters each has rates for, give the
declaration reference, an end and any caps, and save from the review bar. The
basis needs a declared model before it can be set to one declared model. A
what-if beside it re-prices last week's recorded usage at the draft and at the
declaration in force; it changes nothing. In requested mode it still
re-prices every request at the declared model, though that model prices only
the fallback requests.

- **It takes effect when saved.** There is no past or scheduled start.
  Requests already settled keep the baseline and basis they were priced
  against; nothing is recomputed.
- **Savings for a window that spans a change add up two baselines.** Each
  request records its own baseline, basis and reference.
- **It stays in the topology document,** so routing and its savings
  denominator share one revision. Each field, the basis included, is written
  on its own under `configure_pricing`, and appears in the topology's History.
- **On a managed installation** the deployment sets the baseline, and the
  page shows it read-only.

## Settled prices are never recomputed {: #settled-prices}
<!-- doc: summary="Why a settled request's cost and saving never change, and what a price change affects instead." keys="" keywords="settled recompute reprice history immutable ledger hash chain correction append" access="" -->

Cost and counterfactual are computed once, at settlement, and stored on the
ledger row.

- A new override, feed price, route price, catalogue refresh, baseline or
  [pricing policy](#undeclared-prices) applies only to requests that settle
  after it.
- Re-deriving the observation plane re-runs identity and attribution, never
  the money.

The ledger is hash-chained, so rewriting a settled cost would break the chain.
When a real invoice shows settled rows were priced wrong, the planned
correction is an appended, superseding revision with a stated cause, keeping
the original row. That mechanism is not built yet.

## Reconciling against an invoice {: #reconcile}
<!-- doc: summary="Compare a provider invoice with computed spend; the gap splits into volume and rate variance, and whatever neither explains is shown as unexplained." keys="" keywords="reconcile invoice provider bill delta variance volume rate unexplained csv unmapped policy estimate" access="" -->

Reconciliation answers "we computed $X, the invoice says $Y, here is the gap
and why". It is **Reconcile**, beside Spend. It reads the ledger and changes
nothing.

Per model, the gap splits into three terms:

- **Volume:** tokens on the invoice that never passed through ixway, or tokens
  ixway recorded that the invoice does not cover.
- **Rate:** ixway's price differed from the charge, as with a committed-spend
  discount. Each is a negotiated rate waiting to be declared.
- **Unexplained:** the part of a line neither term can decompose, because one
  side has no token count, such as a credit or a fee line on the invoice. It
  is shown rather than absorbed, and is zero when every line carries tokens.

**Computed** counts only requests priced by a declared rate. Unpriced requests
have no rate term, and none of their line items is in Computed; their tokens
are shown separately at the invoice's rate, labelled an estimate. Requests the
[pricing policy](#undeclared-prices) costed, at $0.00 or as an estimated API
equivalent, were never a provider's charge: they are counted beside Computed
with the estimate's amount, not inside it. Invoice lines with an unmapped usage
type are kept and listed with their money. Scope the comparison to the backend
that fronts the provider account, or other backends' traffic reads as volume
variance. The invoice file is held in memory and not stored.

:::standalone
`mix ixway.reconcile` runs the same reconciliation from a shell.
:::

## Who may change what {: #who-may-change-what}
<!-- doc: summary="Finance, owners and operators hold configure_pricing, which covers every change on Pricing, the baseline and Refresh provider pricing included." keys="" keywords="permission role finance owner operator configure_pricing hosted approval access who" access="configure_pricing" -->

Settings › Model Pricing admits on `configure_pricing`, which owners, operators and
finance accounts hold. Finance holds no other Configure permission.

| Change | Needs |
|---|---|
| Overrides and negotiated rates | `configure_pricing` |
| Route prices (`pricing.tariffs`) | `configure_pricing` |
| Price feeds (`routing.tariff_sources`) | `configure_pricing` |
| Savings baseline (in `gateway.topology`) | `configure_pricing` |
| Refresh provider pricing | `configure_pricing` or the maintenance permission |
| Reconcile | Read access to spend |

In hosted billing mode, prices are financial documents. Direct
route price edits, override declarations and catalogue refreshes are refused, and
changes go through proposals that need separate customer and platform
approval on Price approvals. Catalogue previews and dry runs stay available.

Role presets are on the [access](access.md) page.
