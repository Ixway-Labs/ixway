# Watch budgets

A key budget caps what one key spends in a day, week or month. ixway checks
it before each request. A budget is approximate, not a hard dollar ceiling.

**Who can do this:** anyone with Spend access reads the burn-down. Owners,
operators and project administrators set budgets in **Settings › Access ›
Credentials**. Anyone who may issue keys can set one on their own key in
**Personal › Keys & connections**.

**What you need first:** a key with a budget, and priced traffic on it. See
[why is this page empty?](why-is-this-page-empty.md).

## How a budget is checked {: #how}

Before a request goes upstream, ixway adds the key's recorded spend in the
window to an estimate for this request. If the sum exceeds the budget, the
request is refused with HTTP 429 in the client's own dialect, as providers
refuse a spent quota: `rate_limit_error` on Anthropic routes,
`insufficient_quota` on OpenAI routes, `RESOURCE_EXHAUSTED` on Gemini. The
message names the budget and its reset time, the `x-ixway-budget-reset` header
carries that time in UTC, and `retry-after` counts the seconds to it.
`x-should-retry: false` stops the OpenAI and Anthropic SDKs, and so Claude
Code and Codex, from retrying the refusal on their own.

- **The estimate is rough.** Input is the request body's bytes divided by
  four. Output is the request's output-token cap. Both are priced from the
  price table, never from the pricing policy.
- **A missing price adds nothing.** Nor does a missing output cap.
- **Two kinds of refusal.** At the limit, nothing passes until the reset.
  Below it, a request whose estimate would cross the limit is refused, but
  one with a smaller output cap may pass.
- **Recorded spend arrives after settlement.** Other nodes catch up
  asynchronously.
- **Windows are UTC calendar days, ISO weeks or months.**

> #### A budget can be overshot {: .warning}
>
> Concurrent requests, rough estimates, missing prices and delayed counters
> can all let spend pass the limit. Nothing is reserved.

## What counts toward a budget {: #what-counts}

| Request cost | Adds to the budget |
|---|---|
| Priced | Its cost |
| **Estimated API spend** (pricing policy) | Its estimated cost |
| **$0.00 by pricing policy** | $0.00 |
| Partial (a fee not metered) | The priced floor |
| Unpriced | Nothing |

A key that sends mostly unpriced traffic can run far past its budget
without being refused. To price it, see
[fix unpriced requests](fix-unpriced-requests.md).

## Set a budget {: #set}

1. Open **Settings › Access › Credentials**.
2. Under **Inference Keys**, choose **Edit** on the key's row.
3. Under **Budget and Limits**, enter a **Budget (USD)** and choose a
   **Budget window**: **Daily**, **Weekly** or **Monthly**.
4. Choose **Save key**.
5. **Check:** the key's **Budget** column shows the amount and window.

**No budget** in **Budget window** removes it. A key with no budget is
unlimited and unwatched. Full rules are in [key limits](access.md#key-limits).

## Watch the burn-down {: #burn-down}

Budget use shows in two places:

- The **Budgets** panel on **Spend** lists every active key with a budget,
  fullest first, with **Spent**, **Budget**, **Remaining** and **Used**.
  When part of a key's spend is a policy estimate, **Spent** adds **incl.
  $X estimated**. **As of** gives the read time; it rereads as requests
  settle. It ignores the Spend filter.
- **Settings › Access › Credentials › Inference Keys** has a **Spent** meter
  per key, with the amount left or how far over it is. It does not show the
  estimated part.

Keys without a budget are absent, not shown at zero.

<figure class="ix-shot"><img class="ix-shot-light" src="images/spend-budget-burndown-light.webp" alt="Spend&#x27;s Budgets panel with the time it was read: one meter per budgeted key, fullest first, the top key&#x27;s meter near its limit." width="608" loading="lazy"><img class="ix-shot-dark" src="images/spend-budget-burndown-dark.webp" alt="Spend&#x27;s Budgets panel with the time it was read: one meter per budgeted key, fullest first, the top key&#x27;s meter near its limit." width="608" loading="lazy"></figure>

## For a hard per-request ceiling {: #hard-ceiling}

A budget cannot stop one expensive request. To cap a single request, get a
quote and send `x-ixway-max-cost-usd` with it. The request is refused before
dispatch unless the quote has a sufficient upper bound; an estimate or an
unknown cost fails closed. This reserves no funds. See
[quote before dispatch](route-economics.md#1-quote-before-dispatch).

## If it's empty {: #empty}

**No budgets set** on the burn-down means no active key has a budget.
Choose **Set a budget**, or follow [set a budget](#set). A meter at $0
with traffic flowing usually means that traffic is unpriced.

## Related {: #related}

- [How ixway computes cost](how-ixway-computes-cost.md)
- [See what you spent](see-what-you-spent.md)
- [What ixway does not promise](what-ixway-does-not-promise.md)
