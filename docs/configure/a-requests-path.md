# A request's path

This page follows one proxied request from arrival to its stored record, in
the order the gateway handles it. Each step names the configuration that
governs it and links to the page that explains that configuration. The last
section lists what a change to each setting group affects downstream.

Everything up to the response runs on the request path, which never reads
Postgres. Keys, budgets, routing and settings resolve from in-memory tables
filled at boot and kept current as changes are saved. Everything durable is
written after the response, off the request path.

## Admission and the key {: #admission}
<!-- doc: summary="A request passes the node's overload valve, then key authentication, the body-size limit and the key's per-minute rate limits." keys="" keywords="admission shed overload 529 key authentication virtual key rate limit rpm tpm body size refused 429" access="" -->

1. **Overload valve.** Before the body is read, the node checks how many
   requests it is serving and how much observation work is pending. Over either
   limit it answers 529 with `retry-after`, and the request leaves no record.
   The limits are Instance settings (`gateway.admission.max_in_flight`, default
   10,000, and `gateway.admission.max_observe_pending`, default 20,000). See
   [instance](instance.md).
2. **Key.** The client key is authenticated. A revoked or unknown key is
   refused. The key decides almost everything after this point: its limits,
   budget, default routing profile, allowed profiles and whether its bodies may
   be stored. See [access](access.md).
3. **Body size.** The body is read up to `gateway.max_body_bytes` (default
   32 MiB). A larger body is refused.
4. **Rate limits.** The key's requests-per-minute and tokens-per-minute limits
   are checked, in fixed UTC-minute windows. They are counted per node and
   shared across the cluster in short intervals, so a cluster may overshoot a
   limit by a declared bound. A request over the limit is refused with 429 and
   recorded as **refused**: nothing is sent to a backend.

A project sets ceilings on the keys issued in it. A key's own limit
can only be tighter.

A key in an **observe-only** project is admitted exactly like any
other, and from here on nothing modifies its request: no routing default, no
prompt-cache controls, no compression and no response cache. Failover,
translation and the limits above still apply. See
[observe only](access.md#observe-only).

## Model-name resolution {: #model-name-resolution}
<!-- doc: summary="The model a client names resolves to a routing profile, a model alias, a routing policy default or the named model itself, in a fixed order." keys="" keywords="model name resolution routing profile intent alias default intent routing policy locked default explicit model passthrough allowed profiles unknown model" access="" -->

The `model` field resolves in this order. The first match wins.

1. **A routing profile** (an `intent` in the topology document), such as
   `ixway/frontier`. The client chose it.
2. **An intent mapping** the key has consented to, which sends a model name to
   a profile.
3. **A model alias.** An alias is the operator's decision about that exact
   name, so it outranks every default below. It lists models in order and runs
   no strategy.
4. **A routing policy default.** An enforced default
   (`default_intent_override`, formerly "locked") claims the request first;
   among enforced defaults the least specific wins.
   Otherwise the key's own default, then its person's, then the nearest unit's.
   The person is the one the key is bound to, never a client-asserted user.
5. **The model as named.** Every backend that serves that model name is a
   candidate. A provider prefix such as `anthropic:` narrows the candidates to
   that provider.

For a key in an observe-only project, steps 2 and 4 are skipped, an enforced
default included: the client's model is used as named. A profile or alias the
client names still applies (steps 1 and 3), and a profile's strategy only
records what it would have chosen.

Two rules guard step 4:

- A default naming a profile that does not exist is ignored. The client's model
  is routed instead, and the dangling default is reported by `mix ixway.audit`.
  It does not fall through to the next level.
- A default applies only to a model with a declared quality class.
  `routing.unknown_model` decides the rest: `fail_open` (the default) routes the
  model as named, and `known_only` refuses it with 404.

A key limited to a list of profiles may reach only those profiles. A request
that resolves to anything else, including a plain model name, is refused.

The response discloses the outcome: `x-ixway-resolved-model`,
`x-ixway-resolved-backend`, `x-ixway-resolution-reason` and
`x-ixway-decision-id`. See [routing policy](routing-policy.md) for the descent
and its overrides, and [routing profiles](routing-profiles.md) for profiles.

## Strategy, minimum quality and the requested tier {: #strategy-and-floor}
<!-- doc: summary="A profile filters its models by minimum quality and capability, its strategy ranks them in Shadow or Enforced mode, then cooldowns and the session pin apply." keys="" keywords="strategy shadow enforced minimum quality floor requested tier hint quality class capability holdout cooldown session pin budget declared order" access="" -->

For a routing profile, the router turns its models (in order) into a
candidate list:

1. **Constraints filter the models.** A model is excluded when it is below the
   profile's minimum quality, has no declared quality class while a minimum
   applies, lacks a capability the request needs (tools, vision), is not local
   under a local-only profile, or exceeds a cost ceiling. If nothing is left,
   the request is refused with `intent_constraints`. Quality classes are
   Light < Standard < Frontier, declared per model in Model specs. See
   [providers and models](providers-and-models.md).
2. **The requested tier.** When a routing policy default replaced the client's
   model, the class of the model the client asked for becomes a floor
   (`requested_tier: floor`, the default). Under `requested_tier: hint`, legal
   only with Enforced, the class is recorded and the strategy decides the tier.
3. **Holdout.** A session in the holdout is routed under the holdout policy for
   its whole life. Declare holdout in the complete topology document; there is
   no dedicated holdout editor. See [routing policy](routing-policy.md).

4. **Strategy.** The profile's strategy ranks the candidates. In **Shadow**
   (the default) the ranking is recorded and declared order is dispatched. In
   **Enforced** the ranking is dispatched. A strategy that declines, raises or
   times out leaves declared order in place. If the requested tier was a hint,
   its floor is put back and the decision records it.
5. **Cooldowns.** Transport failures and eligible transient HTTP failures can
   cool a backend for 15 seconds. Missing models, local pool exhaustion and
   policy refusals do not establish backend ill health. If every candidate is
   cooling, they are tried anyway, the one closest to recovery first.
6. **Session pin.** With the pin on (the default), every later request in a
   session goes to the model its first request used. A per-request strategy
   can act after the first request only with the pin off.

Then the key's **budget** is checked against recorded spend plus a preflight
estimate: body bytes divided by four for input and the supplied output cap.
Ordinary candidate estimates take the maximum; a captured economic decision
sums its candidate route price estimates. Missing prices or output caps leave parts
unestimated. Counters converge through peer deltas and reconciliation; in-flight
work and propagation add to estimate error. Budgets are soft, not reservations.
Windows are calendar-aligned UTC days, ISO weeks or months. See
[key limits](access.md#key-limits).

Gateway-wide overrides of strategy options (`routing.stage.*`) beat each
profile's own options; their rows carry "overrides profile option". See
[routing profiles](routing-profiles.md) and [judges and
experiments](judges-and-experiments.md) for strategies that call a judge.

## Prompt cache and compression {: #cache-and-compression}
<!-- doc: summary="Before dispatch the body may gain provider prompt-cache controls and, for a session on the compression arm, have large blocks folded." keys="" keywords="prompt cache compression request shaping session arm families forwarded body passthrough translation cache markers" access="" -->

The gateway now prepares the body it forwards. The client's own body is kept
as-is for identity and the session record; these steps change only what is
sent upstream.

1. **Prompt cache.** With `prompt_cache.enabled` on (default off) and accepted
   evidence for the provider, the gateway adds provider cache controls: cache
   markers for Anthropic, a cache key or explicit cache writes for OpenAI.
   Controls the client set itself are kept. Like compression, a session's arm
   is decided at its first request: turning the cache off applies at once, and
   turning it on reaches sessions that start afterwards.
2. **Compression** (request shaping, `Ixway.Shape`). With `shaping.enabled` on
   (default off), a session that names its own id is put on the compression arm
   at its first request and keeps that arm for its life. On the arm, large
   blocks such as tool results, diffs and JSON arrays are folded by the
   compression methods on the allowlist (`shaping.families`, empty by default).
   A block too large for a method is passed through unchanged. Turning
   compression off applies at once; turning it on or changing the methods
   reaches only sessions that start afterwards.

Compression applies only to bodies relayed in the client's own dialect. A
request translated to another dialect is re-encoded from the parsed request,
so its upstream never sees a compressed body, and settlement records that.
Requests without a client-named session, and token counts, are never
compressed. A key in an observe-only project gets neither step: its body goes
upstream as the client sent it, apart from removing ixway's own reasoning
markers. See [optimization](optimization.md).

## Dispatch, credentials and failover {: #dispatch}
<!-- doc: summary="Candidates are tried in order: response cache, capacity wait, credential, relay or translation, with failover only before the first content byte." keys="" keywords="dispatch failover credentials capacity waiting response cache semantic cache passthrough translation cooldown 429 5xx usage allowance subscription" access="" -->

On a managed install the host's usage allowance is checked here; a standalone
install has none. The candidates are then tried in order.

1. **Response cache.** With `semantic_cache.enabled` on (default off),
   an eligible stateless non-streaming request may reuse a fully matching
   response without an embedder. Current authority is rechecked before delivery.
   Similarity and streaming reuse remain separately gated. A key in an
   observe-only project neither reads nor fills it. See
   [response cache](optimization.md#semantic-cache).
2. **Capacity.** A backend with declared capacity (`routing.dispatch`) may make
   the request wait, briefly and within any latency target the request carries.
   See [routing policy](routing-policy.md).
3. **Credential.** Among the backend's enabled credentials that match the
   model, one is chosen by weighted round-robin. A credential reference that
   does not resolve skips the candidate. See [access](access.md) for the vault.
4. **Wire format.** A backend that speaks the client's dialect gets the body
   relayed. Any other backend gets a translated request.
5. **Failover.** A 429, 500, 502, 503, 504 or 529, or a connection failure,
   moves on to the next candidate and cools the backend for 15 seconds. A 404
   moves on without a cooldown, because a missing model says nothing about the
   backend's health. Failover happens only before the first content byte
   reaches the client. After that, a failure ends the response in-band.

When no candidate could be tried, the response names why.

## Response and streaming {: #response}
<!-- doc: summary="The response is relayed as it arrives; silent streams get keepalive comments, and resolution headers name what served the request." keys="" keywords="response streaming keepalive sse relay headers resolved model decision id in-band error" access="" -->

The response is relayed to the client as it arrives, with the resolution
headers from model-name resolution and `x-ixway-session-id`.

A streamed response that has nothing to send yet gets an SSE comment every
`gateway.stream_keepalive_ms` (default 20,000; 0 turns it off), so a proxy in
front does not close an idle connection. The first comment commits the 200.
Failover can still run after it, because no content has been sent, but any
later error reaches the client as an in-band error event rather than a status
code. See [instance](instance.md).

A request that ends early is still recorded with what was received.

## Settlement and pricing {: #settlement}
<!-- doc: summary="After the response, settlement records the request, prices it by its cost basis and compares it to the baseline; unpriced is never $0." keys="" keywords="settlement pricing price table override negotiated catalogue route tariff subscription unpriced counterfactual baseline savings ledger redaction" access="" -->

After the response, the request leaves the request path as one record. The
observation plane settles it: it redacts credentials from the bodies, records
the routing decision, and writes a row to the tamper-evident ledger.

Settlement prices the request by its cost basis:

1. A request served under a **subscription** costs what the subscription
   [pricing policy](pricing.md#undeclared-prices) says; by default it carries
   no per-request cost.
2. A self-hosted request whose cost would come from hardware stays
   **unpriced** until physical allocation is proven.
3. On routes that expect one, the **route price** captured when the request
   was routed prices it. A route expecting a route price without one stays unpriced.
4. Otherwise the **price table**: a backend-specific row first, then an exact
   model match. Among equally specific rows, a negotiated rate beats an
   override, which beats the provider's published catalogue.

A request no rule prices is **unpriced**. It is counted and left out of cost
totals. Standalone local providers with ordinary token billing are priced at
the input and output rates you declare; include power and hardware costs in
them. Without a declared rate, the local
[pricing policy](pricing.md#undeclared-prices) decides: $0.00 by default,
unpriced, or an estimated API equivalent. Missing usage and incomplete hardware
allocations stay unpriced.

Each request is also re-priced at the **baseline** model's rates, from its
actual usage. That **counterfactual** is the denominator of the savings
figures.

A price applies to requests that settle after it is saved. Settled rows are
never re-priced; an appended correction for a mispriced row is planned but not
built. See [pricing](pricing.md).

### What the provider reported serving {: #provider-reported}
<!-- doc: keywords="served model provider reported model version response id system fingerprint service tier request id conversation id translated response cache semantic cache" -->

Each request records three model names: the one the client asked for, the one
Ixway dispatched to, and the one the provider's own response named. The third
is read at settlement from bytes the provider wrote, with the response id it
minted, OpenAI's `system_fingerprint` and the service tier it reported. Each
value is stored as the provider sent it, at most 255 bytes, and never filled in
from the dispatched name.

A source says where each answer came from: **response** (the provider's bytes
named a model), **absent** (they named none, as a token count does),
**translated** (Ixway re-encoded the answer into the client's dialect, so the
model in those bytes is the client's own string), **response cache** (stored
as `semantic_cache`: an earlier answer was replayed and no call was made), **no response** (a gateway
error or a refusal), **unreadable**, or **capture** (filled later from a kept
raw capture). Rows settled before this was recorded have none.

The reported tier is recorded, not priced. The provider's request id header
(`request-id`, else `x-request-id`) is kept beside the row but is not part of
the ledger's tamper evidence: some servers echo a client's own id, and an echo
is dropped.

When an OpenAI Responses answer says it joined a conversation, the
conversation id it names (`conversation.id`) is recorded too, by the same rules:
only from the provider's own bytes, never from a translated or cached answer,
and never from a conversation the client sent. Like the request id it is kept
beside the row, outside the tamper evidence. Other dialects return no
provider-assigned conversation id.

## Capture, retention, labeling and intelligence {: #after-settlement}
<!-- doc: summary="Settled requests may keep their bodies, are swept by retention windows, and feed labeling, Ask and local intelligence in the background." keys="" keywords="capture raw capture bodies retention sweep forget content ledger labeling extraction ephemeral session summaries ask local intelligence fingerprints" access="" -->

- **Capture.** Request and response bodies are stored only when
  `gateway.raw_capture` is on (the default for new installations) and the key permits it.
  On the Keys & connections page, enable **Capture request content** when issuing a self-service key. Stored bodies are the redacted copies. Without
  capture, the gateway still records hashes, lengths, structure, usage and cost.
  See [data and privacy](data-and-privacy.md).
- **Retention.** A daily sweep applies the retention windows. Raw bodies are
  deleted after `retention.raw_capture_days` (default 30). Prompt text is
  blanked after `retention.forget_content_days` (default never), keeping every
  derived number. Ledger rows are deleted after `retention.ledger_days`
  (default never). A project's content tier and retention govern execution telemetry;
  gateway body capture uses the separate global/key controls.
- **Labeling.** With a labeling backend (`extract.backend`, default off),
  finished turns and tool calls are labeled in the background, and sessions
  are summarized. Traffic whose bodies are not stored is labeled from the bytes
  in memory. `extract.session_tier` and `extract.ephemeral` are on by default
  and turn those off by name. A remote labeling backend receives real prompt text.
  With the `self` backend, labeling calls ride this gateway on a labeling key
  and settle like any other traffic. See [intelligence](intelligence.md).
- **Ask and local intelligence.** Ask answers questions through the gateway
  with its own key and caps. Local intelligence computes fingerprints in the
  background and is never called on the request path. See
  [intelligence](intelligence.md).

## What a change affects {: #what-a-change-affects}
<!-- doc: summary="Each setting group, what changing it affects downstream, and whether it applies live or after restart." keys="" keywords="what a change affects downstream impact live restart applies when propagation effect" access="" -->

"Live" means the next request or job on every node uses the new value. No
saved change rewrites a settled request.

| Setting group | What it changes downstream | Applies |
|---|---|---|
| Topology: backends, models, aliases, routing profiles, Model specs declarations | Which names clients may send, the candidates each request can reach and `/v1/models`. A new backend's models need prices: refresh provider pricing after adding one | Live, as one validated document. Clients re-read their model list to see new names |
| Profile mode, strategy and pin | Shadow to Enforced changes what is dispatched, not only what is recorded. Pin on keeps sessions on their first model | Live |
| Routing policy defaults: key, person, unit, enforced | Which profile a plain model name routes through, for requests made after the change. History is never re-routed | Live. Person and unit defaults reach each node through a projection rebuilt on change and swept every 60 seconds |
| Gateway-wide routing (`routing.unknown_model`, `routing.stage.*`, `routing.classifier.*`) | Whether a default applies to an unclassified model; strategy options that beat every profile's own | Live |
| Key limits, budget and allowed profiles | Admission for that key only; refused requests are counted as refused | Live |
| Gateway limits (`gateway.max_body_bytes`, `gateway.admission.*`, `gateway.stream_keepalive_ms`) | Which requests are refused before or while the body is read; when a silent stream commits its 200 | Live |
| Compression (`shaping.*`) | The forwarded body of sessions on the compression arm | Off applies at once. On and method changes reach sessions that start afterwards |
| Prompt cache (`prompt_cache.*`) | Cache controls added to forwarded bodies | Off applies at once. On reaches sessions that start afterwards |
| Response cache (`semantic_cache.*`) | Whether a non-streaming request may be answered from a stored response | Live; exact stateless only in the gateway |
| Prices: overrides, catalogue refresh, price feeds | The cost of requests that settle afterwards | Live. Settled requests keep their price |
| Route prices (`pricing.tariffs`) | The cost of requests routed afterwards on routes with a route price | Live |
| Baseline (in the topology) | The counterfactual and savings of requests that settle afterwards | Live |
| Capture (`gateway.raw_capture`, `gateway.max_capture_bytes`) | Whether bodies of requests that settle afterwards are stored. Derived numbers do not change | Live |
| Retention (`retention.*`) | What the sweep deletes or blanks. A shorter window deletes older content at the next sweep | Next daily sweep |
| Labeling and Ask (`extract.*`, `ask.*`) | Which turns, calls and sessions get labels; whether Ask answers | Live |
| Local intelligence (most `intel.*`) | Fingerprinting and clustering in the background | After restart |
| Pipeline and pool sizing (`observe.batch_*`, `observe.processor_concurrency`, `execution.batch_size`, `execution.processor_concurrency`, `egress.pool_size`, `egress.pool_count`, `query.statement_timeout_ms`) | Throughput of settlement, telemetry export, upstream connections and queries | After restart |
| Job concurrency (`jobs.*`) | How many background jobs run per node. Running jobs are not preempted | Live |
| Browser session inactivity (`security.browser_session_idle_minutes`) | When idle browser sessions expire | Shorter timeouts apply to sessions on this policy. Longer timeouts apply at the next sign-in |
| Organization: units, people, memberships | Routing policy defaults and person-level reporting | Live, through the same projection as routing policy |

[How ixway is configured](how-ixway-is-configured.md#live-or-restart) explains
the restart tag. The [settings reference](settings-reference.md) gives every
setting's apply timing.
