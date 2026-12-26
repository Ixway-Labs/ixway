# What ixway does not promise

Some guarantees look natural for a gateway but are deliberately not made. Each item below states the limit in a sentence or two and links the page that owns it.

## The list {: #list}

- **A budget is approximate, not a hard ceiling.** ixway checks recorded
  spend plus an estimate; missing prices, concurrent requests and other nodes
  can overshoot it. See [key limits](access.md#key-limits). For a hard
  per-request ceiling, send `x-ixway-max-cost-usd` with a quote; see
  [quote before dispatch](route-economics.md#1-quote-before-dispatch).
- **An unpriced request is not $0.** It is counted beside cost totals and
  left out of them, never added as zero. See
  [unpriced is never $0](pricing.md#unpriced).
- **A settled receipt is not necessarily a priced one.** `state: settled`
  means the ledger row exists; `cost.state` says whether the price is known,
  estimated, partial or unknown. See
  [reconcile after dispatch](route-economics.md#2-reconcile-after-dispatch).
- **A successful relay does not prove the request was recorded.** Observation
  runs in memory after the response, and overload or a crash can lose it
  before the ledger row is written. See the
  [observation queue](instance.md#observation-queue) and
  [what ixway keeps](data-and-privacy.md#what-is-kept).
- **A session pin holds only on one node.** Pins live in each node's memory,
  so a session sent to another node can move to a different model. See
  [session pins are node-local](deployment-and-clustering.md#session-pins).
- **Projects that share a provider credential share its account.** Ixway
  refuses to continue a stored OpenAI response for another project when it
  knows who created it. It does not cover conversations, files, vector stores
  or ids it does not know. See
  [projects that share a credential](api.md#stored-state-between-projects).
- **Recommendations and findings never apply themselves.** Findings,
  strategy rankings in Shadow mode and MCP plans are evidence for you to act
  on; a plan changes nothing until you approve it. See
  [set up from your coding harness](coding-harness-mcp.md).
- **An estimate is never an invoice.** Quotes estimate from request size;
  receipts, API-equivalent figures and savings price provider-reported usage.
  None of them is your provider's bill, and every receipt says
  `invoice_verified: false`. To compare with what you were billed, see
  [reconciling against an invoice](pricing.md#reconcile).

## Related {: #related}

- [How ixway works](how-ixway-works.md)
- [Life of a request](life-of-a-request.md)
- [Deployment and clustering](deployment-and-clustering.md)
- [Pricing](pricing.md)
- [Route economics](route-economics.md)
