# Check an invoice

**Reconcile** compares a provider's invoice with what ixway computed for the
same backend and period, and splits the difference into terms you can act
on. It changes nothing.

**Who can do this:** anyone who can open Spend: Owner, Operator, Finance,
Leader or Security admin. **Download CSV** needs **Export usage and spend
reports**.

**What you need first:** a CSV export of the provider's usage and charges,
with one row per model and usage type, and priced traffic through the
backend that fronts that provider account. See
[why is this page empty?](why-is-this-page-empty.md).

## Reconcile an invoice {: #walkthrough}

1. Open **Organization › Money › Spend**, then the **Reconcile** tab
   (`/spend/reconcile`), or choose **Reconcile invoice** on Savings.
2. Under **Invoice**, choose the CSV or drop it on the panel. The file can
   be up to 5 MB and is never stored.
3. Under **Backend and period**, choose the **Backend** that fronts this
   provider account. Set **First day (UTC)** and **Last day (UTC)**; both
   days are included.
4. Under **Columns**, check the column chosen for **Model**, **Usage type**,
   **Tokens** and **Amount (USD)**. Obvious names are prefilled.
5. Under **Usage types**, choose what each of the invoice's usage types
   **Counts as**: **Input**, **Output**, **Cache read** or a cache write.
   Choose **Leave unmapped** for a line that is not tokens.
6. Choose **Reconcile**.
7. **Check:** **Result** appears with the file, backend and dates above
   four tiles.

<figure class="ix-shot"><img class="ix-shot-light" src="images/reconcile-columns-usage-types-light.webp" alt="Reconcile with an invoice CSV loaded: Backend and period, the Columns panel with Model, Usage type, Tokens and Amount (USD) prefilled, the Usage types table mapping each invoice usage type to what it Counts as, and the Reconcile button." width="1200" loading="lazy"><img class="ix-shot-dark" src="images/reconcile-columns-usage-types-dark.webp" alt="Reconcile with an invoice CSV loaded: Backend and period, the Columns panel with Model, Usage type, Tokens and Amount (USD) prefilled, the Usage types table mapping each invoice usage type to what it Counts as, and the Reconcile button." width="1200" loading="lazy"></figure>

Choosing the wrong backend makes other providers' traffic read as volume.

## Read the result {: #result}

| Tile | What it shows |
|---|---|
| **Invoiced** | The invoice's total, every line included |
| **Computed** | What ixway recorded for that backend and period. Its hint counts the unpriced requests it leaves out. |
| **Difference** | Invoiced minus computed |
| **Unexplained** | What neither volume nor rate accounts for |

**Where the difference comes from** walks from **Computed** to
**Invoiced** in three steps. Per model and usage type:

- **Volume** is tokens on the invoice that never went through ixway, or
  traffic ixway recorded that the invoice does not cover, priced at the
  invoice's rate. A model with no invoice line is priced at ixway's rate.
- **Rate** is the provider charging a different rate than the price table
  holds. A steady rate gap is usually a negotiated rate; declare it as a
  [negotiated override](pricing.md#overrides).
- **Unexplained** is a line neither term can split, such as a credit or
  fee line with no tokens. Read these line by line.

Volume, rate and unexplained add up to the difference.

**By model and usage type** lists each line's figures, largest difference
first.

## What stays outside the figures {: #outside}

- **Unpriced requests** have no total and no rate term. When the invoice is
  tokens only, the page values their tokens at the invoice's average rate,
  labelled an estimate and kept out of the figures above.
- **Unmapped lines** stay in **Invoiced**, so they are part of the
  difference. **Unmapped invoice lines** lists each with its money. Map
  them and reconcile again.

- **Requests costed by the pricing policy**, at $0.00 or as an estimated API
  equivalent, were never a provider's charge. They are counted beside
  **Computed**, with the estimate's amount, not inside it.

**Computed** sums the price lines of requests priced by a declared rate only.
An unpriced request that kept some priced lines, such as a cancelled stream,
adds none of them; its tokens are valued once, in the estimate.

> #### The computed figure is not a bill {: .info}
>
> **Computed** is ixway's price for the usage providers reported. A
> reconciliation does not correct settled costs; those are never
> recomputed. Declare the right rates so later requests settle closer.

## Download the result {: #download}

Choose **Download CSV** beside **Result**. The file holds the result on
screen, not the invoice. From a source checkout, `mix ixway.reconcile` runs
the same reconciliation.

## If it's empty {: #empty}

- **Nothing to compare** means neither the invoice nor the ledger had lines
  for that backend and period. Check the backend and dates.
- A file that cannot be read is refused with the line at fault.
- **Computed** near $0 with a large **Volume** usually means the wrong
  backend.

## Related {: #related}

- [How ixway computes cost](how-ixway-computes-cost.md)
- [Fix unpriced requests](fix-unpriced-requests.md)
- [Reconciling against an invoice](pricing.md#reconcile)
