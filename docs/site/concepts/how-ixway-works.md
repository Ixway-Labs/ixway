# How ixway works

ixway is a gateway that sits between your clients and the models they call. It relays each request from memory, then records, prices and analyses it after the response.

## The gateway {: #gateway}

You point a client at ixway by changing its base URL and its key. ixway then
authenticates the key, applies its limits, picks a target model and relays
the request. One installation serves one organization, on one host or a
cluster. Everything ixway does happens either before the response or after it.

## Two planes {: #two-planes}

{: diagram="two-planes" alt="The request plane relays from memory; the observation plane records and analyses after the response"}

| | Request plane | Observation plane |
|---|---|---|
| Runs | While the client waits | After the response |
| Does | Admission, model-name resolution, routing, relay | Settlement, pricing, the ledger, then background analysis |
| Reads | In-memory snapshots of keys, budgets, routing and settings | Postgres |
| Writes | Nothing durable | The ledger row, stored content, threads, labels, findings |

The **request plane** never queries the database. Each node keeps snapshots
in memory, refreshed off the request path, and saved changes reach every
node.

The **observation plane** starts when the response ends. Settlement redacts
credentials, hashes the bytes it will store, prices the request and writes
one tamper-evident ledger row. Background jobs then build threads, sessions,
attribution and findings from what was stored. Labels come from stored text
or, with capture off, from the request's bytes in memory.

### What follows from the split {: #consequences}

- **Data appears after traffic.** At the default batch settings a ledger row
  is written within about a second: the writer flushes every 20 requests or
  200 ms. Labels and findings arrive later, at the pace of background jobs.
- **Budgets are checked against recorded spend.** Spend still settling is
  not yet counted, so a budget is soft. See [key limits](access.md#key-limits).
- **A relayed response is not a stored record.** Observation runs in memory
  first; overload or a crash can lose it. See the
  [observation queue](instance.md#observation-queue).
- **The database still matters to uptime.** Key authority lapses about a
  minute after its last refresh from Postgres, and an observation backlog can
  make a node shed new requests. See [overload admission](instance.md#admission).

## Dialects {: #dialects}

A *dialect* is the wire format a client speaks. ixway accepts these:

| Dialect | Endpoint |
|---|---|
| Anthropic Messages | `/v1/messages`, `/v1/messages/count_tokens` |
| OpenAI Chat Completions | `/v1/chat/completions` |
| OpenAI Responses (Codex) | `/v1/responses` |
| OpenAI Completions (legacy) | `/v1/completions` |
| OpenAI Embeddings | `/v1/embeddings` |
| Gemini API | `/v1beta/models/<MODEL>:generateContent`, `:streamGenerateContent`, `:countTokens` |

`<MODEL>` is the model id the Gemini client puts in the path.

When the target speaks the client's dialect, ixway relays the bytes
unchanged: **passthrough**. Provider extensions, signatures, system-block
order and prompt-cache prefixes survive. When the dialects differ, ixway
**translates**: it parses the request, sends it in the target's format and
re-encodes the answer. Content the target cannot carry is dropped, and each
loss is recorded. Completions and Embeddings are passthrough only.

ixway changes a forwarded body only for named reasons: the model it routed
to, optional prompt-cache controls and compression, a model's reasoning
default, and removing its own reasoning markers. Stream keepalives are
comments on the client connection, never provider content. See
[transport and dialects](providers-and-models.md#transport-and-dialects).

## Providers, models and the catalogue {: #providers-and-models}

A **provider** is one connection to something that serves models: a cloud
API, a subscription account or a local engine. Code and the topology call it
a *backend*. The same weights at two endpoints are two providers, each with
its own price, health and capacity. You add them under
**Gateway › Providers & Models** and watch their health on
**Gateway › Providers**.

Each model carries **Model specs**. The most important is its **quality
class**: Light, Standard or Frontier. A quality class is your declaration,
not a benchmark. Routing rules that set a minimum quality skip a model with
no class. See [models and quality classes](providers-and-models.md#models-and-quality-classes).

The **catalogue** is model metadata and published prices bundled with ixway
(`llm_db`). It fills in model lists and the lowest-precedence price rows. A
catalogue rate is a published price, not your negotiated one. See
[the price table](pricing.md#price-table).

Providers, models, aliases and routing profiles live in one validated
document, the **topology**. It is saved and published as a whole, so a
partial edit never reaches traffic. See
[the topology document](how-ixway-is-configured.md#topology).

## Related {: #related}

- [Life of a request](life-of-a-request.md)
- [Deployment and clustering](deployment-and-clustering.md)
- [What ixway does not promise](what-ixway-does-not-promise.md)
- [A request's path](a-requests-path.md)
- [Providers and models](providers-and-models.md)
- [How ixway is configured](how-ixway-is-configured.md)
