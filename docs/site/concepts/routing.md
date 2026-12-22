# Routing

ixway decides which model serves each request from the model name the client
sends and the rules you set. Routing profiles hold models and a strategy for
ranking them; routing policy decides which profile a plain model name uses.

## How a model name resolves {: #resolution}

The `model` field of a request resolves in this order. The first match wins.

1. **A routing profile** the client named, such as `ixway/auto`.
2. **An intent mapping** the key has consented to.
3. **A model alias:** the operator's ordered list of models for that exact
   name, with no strategy.
4. **A routing policy default** from the key, its person, their units, the
   project or the organization.
5. **The model as named.** Every provider that serves it is a candidate.

Observe-only projects skip steps 2 and 4. A key limited to selected profiles
is refused when the request resolves to anything else. Response headers such
as `x-ixway-resolution-reason`, and the request's **Routing** tab, show the
outcome. See [model-name resolution](a-requests-path.md#model-name-resolution).

### Routing policy {: #routing-policy}

Routing policy steers a harness that always sends a fixed name, such as
`claude-sonnet-5`, without reconfiguring it. The nearest default wins, but
an **enforced** default claims every key beneath it, and among enforced
defaults the least specific wins. Policy follows the person the key is bound
to, never an asserted user. See [routing policy](routing-policy.md#descent).

## Routing profiles {: #profiles}

A **routing profile** is a model name ixway owns, written `ixway/<name>` or
`claude-ixway-<name>`. It holds **models** in the order you want them tried,
a **minimum quality**, a **strategy** and its **mode**, an optional
**session pin** and optional hard limits on location, latency and price.

Each model carries a **quality class** you declare: Light, Standard or
Frontier. ixway first drops candidates below the minimum quality, lacking a
needed capability, over a limit, not ready or too small for the request.
What remains, in your order, is the **declared order**. When a policy default
turns a plain model name into a profile, the named model's class becomes a
floor; see [the requested tier](routing-profiles.md#requested-tier).

The session pin keeps a session on its first model so the provider's prompt
cache stays warm. With it on, a strategy acts only on a session's first
request. Project admins can also [build profiles](access.md#built-profiles),
which send declared order with no strategy.

## Shadow and Enforced {: #shadow-and-enforced}

| Mode | What is sent | Use it to |
|---|---|---|
| **Shadow** | Declared order; the strategy's ranking is only recorded | Measure a strategy before trusting it |
| **Enforced** | The strategy's ranking | Let the strategy change traffic |

A strategy only reorders; it never adds a model a filter dropped. One that
fails or lacks what it needs falls back to declared order, silently, so an
Enforced profile can decide almost nothing. The profile page shows its last
seven days of decisions and flags such a profile. See
[when a strategy cannot decide](routing-profiles.md#when-a-strategy-declines).
**Draft replay** shows where recorded requests would have gone and what they
would have cost, never whether the answers would have been as good.

## Strategies {: #strategies}

| Strategy | Decides from |
|---|---|
| [Stage](routing-strategy-stage.md) | The request's own tool history; calls no model |
| [System One](routing-strategy-system-one.md) | A judge's background verdicts on earlier requests in the session |
| [Classifier](routing-strategy-classifier.md) | A judge's forecast, once per session, of whether the cheaper class can finish |
| [Capability](routing-strategy-capability.md) | Published benchmark scores for the kind of work |
| [Economic](routing-strategy-economic.md) | Cost with waiting time priced in |
| [Task intent](routing-strategy-task-intent.md) | The kind of work, from a header, a subagent signal or a judge |

System One, Classifier, Task intent and Escalation are experimental: shipped,
but not recommended to enforce until Shadow evidence on your traffic supports
them. The other strategies are in
[routing profiles](routing-profiles.md#strategies-request).

## Failover and fallback {: #failover-and-fallback}

**Failover** is always on: a rate limit, server error, overload or
connection failure moves the request to the next candidate. **Fallback
models**, set per profile, catch a safety refusal or an unavailable provider
and try a reserved model once. Both act only before the first content byte
reaches the client; after that, a failure ends the stream in-band. A refused
answer can still be billed, so the combined cost stays unpriced until every
attempt is allocated. See [fallback models](routing-profiles.md#fallback-models).

## Judges {: #judges}

A **judge** is a model ixway calls to inform routing: System One, the
classifier judge, the escalation judge and Task intent's judge. Each call is
a paid, ledgered gateway request, netted before any saving is computed.
Judges read only sessions the client named, never private traffic.

Most judges run after the response, so their verdict reaches a later
request. A Classifier or Task intent profile set to judge before the first
request makes the client wait, up to the judge's timeout. See
[judges and experiments](judges-and-experiments.md#judges).

## Subscription pools {: #subscription-pools}

A **subscription pool** is a profile whose members are subscription accounts
you hold. It spreads requests round-robin or toward the account with the
most allowance left, and offers only models every member serves. Quota
readings are thresholds, not reservations. Each provider's terms decide
whether this use is allowed; ixway does not check. See
[subscription pools](subscription-pooling.md) and [pricing](pricing.md).

## Related {: #related}

- [Routing profiles](routing-profiles.md)
- [Routing policy](routing-policy.md)
- [Judges and experiments](judges-and-experiments.md)
- [A request's path](a-requests-path.md)
- [Glossary](glossary.md#routing-terms)
