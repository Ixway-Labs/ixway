# Fix unpriced requests

An unpriced request has no cost: some part of its usage had no rate. It is
counted beside every total, never added as $0. Find the reason, then supply
the missing price.

**Who can do this:** Spend readers see the count and the Route inspector.
Listing the requests needs gateway metadata access (owners and operators
who can see people). Changing a price or policy needs `configure_pricing`
(owners, operators and Finance).

**What you need first:** at least one unpriced request. See
[why is this page empty?](why-is-this-page-empty.md).

## Find the reason {: #find}

1. Open **Organization › Money › Spend** (`/spend`).
2. Choose the **Unpriced** tile. Requests opens, filtered to unpriced
   requests in the same window.
3. Open a request.
4. Under **Accounting**, read **Basis**.
5. **Check:** the basis matches a row in the table below.

Without access to Requests, the [Route inspector](#route-inspector)'s
**Recent Traffic** counts unpriced requests by reason.

## Each reason and its fix {: #reasons}

| Basis on the request | Route inspector | Why | Fix |
|---|---|---|---|
| **No price matched** | **unpriced · no rate or usage incomplete** | A meter has no rate, usage was incomplete (a cancelled stream), or declared hardware lacks utilization history | Refresh provider pricing or add an override. Incomplete usage stays unpriced. Hardware prices itself once it has history. |
| **No route tariff** | **unpriced · route price missing** | Another route in its routing profile has a route price, so this one needs one too | Add a route price for this route. |
| **Non token coverage unknown** | **unpriced · tokens only** | Its route price covers tokens only | Use **Whole request** coverage. It covers only text requests with no tools. |
| **Catalogue, standard request only** | **unpriced · nonstandard billed mode** | A priority or flex tier, fast mode or US-only inference | Add a route price for that mode. |
| **Catalogue floor, partly unmetered** | **partial · a fee not metered** | A fee, such as a web search, was used but not counted | None. The request shows the floor. |
| **No local token rate declared** | **unpriced · no local token rate** | A local model has no rate and **Local tokens without a rate** is **Unpriced** | Add overrides scoped to the local provider, or change the policy. |
| **Subscription, not split per request** | **unpriced · subscription, no per-request cost** | **Subscription requests** is **Unpriced**. The fee is not split across requests. | Change the policy, or leave it. Overrides and route prices never apply to subscription traffic. |
| Either of the two above, with **no API catalogue rate to estimate from** | Same | **Estimated API spend** found no catalogue rate for the model. For a subscription, incomplete or failed usage also has no estimate. | For a local model, declare its rates. For either, choose **$0.00** or leave it unpriced. |

Two rarer bases have no fix in pricing: **Fallback attempts, not allocated** (cost spread over
fallback attempts that cannot be split) and **Codex purchased credits** (a
Codex request paid from purchased credits).

Full rules are in [unpriced is never $0](pricing.md#unpriced),
[how a catalogue price settles](pricing.md#catalogue-settlement) and
[route prices](pricing.md#route-tariffs).

## Check a route {: #route-inspector}

1. Open **Gateway › Routing › Activity** (`/routing`) and scroll to
   **Route inspector**.
2. Choose **Route**, then a **Backend** and a **Model**. To see every route
   in a profile, choose **Routing profile**.
3. Read **Pricing Paths** for the basis on each path, **Current Rates** for
   each meter's rate and source, and **Recent Traffic** for how requests
   settled.
4. **Check:** **Current Rates** lists a rate for every meter the route uses.

## Supply a price {: #fix}

To add an override for a missing meter:

1. Open **Settings › Model Pricing › Prices**.
2. Under **Overrides**, choose **Add override**.
3. Enter the **Model or prefix**, the **Meter** and the **Rate · per 1M**.
4. Choose **Kind**: **Negotiated** for a contract rate, **Override** for
   anything else.
5. Choose the **Provider** that serves the model. An unscoped override loses
   to a catalogue row scoped to that provider.
6. Enter the **Source**: the contract or ticket the number came from.
7. Choose **Stage override**, then save from the review bar.
8. **Check:** a new request on that route settles priced, and **Recent
   Traffic** shows it under **price table**.

To change a policy, set **Local tokens without a rate** or **Subscription
requests** under **Requests Without a Declared Price** on the same tab. See
[requests without a declared price](pricing.md#undeclared-prices).

> #### Past requests stay unpriced {: .warning}
>
> A new price or policy applies only to requests settled after you save it.
> Requests already settled keep their recorded cost. Never clear an unpriced
> label with a guessed rate: declare a reviewed rate, or leave it unpriced.

## If it's empty {: #empty}

An **Unpriced** tile of 0 means every request in scope was priced or
costed by your pricing policy.

## Related {: #related}

- [How ixway computes cost](how-ixway-computes-cost.md)
- [See what you spent](see-what-you-spent.md)
- [Pricing](pricing.md)
- [Route economics](route-economics.md)
