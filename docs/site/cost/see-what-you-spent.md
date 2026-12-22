# See what you spent

**Spend** answers what was spent, by whom, on what, against which budget, and
what could not be priced. Open it at **Organization › Money › Spend**
(`/spend`).

**Who can do this:** an organization-wide account that reads aggregates on
every active project: Owner, Operator, Finance, Leader or Security admin.
Finance lands on Spend after sign-in. **By person** also needs **Identify
people in reports**, **By repository** needs captured-content access, and
**Export CSV** needs **Export usage and spend reports**, which the Finance
and Leader presets hold.

**What you need first:** traffic through the gateway, and prices for the
models it used. See [why is this page empty?](why-is-this-page-empty.md).

<figure class="ix-shot"><img class="ix-shot-light" src="images/spend-unpriced-by-model-light.webp" alt="Spend › Spend by model as a table for the last 7 days: each model and backend with its requests, input and output tokens and spend, including a model priced at $0.00 by policy." width="1200" loading="lazy"><img class="ix-shot-dark" src="images/spend-unpriced-by-model-dark.webp" alt="Spend › Spend by model as a table for the last 7 days: each model and backend with its requests, input and output tokens and spend, including a model priced at $0.00 by policy." width="1200" loading="lazy"></figure>

## Read the tiles {: #tiles}

| Tile | What it counts |
|---|---|
| **Spend** | The settled cost of every priced request in scope. Opens the sessions behind it, most expensive first. Requests with no known cost are left out, never added as $0; they show as a `+N` beside the figure, and **Unpriced requests** under it opens them on Requests |
| **Saved vs baseline, all traffic** | Baseline cost minus actual cost, summed over every request in scope. A negative saving is shown as a warning, never green. |
| **Requests** | Every request in scope. Opens them on Requests. |

When fewer than half the requests in scope are priced, a **Tokens** tile
(Input → Output, with the share of Input read from cache) leads the row and
the Spend tile reads **Spend subtotal** with the share of requests priced.

**Spend** also shows its change against the previous period, for example
**+12.4% vs previous**. The previous period is the window of the same length
just before this one; when the window is exactly one calendar month it is the
calendar month before. The change shows only when both periods are fully
priced, so a period with any unpriced request draws no change, and it needs a
bounded window.

**Spend** is what this deployment computed from provider-reported usage. It
is not your provider's invoice; to compare the two,
[check an invoice](check-an-invoice.md).

The line under the tiles names the
[pricing policy](how-ixway-computes-cost.md#local-and-subscription) in force.

> #### Policy amounts are labelled, not hidden {: .info}
>
> A total that includes requests costed by the pricing policy says so under
> the amount: **incl. $X estimated, not billed** for estimated API spend, and
> how many requests it counts **at $0.00 by pricing policy**. The **Spend**
> tile, every table row and **Budgets** show it. The CSV exports
> carry `declared_usd`, `estimated_usd` and `policy_zero_requests` beside
> `spend_usd`, which is declared plus estimated.

## Saved here and on Savings {: #saved-vs-savings}

**Saved vs baseline, all traffic** covers every request in scope,
including ixway's own labelling and classification calls. **Saved vs
baseline** on [Savings](measure-savings.md) covers only your requests priced
on both sides, so the two will not match. Read Savings for the figure to
report. Requests costed by the pricing policy record no saving on either.
Neither figure is an invoice.

## Read spend over time {: #over-time}

**Spend over time** sits below the tiles and shows the spend of the filtered
scope per bin: hourly for a window of up to two days, daily beyond (multi-day bins for the longest windows). Its
**Chart** and **Table** switch show the same bins; the table lists each bin's
time, requests and spend. A bin with unpriced requests shows its priced part
with a `+N` count; a bin with nothing priced reads **UNPRICED** in the table
and draws no bar; a bin with no requests is zero. When no bin has anything
priced the panel says **No priced spend to chart**. It loads after the page
opens, so it can appear a moment after the tiles.

## Read the slices {: #slices}

| Panel | What it shows |
|---|---|
| **By person** | Spend per person and unit, with unpriced counts. |
| **By model and backend** | Spend, tokens and unpriced count per model. A model opens its composition. |
| **By key** | Spend per key, including unkeyed requests. |
| **Budgets** | Recorded spend against each key's budget. See [watch budgets](watch-budgets.md). |
| **By repository** | Spend per repository; unknown when a request had no repository evidence. |
| **By purpose** | Spend by activity. **overhead** is harness and labeler traffic; **unplaced** had no turn boundary. Rows sum to the window's spend. |
| **By what it produced** | Spend by output kind. A turn counts under each kind it produced, so rows overlap and do not sum. |
| **Spend by composition** | What the tokens were: prompt, tools, results, thinking. Labelled **Estimated**; never a bill. |

**Tokens in** on these tables, and the token charts, count **Input**: every
input token, uncached input plus cache reads plus cache writes, the same for
every provider. After an upgrade that added it, hours recorded earlier have no
Input until an operator runs **Rebuild rollups**
([after an upgrade](../operate/upgrade-back-up-and-recover.md)); until then a
window that includes them shows `—`. The CSV exports keep `input_tokens` as
the providers' own input meter and add `total_input_tokens`, the figure the
page shows.

## Filter the page {: #filter}

The filter bar narrows the page by window, model, backend, person and unit,
with key and class chips too. The filter is the URL, so you can share or
save a view.

- **Unfiltered**, the heading pulses and figures update live.
- **Filtered**, the heading reads **filtered · refreshed** with a time.
  Choose **Re-read now** to read again.
- **Budgets** ignores the filter and shows every budgeted key.

## Export a table {: #export}

1. Set the window and filters you want.
2. On **By model and backend**, **By key** or **By person**, choose
   **Export CSV**.
3. **Check:** the file has an **Unpriced** column beside **Spend** and a
   total line. An unpriced cost is a blank cell, never `0`.

The filename carries the UTC dates. To ask a different question of the same
rows, choose **Open in Data Explorer**.

## If it's empty {: #empty}

- **Nothing priced yet** on the **Spend** tile means no request in scope
  could be priced. Choose **Add prices in Pricing**, or see
  [fix unpriced requests](fix-unpriced-requests.md).
- **Declare a baseline in Settings** under the savings tile means no
  baseline model is declared, so requests that named a profile or alias
  have no saving. See
  [editing the baseline](pricing.md#baseline-editor).
- **No budgets set** means no key has a budget. See
  [watch budgets](watch-budgets.md).
- **Nothing labeled in this window** under **By purpose** means labelling
  has not run on this traffic yet.
- Anything else: [why is this page empty?](why-is-this-page-empty.md).

## Related {: #related}

- [How ixway computes cost](how-ixway-computes-cost.md)
- [See who spent it](see-who-spent-it.md)
- [Pricing](pricing.md)
