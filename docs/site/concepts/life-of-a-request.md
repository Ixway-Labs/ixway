# Life of a request

A request passes through ixway in two halves: the gateway answers it from memory, then the observation plane records it. This page follows one request from your client to its ledger row and links the settings that govern each step.

{: diagram="request-path" alt="A request's path: authenticate, resolve the model, route, relay, then settle and analyse"}

## 1. Arrive and authenticate {: #admission}

The node first checks its own load. If it is overloaded, it answers with the
dialect's overloaded error (529 for Anthropic clients, 503 otherwise) and
`retry-after`. A shed request leaves no ledger row.

Next ixway authenticates your key. The key decides most of what follows: its
limits, budget, default routing profile, allowed profiles and whether bodies
may be stored. A request over the key's rate limit is refused with 429, and nothing reaches
a provider. The refusal is recorded at most once a minute per key and reason.

Settings: [admission and the key](a-requests-path.md#admission).

## 2. Resolve the model name {: #resolve}

The `model` your client sent is resolved to a target. ixway checks, in order,
for a routing profile such as `ixway/auto`, an intent mapping, a model alias,
a routing policy default, and finally the model as named. The first match
wins.

This is how an operator can steer a plain model name without changing any
client. The response headers `x-ixway-resolved-model` and
`x-ixway-resolution-reason` say what happened.

Settings: [model-name resolution](a-requests-path.md#model-name-resolution).

## 3. Choose a target {: #route}

For a routing profile, constraints filter the candidate models first: minimum
quality, capabilities, location and cost. The profile's strategy then ranks
what is left. In **Shadow** mode the ranking is only recorded; in
**Enforced** mode it decides the order. A session pin keeps a session on the
model its first request used.

Then the key's budget is checked against recorded spend plus an estimate for
this request.

Settings: [strategy, minimum quality and the requested tier](a-requests-path.md#strategy-and-floor).

## 4. Relay {: #relay}

ixway prepares the body it forwards. If you turned them on, it adds
prompt-cache controls and compresses large blocks. Your original body is kept
for the record.

It then tries the candidates in order. For each one it picks a credential and
either relays your bytes unchanged or translates them, depending on the
provider's dialect. A 429, 500, 502, 503, 504 or 529, or a connection
failure, moves on to the next candidate, but only before the first content
byte reaches your client. After that, an error arrives in the stream itself.

The response streams back as it arrives, with `x-ixway-request-id` and
`x-ixway-receipt-url` for looking the request up later.

Settings: [prompt cache and compression](a-requests-path.md#cache-and-compression),
[dispatch](a-requests-path.md#dispatch) and [response](a-requests-path.md#response).

## 5. Settle {: #settle}

When the response ends, the request leaves the gateway as one in-memory
record. The observation plane settles it: it redacts credentials, hashes the
bytes it will store, records the routing decision and writes one
tamper-evident ledger row.

Settlement also prices the request from the usage the provider reported. A
request no rule can price is **unpriced**, which is never $0. ixway also
prices the same usage at the baseline model to give a counterfactual for
savings.

Settings: [settlement and pricing](a-requests-path.md#settlement) and
[pricing](pricing.md#unpriced).

## 6. Analyse {: #analyse}

Once storage completes, background jobs pick the request up. They place it
in its thread and session, attribute its spend and measure waste and cache
use. With a labeling backend configured, turns and sessions also get labels
describing what the work was for. Efficiency findings come later, from
scheduled scans over this data.

Retention windows later delete stored bodies and can blank prompt text. The
ledger row and its numbers stay unless you set a ledger window.

Settings: [capture, retention, labeling and intelligence](a-requests-path.md#after-settlement).

## Related {: #related}

- [How ixway works](how-ixway-works.md)
- [What ixway does not promise](what-ixway-does-not-promise.md)
- [A request's path](a-requests-path.md), including
  [what a change affects](a-requests-path.md#what-a-change-affects)
- [Routing profiles](routing-profiles.md)
- [Data and privacy](data-and-privacy.md)
- [Route economics](route-economics.md) for quotes and receipts
