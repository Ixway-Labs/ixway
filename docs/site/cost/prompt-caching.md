# Understand prompt caching

The **Prompt cache** page shows whether provider caching works on your
traffic, what cache reads and writes cost, and what ixway changes to help.
Open **Organization › Money › Spend › Prompt cache**
(`/cache`).

**Who can do this:** an organization-wide account that reads aggregates:
Owner, Operator, Finance, Leader or Security admin.

**What you need first:** traffic through a provider that reports cache usage.
See [why is this page empty](why-is-this-page-empty.md).

<figure class="ix-shot"><img class="ix-shot-light" src="images/prompt-cache-activity-spend-light.webp" alt="The Prompt cache page&#x27;s Cache activity and spend panel, by backend over 7 days: Requests with a cache read and Unpriced requests above a table of cache read and write tokens and their spend per backend and model." width="1200" loading="lazy"><img class="ix-shot-dark" src="images/prompt-cache-activity-spend-dark.webp" alt="The Prompt cache page&#x27;s Cache activity and spend panel, by backend over 7 days: Requests with a cache read and Unpriced requests above a table of cache read and write tokens and their spend per backend and model." width="1200" loading="lazy"></figure>

## How provider caching works {: #how-it-works}

A provider can cache the start of a prompt. A later request that begins with
the same bytes reads it from the cache, well below the ordinary input rate.
Writing an entry costs more than ordinary input. The provider decides what
it caches; ixway reports what it said. This page shows what reads and
writes cost, never a "saved" figure.

## Cache activity and spend {: #activity}

The coverage line comes first:

- **Requests with a cache read**: requests that read at least one cached
  token.
- **Unpriced requests**: requests with no known cost, whatever the reason.
  Subscription requests count here unless a
  [pricing policy](pricing.md#undeclared-prices) costs subscriptions.

The table has one row per backend, model, client format and cost basis.
**Client format / priced by** names the API the client spoke and the basis.
**Tokens read** and the three write columns (**Tokens written (default
lifetime)**, **Written, 5 min**, **Written, 1 hour**) are what the provider
reported. **Spend on reads** and **Spend on writes** are their cost. A row
costed $0.00 by policy shows $0.00. A row of policy estimates shows the
estimate in these columns, marked only by its basis in **priced by**.

Healthy caching shows reads well above writes; a write never read costs
more than plain input. For which misses cost money, see
[cache misses](find-waste.md#cache-misses).

## Subscription API equivalent {: #subscription-api-equivalent}

> #### An illustration, not a charge or a saving {: .info}
>
> This panel prices subscription requests' reported tokens at API catalogue
> rates. It is not billed spend, not a share of the subscription fee and not
> a saving.

Rows group by **Workflow / version** and **Serving backend / model**, with
**Requests priced**, tokens, the **API equivalent** and **Per priced
request**. **Token rates and tiers** shows the rates used.

- **Priced** counts complete, successful requests that could be priced.
- **Reported cache fields** counts those that reported cache usage. A missing
  cache field is not a measured zero.
- The panel re-prices whole groups from the installed catalogue on every
  read, so a catalogue update can change past amounts.

If **Subscription requests** is **Estimated API spend**, each request also
settles with its own estimate, fixed at settlement. The two can differ.

To compare workflow versions, send `x-ixway-workflow` and
`x-ixway-workflow-version` with each request; see
[correlate model calls](execution-observability.md#4-correlate-model-calls).
Compare versions with similar coverage and task mix.

## Caching controls {: #controls}

This collapsed section shows the **Cache controls** in force:

| Control | Shows |
|---|---|
| **Anthropic cache markers** | **Status**, **Mode**, **Lifetime** and **Marker limit** |
| **OpenAI and Codex** | **Session cache key** (older models) and **Explicit placement** (GPT-5.6 and later, Responses) |
| **Cache-aware routing** | "Observe only. Routing is unchanged." |

"Held back until real traffic shows it helps" means a control is on but
waits for evidence. A client's own cache key or markers always win. Codex
subscription requests are never changed.

## Change the cache controls {: #change}

1. In **Caching controls**, under **Anthropic cache markers**, choose
   **Configure →**. It opens **Gateway › Optimization › Caching**.
2. Change the controls. Each is explained in
   [prompt cache](optimization.md#prompt-cache),
   [Anthropic cache placement](optimization.md#anthropic-placement) and
   [OpenAI cache controls](optimization.md#openai-cache-controls).
3. **Check:** after a day of traffic, **Tokens read** rises on the affected
   backend and writes stay well below reads.

Changing them needs Owner or Operator.

## If it's empty {: #empty}

- **No rows:** no traffic in the window.
- **Reported cache use is low:** the client or provider omits cache fields.
- **No subscription rows:** no subscription traffic in the window.

## Related {: #related}

- [How ixway computes cost](how-ixway-computes-cost.md)
- [Subscription pooling](subscription-pooling.md)
