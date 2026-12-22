# Find waste

The **Waste** page prices what was paid for and thrown away: context re-sent
on every turn, tool definitions no response used, and output a client
discarded. Open **Organization › Money › Spend › Waste** (`/waste`).

**Who can do this:** an organization-wide account that reads aggregates:
Owner, Operator, Finance, Leader or Security admin.

**What you need first:** derived traffic, which appears minutes after a
request settles, with recorded price lines. See
[why is this page empty](why-is-this-page-empty.md).

> #### Waste is not all avoidable {: .info}
>
> The **Waste** total includes replay the provider served from its cache at
> the cache-read rate. That part is the cache doing its job. Read the parts
> before treating the total as money you can recover.

<figure class="ix-shot"><img class="ix-shot-light" src="images/waste-tiles-breakdown-light.webp" alt="The Waste page for the last 7 days: the Waste tile with its priced total and the Replay share of input tile, and below them the Waste by cause panel charting the components of known waste spend." width="1440" loading="lazy"><img class="ix-shot-dark" src="images/waste-tiles-breakdown-dark.webp" alt="The Waste page for the last 7 days: the Waste tile with its priced total and the Replay share of input tile, and below them the Waste by cause panel charting the components of known waste spend." width="1440" loading="lazy"></figure>

## The partition {: #partition}

Every figure is a named part of one identity, so nothing is counted twice.
The collapsed **Billed input accounting** section shows it.

```text
billed input  = attributable + replay
replay        = served from cache + replay above cache-read rate
attributable  includes unused tool definitions
billed output includes discarded output
```

- **Replay** is input re-sent that the session had already sent.
- **served from cache** is replay billed at the cache-read rate. **replay
  above cache-read rate** is replay billed at a write or uncached rate.
  Cache reads are allocated first.
- **Unused tool definitions** are tool definitions attributed to a request
  whose response called no tool.
- **Discarded output** is output generated and billed on an interrupted
  stream.

## Read the tiles {: #tiles}

| Tile | Meaning |
|---|---|
| **Waste** | Cache-served replay + replay above cache-read + unused tool definitions + discarded output |
| **Replay share of input** | Replay tokens as a share of billed input tokens |
| **Replay above cache-read** | Replay billed at write or uncached rates, on hits and cold starts too. Opens those requests |
| **Discarded output** | Output cost of interrupted requests that reported an output count. Opens the interrupted requests |

### How cache reads are counted {: #cache-reads}

Replay served from the provider's cache **is counted in Waste**, whatever
rate it was billed at. The tile's info reads only "Replay + unused tool
definitions + discarded output"; the **served from cache** row's info says
"The cache doing its job." So a well-cached agent still shows a large
**Waste** figure. That part is rarely actionable: chat APIs re-send context
by design.

## What you can act on {: #actionable}

| Part | What to try |
|---|---|
| **Replay above cache-read** | Read **Cache misses** for the cause first |
| **Unused tool definitions** | Send fewer tools to requests that do not need them |
| **Discarded output** | Find why clients interrupt streams: timeouts, cancellations, retries |
| Cache-served replay | Usually nothing |

### Cache misses {: #cache-misses}

**Cache misses** splits replay above the cache-read rate by cache class,
with **Requests**, **Cache-write tokens** and **Replay overpay**. All six
classes always show, and each row opens its requests.

| Class | Meaning |
|---|---|
| **hit** | The cached prefix read back what the previous turn wrote |
| **cold start** | First write of a prefix; nothing cached yet to read |
| **ttl expiry** | The cached prefix expired before this turn arrived |
| **prefix change** | Content before a breakpoint changed since the last turn |
| **uncached** | No breakpoints, or the provider cached nothing |
| **unknown** | The outcome cannot be inferred from reported usage |

Only **ttl expiry** is evidence for a longer cache lifetime, and a one-hour
write costs more; see [Anthropic cache placement](optimization.md#anthropic-placement).
**prefix change** points at a client editing early context. **uncached** is
where cache markers can help; see [understand prompt caching](prompt-caching.md).

## The other panels {: #panels}

- **Work done twice** counts byte-identical tool calls and the tokens they
  re-sent. It is not added to **Waste** again. **Repetition →** opens the
  [full report](find-work-to-automate.md#work-done-twice) on **Recurring
  work**'s **Repeats** method.
- **Tokens paid for and discarded** counts interrupted requests in tokens:
  **Prompt sent**, **Output generated** and, when any, **Output, never
  counted**. The prompt count is ixway's local tokenizer estimate, never
  priced.

## How waste is priced {: #pricing}

Waste uses the price lines recorded on each request, never a fresh lookup.
For the [pricing policy](pricing.md#undeclared-prices), that means:

- A request costed $0.00 by policy, local or subscription, adds $0.00 of
  waste.
- A policy estimate adds estimated dollars, and **Waste** says how much
  under its total: **incl. $X estimated, not billed**, with how many
  requests were at $0.00 by pricing policy.
- A subscription request settled at $0.00 by policy before this release keeps
  its waste unpriced until its waste is derived again.

A banner above the tiles counts requests whose waste cannot be priced, such
as those settled before price lines were recorded, interrupted streams that
never reported their output, and unpriced models. Their waste is unknown,
not zero.

## If it's empty {: #empty}

- **No figures:** no derived traffic in the window yet.
- **The unpriced banner covers most requests:** the traffic predates price
  lines, or its models have no price. See
  [fix unpriced requests](fix-unpriced-requests.md).

## Related {: #related}

- [Understand prompt caching](prompt-caching.md)
- [Find work to automate](find-work-to-automate.md)
- [Review efficiency findings](efficiency-findings.md)
- [How ixway computes cost](how-ixway-computes-cost.md)
