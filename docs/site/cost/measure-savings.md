# Measure savings

The **Savings** page shows what your traffic cost against its baseline, and
what was left out. Open **Organization › Money ›
Savings** (`/savings`).

**Who can do this:** an organization-wide account that reads aggregates:
Owner, Operator, Finance, Leader or Security admin. **Download statement**
also needs **Export usage and spend reports**, which the Finance and Leader
presets hold.

**What you need first:** prices for the models that served your traffic and
for its baseline. See [why is this page empty](why-is-this-page-empty.md).

> #### A diagnostic, not an invoice {: .info}
>
> A saving re-prices each request's measured usage at its baseline. It does
> not simulate another model's tokenizer or claim the baseline would have
> given the same answer.

<figure class="ix-shot"><img class="ix-shot-light" src="images/savings-tiles-waterfall-coverage-light.webp" alt="The Savings page for the last 7 days: the Saved vs baseline, Baseline cost and Spend tiles above the Baseline to spend waterfall by apparent mechanism." width="1440" loading="lazy"><img class="ix-shot-dark" src="images/savings-tiles-waterfall-coverage-dark.webp" alt="The Savings page for the last 7 days: the Saved vs baseline, Baseline cost and Spend tiles above the Baseline to spend waterfall by apparent mechanism." width="1440" loading="lazy"></figure>

## What a saving is {: #baseline}

A request's saving is its baseline cost minus its actual cost. By default the
baseline is the model the request asked for. When a request named a routing
profile or alias, a declared baseline model stands in. You can also declare
one model as the baseline for every request.

Each request records its baseline when it settles, so a change affects later
requests only. The rules and the editor (**Settings › Model Pricing ›
Baseline**) are in [the savings baseline](pricing.md#savings-baseline).

## Read the tiles {: #tiles}

Every tile sums the same rows, customer requests priced on both sides, and
opens that list.

| Tile | Meaning |
|---|---|
| **Saved** | Baseline cost minus spend. Negative when the traffic cost more than its baseline |
| **Saved, net of gateway use** | Shown when ixway's own requests changed the figure: **Saved** minus what they cost. Not floored, so it can be negative. Unknown if any of them is unpriced |
| **Saved, after the zero floor** | Shown when different: the net figure, with a negative period counted as zero |
| **Baseline cost** | The same usage priced at each request's baseline |
| **Spend, statement rows** | What the same requests cost. Spend elsewhere counts every request in scope |

The three saving figures subtract ixway's own use first, then apply the zero
floor. **Period**
prints the window as two exact instants, or "Everything before" an instant.
**Download statement** saves the statement as CSV, coverage included;
**Reconcile invoice** opens [check an invoice](check-an-invoice.md).

## Mechanisms are diagnostic {: #mechanisms}

**Baseline to spend** (**By apparent mechanism**) splits the saving into
**Diverted to local hardware**, **Routed to a different model** and **Same
model, different rate**. Every priced request appears once, but the naming is
a judgment. Only requests priced as amortized hardware count as diverted; a
local model priced at a declared token rate counts as routed. The totals
above never read from it.

## Coverage {: #coverage}

| Row | Meaning | Link |
|---|---|---|
| **Requests in period** | Your requests settled in the window, ixway's own calls excluded | |
| **Priced customer requests** | Both sides priced: the only rows the total sums | |
| **Excluded: unpriced actual** | No price for what served the request, including an undeclared local model the policy leaves unpriced | |
| **Excluded: $0.00 by pricing policy** | No price declared; the policy recorded $0.00 | **Pricing policy** |
| **Excluded: estimated API equivalent** | No price declared; the policy estimated an API catalogue rate | **Pricing policy** |
| **Excluded: unpriced baseline** | A baseline was found but has no price | **Add a price** |
| **Excluded: no baseline declared** | No model named and no baseline declared | **Declare a baseline** |
| **Gateway use (Ixway's own requests)** | ixway's own calls, such as labeling and classification; their cost is subtracted in **Saved, net of gateway use** | |

The policy rows appear only when they have requests. Those requests record
no saving: a $0.00 by policy would claim the whole baseline as saved, and an
estimate is not an invoice. To count them, declare real prices; see
[requests without a declared price](pricing.md#undeclared-prices). By
default, a local request on a model with no declared rate, and no declared
hardware, lands on the $0.00 row. A request can count on more than one
excluded row.

## Compression {: #compression}

**Compression (request shaping)** lists **Requests**, **Tokens saved** and
**Saved** by compression **Method**. **Measured by** reads **measured** (the
provider's `count_tokens`, opt-in), **estimated** (characters per token,
±15% on JSON-heavy blocks) or **mixed** with both counts. See
[measuring compression savings](optimization.md#measuring-savings).

None of this enters the statement: compression lowers both sides.

## Check the evidence {: #ledger-evidence}

**Ledger evidence**, collapsed under the statement, names the ledger rows
behind it: each **Chain** with **From seq**, **To seq** and **Rows**, the
methodology versions, and **Priced against** (requests per baseline basis).

1. Open **Ledger evidence** and note the **Chain**.
2. Open **Settings › Instance › Operations** and expand **Verify ledger
   chain**.
3. Enter the **Chain id** and choose **Queue**.
4. **Check:** the run's **Result** in the history shows `"ok":true` and the
   number of rows verified.

Queuing needs Owner or Operator. From a source checkout,
`mix ixway.verify_chain --chain-id <CHAIN_ID>` does the same, where
`<CHAIN_ID>` is the **Chain** value. It starts the application and its job
queues, so never run it beside a live instance.

## If it's empty {: #empty}

"Savings are unavailable for this selection" means no request was priced on
both sides. **Coverage** says why: add prices for unpriced models, declare a
baseline, or declare prices for policy-costed traffic.

## Related {: #related}

- [How ixway computes cost](how-ixway-computes-cost.md)
- [See who spent it](see-who-spent-it.md)
- [What ixway does not promise](what-ixway-does-not-promise.md)
