# How ixway computes cost

ixway prices each request once, when it settles. It uses the usage the
provider reported and the prices in force when the request was made.
Spend, Savings, budgets and Reconcile read that one record.

## Four kinds of cost {: #kinds}

Every request's cost is one of these. The request page names it under
**Accounting** › **Basis**.

| Kind | What it means | How it is labelled |
|---|---|---|
| Priced | Reported usage times a declared rate: catalogue, override, negotiated, route price or hardware | A dollar amount. **Basis** names the source, such as **Catalogue price**, **Override price** or **Negotiated price** |
| Set by your policy | A local or subscription request with no declared rate, costed by the [pricing policy](#local-and-subscription) | **$0.00 by pricing policy**, or an amount marked **estimated · not billed** |
| Unpriced | No rate for some part of the usage | Empty cost, counted beside every total |
| Partial | Priced tokens, plus a fee nothing counted | **≥ $X · partial**; unpriced in totals, but budgets count the floor |

A few figures re-price or apportion usage instead of reading the record:
**Subscription API equivalent** on Prompt cache, **Spend by composition** on
Spend and **Spend in candidates** on
[Recurring work](find-work-to-automate.md#recurring-work). None is a bill.

## From usage to a cost {: #derivation}

{: diagram="cost-derivation" alt="Provider-reported usage goes to one cost basis, chosen in a fixed order. If every meter has a declared rate, the request is priced and its saving is the baseline minus the actual cost. If not, a local or subscription request is costed by your pricing policy as unpriced, $0.00 or an estimate, and anything else is unpriced, never $0. Either way the result is settled once on the hash-chained ledger and never recomputed. Spend, Savings and Reconcile read that row, with unpriced requests counted beside every total."}

1. **Usage comes from the provider.** ixway's own token counts only weight
   attribution; they never price a request.
2. **One cost basis per request.** Settlement uses the first that applies:
   recorded hardware allocation, a judge's rates, a subscription, a route
   price, a provider batch, amortized hardware, then the price table. See
   [how a request is priced](pricing.md#how-a-request-is-priced).
3. **The price table picks one rate per meter.** Backend scope wins first,
   then an exact model, then negotiated › override › amortized › catalogue.
   See [the price table](pricing.md#price-table).
4. **A missing rate is not a zero.** If any meter with tokens has no rate,
   the request is unpriced, unless the pricing policy covers it.

## Unpriced is never $0 {: #unpriced}

An unpriced request has no cost. It is left out of every cost total and
counted beside it. Its saving is empty, not the whole baseline. See
[fix unpriced requests](fix-unpriced-requests.md).

## Local and subscription requests {: #local-and-subscription}

A self-hosted model with no token rate, and a subscription request, have
no declared price. You choose what they cost under
**Requests Without a Declared Price** on **Settings › Model Pricing ›
Prices**.

| Setting | Default | Choices |
|---|---|---|
| **Local tokens without a rate** | **$0.00** | **Unpriced**, **$0.00**, **Estimated API spend** |
| **Subscription requests** | **Unpriced** | **Unpriced**, **$0.00**, **Estimated API spend** |

- **$0.00** is your recorded choice, not a measured price. Its basis is
  **$0.00 by pricing policy**; receipts report it as `known` with basis
  `policy_zero`.
- **Estimated API spend** prices the usage at the model's API catalogue rate.
  It is marked **estimated · not billed**, and receipts report it as
  `estimated`. With no catalogue rate to use, the request stays unpriced.
- **A declared local rate always wins.** The policy fills only meters with
  no rate. Under **Estimated API spend**, a request with any estimated meter
  is labelled estimated as a whole. Subscription traffic is different: the
  policy decides its cost even when the price table has a rate for the model.

Both policy outcomes record no saving; Savings counts them on their own
coverage rows. Spend, the Organization overview, People, the Gateway
overview, Waste, Recurring work and the AI bill of materials label totals
that include them: **incl. $X estimated, not billed**, and how many requests
are **at $0.00 by pricing policy**; see
[see what you spent](see-what-you-spent.md#tiles). Other sums, such as a
session's cost, the Prompt cache table and `/metrics`, include them without
that label. Estimates count toward
key budgets. Routing, quotes and the `x-ixway-max-cost-*` headers never use
the policy. Requests settled before this setting existed keep their $0.00
with provenance `local_default`, and totals count them at $0.00 by policy too. Details are in
[requests without a declared price](pricing.md#undeclared-prices).

## Savings compare two prices of the same usage {: #savings}

A saving is the baseline cost minus the actual cost. The baseline re-prices
the same reported tokens at the rates of the model the request asked for, or
a model you declared. Both sides must be priced. ixway does not simulate
another tokenizer or claim equal answer quality. See
[measure savings](measure-savings.md).

## Estimates are not invoices {: #estimates}

Every dollar figure in ixway is computed from reported usage. None is your
provider's bill. Receipts say `invoice_verified: false`.
To compare with what you were charged, [check an invoice](check-an-invoice.md).

## Settlement is final {: #settled}

A settled cost is never recomputed. A new rate, route price, catalogue
refresh, baseline or pricing policy applies only to requests settled after
it. The hash-chained ledger would show a rewrite. See
[settled prices are never recomputed](pricing.md#settled-prices).

> #### A correction is not built yet {: .info}
>
> ixway cannot re-price settled rows that an invoice shows were wrong. The
> planned fix is an appended, superseding revision. Declare the right rate
> so later requests settle correctly.

## Related {: #related}

- [Watch budgets](watch-budgets.md)
- [Pricing](pricing.md)
- [What ixway does not promise](what-ixway-does-not-promise.md)
