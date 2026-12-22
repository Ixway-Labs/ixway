# Providers and models

A provider is a connection to something that serves models. In the code and the
topology document it is a *backend* (`Ixway.Gateway.Backend`). Every backend,
its models, its credentials and its transport live in one document, the gateway
topology. That document is saved, validated and published as a whole; see
[the instance page](instance.md) for how it is stored, imported and exported.

The same weights served at two endpoints are two backends. Each has its own
capabilities, price, health and capacity.

For a private model or credential used by labeling, routing or Ask, open
[Ixway Intelligence](intelligence.md#connections). An existing gateway provider
can also supply those features.

Under **Gateway → Providers & Models**, open **Subscription Management** for
account sign-in, subscription connections and individual allowances. Open
**Subscription Pools** to group accounts and control which keys can use them. **Local
Providers** holds your connected inference engines, served models, hardware
settings and measurements. **Cloud Providers** holds hosted endpoints and
connections whose location has yet to be specified. **Backends** shows live health and capacity.

## Provider types {: #provider-types}
<!-- doc: summary="What a backend is: a logical provider, an optional wire dialect, an engine, and the models it serves." keys="" keywords="backend provider connection engine custom endpoint reqllm llm_db catalogue provider_options" access="configure_gateway" -->

A backend states up to three independent things:

| Field | What it decides |
|---|---|
| `provider` | The logical provider: routing, pricing and catalogue identity. Any provider in the installed ReqLLM build is accepted, plus the catalogue-only OpenAI-compatible hosts ixway registers itself (below). |
| `dialect` | The raw wire format the endpoint speaks, if any: `anthropic`, `openai_chat` or `responses`. Shown as API format. |
| `engine` | The runtime behind the endpoint: `cloud` (the default), `ollama`, `vllm`, `sglang`, `llamacpp`, `trt_llm`, `local`, `bedrock` or `vertex`. |

The common shapes are:

- **A native provider.** `provider` set, no `dialect`. Every request goes
  through ReqLLM's provider adapter, which owns the endpoint, the wire format and
  the provider's authentication. Google, Amazon Bedrock and Vertex are this
  shape.
- **A provider with a raw dialect.** Both set. A client that already speaks the
  dialect is relayed byte for byte; other clients are translated. Anthropic and
  the OpenAI API are usually this shape.
- **A custom endpoint.** `dialect` and `base_url`, no `provider`. Use it for a
  local engine or a compatible gateway. A custom endpoint has no catalogue to
  follow and no pricing identity: it serves only the model ids it lists. Its
  usage stays unpriced until a price is declared, unless it is a local engine,
  whose undeclared tokens cost what the
  [local pricing policy](pricing.md#undeclared-prices) says.

A provider ID from the bundled catalogue can supply model discovery and
pricing for an explicit endpoint and wire format. For example, the DeepInfra
preset selects OpenAI Chat at its hosted API. For a native backend without a
dedicated adapter, ReqLLM reads the catalogue's per-model execution contract.
The selected operation and streaming mode must be supported by that model.

Provider-specific options, such as a Vertex project or a Bedrock region, go in
`provider_options`. The gateway keeps `api_key`, `base_url`, `receive_timeout`
and `max_retries` for itself, so those cannot be set there. A value can be read
from an environment variable with `{"$env": "NAME"}`; like a provider
credential, `NAME` cannot be one of Ixway's own variables (`SECRET_KEY_BASE`,
`DATABASE_URL`, `IXWAY_*` settings and the like), and a topology naming one is
refused when saved. A backend's stored secret must be stored for the
**provider** purpose.

`transport_provider` is a narrow escape hatch. It selects a verified
compatible encoder for a provider whose native adapter is unsuitable, while
`provider` stays the routing and pricing identity. The deployment guide names
the current case.

`priority` (default 100, lower first) orders backends that serve the same
model.
`receive_timeout_ms` overrides the per-chunk idle guard for one backend. The
guard is silence between chunks, not a wall-clock deadline; the default is 600
seconds.

## Adding a provider {: #adding-a-provider}
<!-- doc: summary="What adding a provider checks and writes: the credential, the model list, a class per model and the catalogue prices, all at once." keys="" keywords="add provider wizard connection check discovery will write prices catalogue seed refusal credential" access="configure_gateway" -->

A provider kind presets the provider, wire dialect, engine, location and
credential type together, so Anthropic, OpenAI, OpenRouter, Bedrock, Vertex,
Ollama, vLLM and OpenAI-compatible endpoints each start from fields that work.
**More providers** lists the hosted OpenAI-compatible APIs (Groq, DeepSeek,
xAI, Mistral, Together, Gemini, Bedrock and Azure API keys, and others); each
also fills the endpoint's API prefix and the conventional environment
variable for its key.
Anything a preset leaves out is edited on the provider afterwards; a ChatGPT
subscription is added as a [ChatGPT connection](#chatgpt-connections) instead.

Nothing is written until the last step. Before it:

- **The credential is checked** with the same rules a save uses. A missing
  key, a key pasted with a `Bearer` prefix or an unknown saved credential is
  refused on its own field, and nothing is stored.
- **The model list is read** with that credential, through discovery (see
  [models](#models-and-quality-classes)). It sends no inference request. A
  provider that lists nothing can still be added with typed model ids.
- **Hosted providers follow the catalogue by default.** Choose specific models
  to limit a connection to a fixed selection. An unlisted or retired ID in
  that selection needs confirmation from the authenticated provider list.
- **A quality class is suggested** per model from published benchmark
  percentiles when a capability source is enabled. It is only a suggestion;
  the class saved is the one chosen.
- **Prices are read** from the active catalogue the way the pricing refresh
  reads them (`Ixway.Pricing.Seeder`). A model whose catalogue price carries
  fees or conditions the price table cannot hold stays unpriced, with the
  reason, never $0. Loading them needs `configure_pricing`.

Save then writes the provider, its encrypted credential, its enabled models and
their classes as one topology revision, and loads the prices scoped to that
provider. No routing profile changes: a new model joins a profile only when it
is added to one.

### Labels {: #provider-labels}
<!-- doc: keywords="label name rename display name provider backend id codex subscription chatgpt account distinguish" -->

A provider's **ID** never changes after it is added: routing profiles, prices,
request history and metrics all name the provider by it. To tell providers
apart, give one a **Label** in its editor (Edit, or Edit label on a ChatGPT
connection). The label is shown first wherever a provider is named, with the
ID beside it in small mono text: the providers and models tables, Model specs,
routing profile targets, Pricing, the route inspector, requests and Gateway ›
Providers. Settings search and the models filter match labels as well as IDs.

A ChatGPT connection with no label is named by its signed-in account: the name
the account was given when it was connected, and its plan. Nothing secret is
read for this.

A label is presentation only. Changing it saves the topology like any provider
edit, but it re-qualifies nothing, does not change a backend's deployment
identity, and does not make other staged changes stale. It is at most 80
characters.

## Transport and dialects {: #transport-and-dialects}
<!-- doc: summary="When a request is relayed byte for byte, when ReqLLM translates it, and what translation drops." keys="" keywords="passthrough translation dialect wire_protocol reqllm finch responses chat completions anthropic messages translation loss" access="configure_gateway" -->

ixway accepts six ingress dialects. Anthropic Messages, OpenAI Chat
Completions and OpenAI Responses are the conversational dialects. The Gemini
API (`/v1beta/models/...`) is described under
[Gemini API and Gemini CLI](#gemini-ingress). Legacy OpenAI Completions
(`/v1/completions`) and OpenAI Embeddings (`/v1/embeddings`) are
passthrough-only: only a backend whose dialect is `openai_chat` serves them,
and any other candidate is skipped (see [Embeddings](#embeddings)).

For each request ixway picks one of two egress paths:

- **Passthrough.** The client's dialect matches the backend's `dialect`. The
  body goes out over ixway's own HTTP/1 pool unchanged and the response is
  relayed as it arrives.
- **Translation.** The dialects differ, or the backend declares no dialect.
  The body is parsed, sent through the backend's ReqLLM provider, and the
  response is re-encoded in the client's dialect.

Translation keeps text, system prompts and the whole tool round trip, so an
agent loop works across a translated backend. Image, document and thinking
blocks are dropped, and each drop emits a `translation_loss` telemetry event.
Reasoning the model returns is relayed in the client's own reasoning
container, marked so that ixway can strip it when the client replays it.

Translation also changes what other features can do. Compression rewrites only
passthrough bodies, so a translated request records that shaping was not
applied (see [optimization](optimization.md)). Translated requests use a
separate connection pool, described on [the instance page](instance.md).

Responses traffic to Codex, or to a provider's native Responses endpoint, keeps
its native items in both directions.

**The OpenAI Chat pin.** A backend with `dialect: openai_chat` is pinned to the
Chat Completions endpoint when it is translated. Without the pin,
ReqLLM's model catalogue chooses the endpoint, and an entry that prefers the
Responses API would send `/v1/responses` to a server that only accepts
`/v1/chat/completions`. The same pin applies when `transport_provider` is
`openai` for an OpenAI provider, and a Responses backend reached through the
OpenAI encoder is pinned to the Responses endpoint.

**API base.** A raw-dialect backend's requests go to `base_url`, then its
`api_prefix`, then the operation (`/chat/completions`, `/responses`,
`/models`). `api_prefix` defaults to `/v1`, so for most providers `base_url`
names the server root. A provider whose compatible API lives elsewhere states
it once, for example `api_prefix: "/api/paas/v4"` for Z.ai or
`"/v1beta/openai"` for Gemini; `"/"` means the operations sit directly under
`base_url`. Translation uses the same base, so both paths reach the same
place. A `base_url` pasted with its prefix already on it is trimmed when the
backend is built: `https://ollama.com/v1` and `https://ollama.com` are the
same endpoint, and `/v1` is never doubled. An Anthropic Messages backend's
`base_url` is the URL its SDK takes, such as `https://api.deepseek.com/anthropic`;
`/v1/messages` is appended and `api_prefix` is refused. Provider-native format
instead uses the provider's API base, including its API path.

A Responses backend with no `provider` is translated through the OpenAI
Responses encoder, except at `chatgpt.com`, whose Codex backend keeps the
Codex encoder.

`upstream_path` overrides the dialect's default path for one backend. ChatGPT
subscription Codex traffic needs it, because it is served at
`/backend-api/codex/responses` with no `/v1`. A backend with `upstream_path`
keeps its `base_url` exactly as written.

### Embeddings {: #embeddings}
<!-- doc: keywords="embeddings v1/embeddings embedding model vectors rag codebase indexing continue cline roo zed nomic-embed-text text-embedding encoding_format base64 dimensions" -->

`POST /v1/embeddings` is passthrough-only. A backend serves it when its
dialect is `openai_chat` and it has no `upstream_path`. ixway sends the
client's bytes unchanged to the backend's `base_url` followed by
`/v1/embeddings`, and returns the provider's response unchanged. Fields such
as `encoding_format: base64`, `dimensions` and array or token-array `input`
reach the provider as the client sent them.

To enable embeddings, list the embedding model IDs in the backend's `models`,
next to its chat models. For example, `nomic-embed-text` on an Ollama backend
at `http://localhost:11434`. A backend that follows its catalogue already
serves the embedding models the catalogue lists, such as OpenAI's
`text-embedding-3-small`. The IDs appear in `/v1/models` with the chat models,
and keys, project model lists, aliases, budgets and failover apply as they do
for chat.

What is not supported:

- **Translation.** A model that only an Anthropic, Responses or
  provider-native backend serves is refused with a 404 that says the route is
  passthrough-only. Gemini `embedContent`, Cohere `/v2/embed` and Bedrock
  embedding requests are not translated. Use the provider's OpenAI-compatible
  endpoint instead.
- **Streaming.** A request with `stream: true` is refused with a 400.
- **Model kinds.** ixway does not record whether a model is for chat or for
  embeddings. A chat request that names an embedding model is relayed, and
  the provider refuses it.

Usage comes from the provider's `usage.prompt_tokens`, priced at the model's
`input` rate. A model with no rate is UNPRICED, and a response without usage
records unknown usage, never zero. The request body is captured and redacted
under the same rules as a chat body. ixway records it as a utility request
with the `embedding` subclass and never adds it to a conversation, a session
turn or a label.

### Gemini API and Gemini CLI {: #gemini-ingress}
<!-- doc: keywords="gemini gemini-cli google genai sdk generateContent streamGenerateContent countTokens v1beta x-goog-api-key GOOGLE_GEMINI_BASE_URL GEMINI_API_KEY thought signature aistudio" -->

ixway serves the Gemini API at `/v1beta/models/{model}:generateContent`,
`:streamGenerateContent` and `:countTokens`, with `GET /v1beta/models` for
listing. Gemini CLI and the Google GenAI SDKs reach it when their base URL is
the ixway origin, with no `/v1beta`. The client sends an ixway key as its
Gemini API key, in `x-goog-api-key` or `?key=`. ixway never forwards that key
or records it in a captured path.

A Google backend whose provider is `google`, with **Provider-native** format,
gets the client's bytes unchanged. ixway sends them to the backend's
`base_url`, or `https://generativelanguage.googleapis.com`, followed by
`/v1beta/models/<model>:<method>`. A `base_url` ending in `/v1beta` is
trimmed. An alias that maps the requested model to another changes only the
URL. Thought signatures, `cachedContent`, safety settings and built-in tools
reach Google exactly as the client sent them.

Any other backend gets the request translated, and the answer comes back in
Gemini's shape. Function calling, text, the system instruction and the output
cap translate. `thinkingBudget: 0` turns reasoning off, but a positive budget
is not forwarded. These do not translate:

- Images and files.
- Thought signatures.
- Built-in tools such as Google Search and code execution.
- Structured output.
- Safety settings.

A stream requested without `alt=sse`, `countTokens` and a request that names
`cachedContent` are passthrough-only. Without a Google backend for the model,
they are refused with a 404.

To point Gemini CLI at ixway, use its API-key mode:

```
export GOOGLE_GEMINI_BASE_URL="https://ixway.example.com"
export GEMINI_API_KEY="<your ixway key>"
export GEMINI_CLI_CUSTOM_HEADERS="x-ixway-harness: gemini-cli"
```

Set `security.auth.selectedType` to `gemini-api-key` in
`~/.gemini/settings.json`. Gemini CLI requires HTTPS unless the URL is on
localhost. Ixway Connect writes these values for you. Google login is not supported. Google's terms
forbid sending Gemini CLI's Google sign-in through third-party tools, and
that mode ignores the base URL anyway.

Usage comes from Google's `usageMetadata`. Thoughts are billed as output, and
cached content counts as a cache read. A response without usage records
unknown usage, never zero.

### Restricted-access provider models {: #restricted-access-models}
<!-- doc: keywords="daybreak access_programs trusted access cyber verification claude mythos glasswing workload identity federation anthropic-workspace-id restricted gated private preview" -->

Use a backend that speaks the provider's native dialect and list the exact
model IDs approved for the upstream account in `models`. Explicit IDs work
with passthrough even before the bundled catalogue has an entry. An entry in
Ixway's `/v1/models` describes the local route. The provider checks access
using the upstream credential on each request.

**OpenAI Daybreak.** Use an approved OpenAI API project and its project key.
With project-level controls, an organization owner enables the approved
program on a non-default project. In Settings, use **All fields** to set
the provider to `openai`, the dialect to `responses`, and the server root
to `https://api.openai.com`. Send `POST /v1/responses` with the approved
model ID and the matching `access_programs.cyber` value. For example,
`gpt-6-sol` uses `daybreak_blue`, even for a Red-approved organization.
Use the concrete ID and check the response's `model` and `access_programs`.
Ixway skips attempts that would drop the field in translation. OpenAI
validates the choices and returns errors such as
`400 invalid_access_program` and `403 access_program_not_enabled`.
Check OpenAI's model-specific IP allowlisting and retention requirements
against the gateway's egress IP and the project's settings. OpenAI's
Daybreak Responses API guide maintains the current model and program list.

**Anthropic Claude.** Anthropic assigns Cyber Verification Program access
to an approved Claude Console workspace. Restricted models such as
`claude-mythos-5-2` use the ordinary Messages API. Configure an
`anthropic` provider and dialect at `https://api.anthropic.com`
and send `POST /v1/messages` with the client SDK's `anthropic-version`.
A key scoped to one workspace selects it automatically. For an eligible
unscoped key, forward `anthropic-workspace-id` with the request.
With Workload Identity Federation, the client's credential flow selects
the workspace when it exchanges its identity token. Configure
`auth: client_passthrough` and send the resulting short-lived token in
`Authorization: Bearer`, with the Ixway key in `x-ixway-key`. The client
or its SDK owns renewal. Check the `anthropic-workspace-id` response
header to confirm where the request ran. Some restricted workspace types
don't allow API keys at all, and the rules change over time: Anthropic
publishes the current workspace requirements in its Cyber Verification
Program and Claude API authentication guides.

Keep restricted credentials and targets in a route scoped to approved
callers. For a server-held credential, review the
[project model envelopes](access.md#project-envelope) for every project
that can reach the gateway. Only pool credentials with equivalent upstream
access for the models they share.

## Credentials {: #credentials}
<!-- doc: summary="How a backend authenticates: vault references, environment references, provider-managed auth, client passthrough, and credential pools." keys="" keywords="credential api key bearer secret vault env auth client_passthrough provider pool shard weight round robin" access="configure_gateway" -->

A backend's `auth` says where its credential comes from:

| Source | Meaning |
|---|---|
| A saved credential | A name in the encrypted vault, stored as `{"type": "api_key", "secret": "<name>"}`. The topology holds only the name. |
| An environment variable | A variable name read on the serving node at dispatch. It must be set on every node, and cannot be one Ixway itself reads (`SECRET_KEY_BASE`, `DATABASE_URL`, `IXWAY_ENCRYPTION_*`, `IXWAY_ADMIN_*` and the like); a topology that names one does not load that backend. |
| `provider` | The native adapter's own chain: cloud default credentials, AWS signing, OAuth. The editor accepts it only for a provider with no dialect. |
| `client_passthrough` | The client's own provider credential is forwarded. An ixway key alone is not enough. Forwarding a credential does not change what its provider's terms permit. |
| `none` | No authentication, for an unauthenticated local server. ReqLLM is given a dummy key so it cannot borrow a host credential. |

The type picks the header: `api_key` (`x-api-key`), `bearer`
(`Authorization: Bearer`), `google_api_key`, `azure_api_key` or
`elevenlabs_api_key`. `Ixway.Operator.ProviderAuth` recommends one per
provider; a custom endpoint must name one explicitly.

The vault is described on [the access page](access.md). A vault entry
referenced by the topology cannot be deleted until the reference is removed.
Plaintext never appears in the topology, the settings history or the audit
log.

**Credential pools.** A backend may list several `credentials` instead of one
`auth`. Each entry has an `id`, an `auth`, a positive `weight`, an `enabled`
flag and an optional `models` list. Selection is deterministic weighted round
robin among enabled entries that serve the resolved model. An empty `models`
list serves every model the backend serves. A stated list narrows to exact
ids; patterns are refused. Disabling an entry affects new requests
only. An in-flight request keeps the credential it was given.

Use a pool for several keys on one account. Several independent accounts, each
with its own allowance, are separate backends in a subscription pool.

**What else the client sends.** By default a client's own headers and query
string reach the backend alongside its credential, less the gateway's own,
credential, proxy and connection headers. So a client can send
`openai-organization`, `openai-project` or a `cf-aig-*` header under the
operator's key. A backend's `forwarding` object changes that, and is checked
when the topology loads:

- `pin_headers` sets headers to the operator's value; a client's header of
  the same name is dropped. Credential, connection and `x-ixway-*` headers
  cannot be pinned.
- `deny_headers` lists header names never relayed. A trailing `*` matches a
  prefix, as in `cf-aig-*`.
- `deny_query` lists query parameters never relayed, or `"*"` for the whole
  query string.

```
"forwarding": {
  "pin_headers": {"openai-organization": "org-operator"},
  "deny_headers": ["openai-project", "cf-aig-*"],
  "deny_query": "*"
}
```

A managed install denies `openai-organization`, `openai-project`, `cf-aig-*`
and the query string on every backend that uses the host's or a stored
credential and declares no `forwarding`. A `client_passthrough` backend keeps
the client's headers, since the credential is the client's too.

## Models and quality classes {: #models-and-quality-classes}
<!-- doc: summary="Which model ids a backend serves, how they reach /v1/models, and what a quality class declares." keys="" keywords="models catalogue v1/models discovery literal allowlist quality class light standard frontier unclassified capability class declared_capabilities" access="configure_gateway" -->

Ordinary backends accept literal model IDs.

- **Listed IDs** limit which models a connection may serve. For hosted providers,
  a complete authenticated list determines which selected IDs are available.
  Until discovery succeeds, Ixway serves active catalogue entries.
- **An omitted list** follows the provider’s active LLMDB catalogue. New
  generation models join automatically and retired or delisted IDs leave. A custom
  endpoint, Ollama and Codex have no catalogue and must list their ids.
- **Patterns** such as `claude-*` are refused at load. `mix ixway.models.expand`
  rewrites an older topology that used them.

Subscription connections default to **All available models, including new
discoveries** when connected through Configure or the setup MCP. Complete
successful account lists update the enabled IDs in the background every fifteen
minutes. Failures and incomplete lists preserve the last configuration. A new
automatic subscription without initial IDs serves no models until discovery succeeds; it never falls
back to the bundled catalogue. **Selected models** preserves an explicit list,
and existing selections remain selected. Disabling a model on an automatic
keyed subscription switches it to Selected models. Model discovery declares no
quality class; routing floors, key grants and project model lists still apply.

Routing and `/v1/models` read the same set. Clients may qualify an id as
`provider:model`; the qualifier routes and is stripped before the provider
call. Discovery reads the provider's model-list API and catalogue metadata. It
sends no inference request, and a catalogue entry does not prove that an
account can use a model.

**Enabling a model** adds its id to the backend's `models` list. On a
backend that follows its catalogue every catalogue id is already enabled, and
turning one off writes the list out literally, so models the catalogue adds
later are not served. A backend keeps at least one model: an empty list on an ordinary backend means
"follow the catalogue", the opposite of turning the last one off, so that is
refused; disable the provider instead (see [lifecycle](#health-and-lifecycle)).

The models table opens on **Enabled**, the models each tab's connections
serve now; **All** lists the rest so you can turn them on. It narrows by text,
by provider and by state (enabled, unpriced, and self-hosted on Local
Providers). A model turned off in an unsaved change stays listed until Save.
**Group by** arranges the filtered models by saved **Quality** class (the
default, with unclassified models last) or by **Capability**, where each
model appears once under its full set of capabilities. Click a model's row,
or choose **Model specs** from its ⋯ menu, to open its Model specs in a
dialog; closing it keeps any change staged.

Changes to a model (on or off, quality class, capabilities, deployment facts,
declared performance, keeping its catalogue description) are staged and saved
together through the review bar. A model changed by someone else after it was
staged is refused at Save, and nothing in the review is written.

**Quality class** is the interface name for the capability class: Light,
Standard or Frontier, least capable first. It is a declaration in the
topology's `declared_capabilities`, one per backend and model, beside the
model's capabilities (`tools`, `vision`, `thinking`, `audio`, `completion`).

The class is always a claim an operator makes. ixway never derives it from
metadata, parameter count, throughput or latency. A model with no class is
*unclassified*:

- A routing profile's minimum quality excludes it (see
  [routing profiles](routing-profiles.md)).
- A routing-policy default decides whether to pass it through or refuse it,
  through `routing.unknown_model` (see [routing policy](routing-policy.md)).

An external performance manifest can propose classes. Saving one after review
updates the declarations and records where the evidence came from. It never
adds models to a profile or changes a mode. An expired manifest blocks a new
import but does not remove classes already saved.

## Model specs {: #model-specs}
<!-- doc: summary="Model specs: declared capability, measured performance and deployment facts per model, and which one routing reads." keys="routing.profiles" keywords="model specs performance ttft throughput latency declared measured calibration context window profile source_ref economic" access="configure_gateway" -->

Model specs is the interface name for three kinds of fact about one model on
one backend. Each value is either declared by an operator or measured by
ixway, and the two are kept apart.

**Declared capability.** The quality class and capabilities above. Each
capability descriptor carries how it was learned (`Ixway.Gateway.Capability`):

- `verified`: the engine was asked;
- `declared`: an operator wrote it;
- `observed`: a client used the model through a pass-through default, which
  proves only that it exists;
- `unknown`: nobody said.

Unknown never means "cannot". A request needing an unknown capability goes
through, and the upstream is the authority.

**Deployment facts.** Per model, in the backend's `model_profiles`: artifact
`revision`, `quantization`, `context_tokens`, `prefill_tps`, `decode_tps`,
`load_ms` and a `source_ref`. A declared context window is a hard dispatch
constraint: a request whose estimated input plus its output cap exceeds it is
excluded from that target. Rates come from a calibration import or an operator
declaration. They inform placement across replicas and never set a quality
class.

**Performance.** Two sources:

- *Measured.* Two windows over completed provider traffic, per backend and
  model. The *live* window is the last 15 minutes, kept per streaming mode.
  The *history* is every hour bucket of the past year, with each hour's
  weight halving every three days, so recent hours dominate while a model
  last used months ago still reports its old speed. When both exist, they
  are weighed together: a few recent requests nudge the history, a sustained
  change overrides it, and an old history yields quickly to new traffic.
  Time to first byte starts at upstream dispatch and comes from streaming
  requests. Output rate is total output tokens over total time after first
  byte, from streaming requests only, and includes client backpressure.
  Response time is the whole duration of a non-streaming request.
  Failures, interrupted responses, cache-served responses and token-count
  probes are excluded. No traffic means no measurement, never a guessed one.
  After an upgrade, history starts empty until the rollups are rebuilt
  (Settings → Instance → Operations → Rebuild rollups).
- *Declared.* The `routing.profiles` setting (code name; it is not a routing
  profile) holds a row per `backend/model` with `ttft_ms`, `output_tps`, an
  optional `marginal_usd_per_second` and a required `source_ref`. It defaults
  to empty. The Economic strategy's planner prices and times every model
  from these declared values. A backend's measured mean request duration
  feeds only its estimate of queue wait, and the declared values stand in
  until one exists.

Model specs tags each value with where it came from: *live* (the last 15
minutes alone), *live + history*, *history*, *declared*, or *provider* for a
cloud model's published limits, such as its context window. A measured value
also says how many samples it rests on and when the newest was taken. A cloud model's provider facts are read-only. Deployment facts
are edited only for a self-hosted model (see
[self-hosted engines](#self-hosted-engines)).

A changed endpoint or hardware should get a new backend id, so the old
measurements do not carry over. Both measured windows are read from the
shared usage ledger, so they survive a gateway restart: the live window is
rebuilt every thirty seconds and the history every five minutes. The live
window keeps at most 4,096 recent backend, model and streaming-mode groups;
a group outside it has no live value. Ixway sends no warmup or exploratory
traffic to measure a model.

**What you can change there.** Model specs repeats the row's two controls,
whether the model is served and its quality class, and holds everything else
editable per model: declared performance, deployment facts for a self-hosted
model, capabilities, and keeping the catalogue's description. Every change is
staged into the same review as the models table.

**Catalogue facts.** For a model the bundled catalogue lists, Model specs
also shows, read-only: family, release date and knowledge cutoff, input and
output modalities, tool-call support (streaming, strict, parallel), structured
output, prompt caching, reasoning, the list price per million tokens (input,
output, cache read and write, reasoning) and the lifecycle (status,
deprecation and retirement dates, the suggested replacement), with a link to
the provider's documentation when the catalogue names one. A blank is `—`:
the catalogue did not say, which never means the model cannot. List prices
are the catalogue's; what ixway bills comes from
[pricing](pricing.md). A model the catalogue marks deprecated or retired by
today's date says so on its row in the models table.

**Limits and Defaults.** Two settings per model on one backend, kept in the
backend's `model_settings`, beside its deployment facts but not part of them:
changing either re-qualifies nothing. Both are staged into the review like
every other model change. They apply to cloud and self-hosted models alike.

### Max in flight {: #max-in-flight}
<!-- doc: keywords="max in flight concurrency cap per-model limit diverted_model max_parallel model_settings" -->

**Max in flight** caps how many requests this model may have in flight on
this backend at once. Blank means no cap. It sits inside the backend's
**Concurrent capacity** (`max_parallel`), which caps every model the backend
serves together, and it is enforced the same way:

- The count is cluster-wide: each node adds its own in-flight requests to
  every peer's last reported count, as the backend cap does.
- A model at its cap is skipped for the next candidate in the request's
  routing profile, and the attempt records `Diverted (model cap)` with the
  count and the cap. It returns to rotation once it has drained below the
  cap, after the same short hold the backend cap uses.
- It is a routing preference, not admission control. With no other candidate,
  the request is still sent. A hard per-node allowance is the dispatch policy.

Model specs shows the requests in flight now against the cap, and the model's
row in the models table shows them beside its specs, such as `1/2 in flight`.

### Reasoning default {: #reasoning-default}
<!-- doc: keywords="reasoning default effort extended thinking budget reasoning_effort output_config thinking budget_tokens model_settings" -->

A **reasoning default** is what the model is asked for when a request states
no reasoning control of its own: a **default reasoning effort**, and/or
**default extended thinking** on with a **thinking budget** in tokens, or off.
Model specs offers only what the bundled catalogue lists for the model: its
effort levels, whether thinking can be turned on or off, and the smallest
budget it accepts. A model the catalogue does not list offers none, and Save
refuses a value the catalogue does not list.

It applies per attempt, to the model the attempt is sent to, and only to a
request that set none of these:

| Format | The request's own control |
| --- | --- |
| Anthropic Messages | `thinking`, or `output_config.effort` |
| OpenAI Chat | `reasoning_effort` or `reasoning` |
| Responses | `reasoning` |

A request that set one keeps it; the default never overrides it. The default
is written in the request's own format: `output_config.effort` and `thinking`
for Anthropic Messages, `reasoning_effort` for OpenAI Chat,
`reasoning.effort` for Responses. When the request is translated to another
provider's format, the effort is carried by that translation, and thinking
reaches an Anthropic provider only; elsewhere a thinking default cannot be
expressed.

It is all or nothing. Nothing is applied, and the reason is recorded, when any
part cannot be expressed or would make a request the provider refuses:
thinking on beside a `max_tokens` at or below the budget (or none), a
`temperature` other than 1, `top_k`, `top_p` below 0.95, or a forced tool
choice; or an effort beside an `output_config` the request already sends.
A key whose project observes only never gets a default; the request records
it as not applied.

The request page's routing section shows the outcome as **Reasoning default**,
such as `applied: medium` or `not applied: the request set its own`. The
client's bytes are what identity, the prefix chain and the stored request
body hold; the default is added to the upstream request only.

## Self-hosted engines {: #self-hosted-engines}
<!-- doc: summary="Local engines: location, shared resources, replicas, telemetry, capacity, and capability probing." keys="" keywords="self-hosted local ollama vllm sglang llamacpp trt_llm gpu replica resource_group location telemetry probe capabilities max_parallel" access="configure_gateway" -->

A self-hosted engine is a backend with an engine other than `cloud`. These
fields describe where it runs and what it competes with:

| Field | Meaning |
|---|---|
| `location` | `local`, `cloud` or `unknown`. Unset, locality follows the engine. |
| `resource_group` | Endpoints sharing one physical capacity, such as two APIs on one GPU. |
| `replica_group` | An operator assertion that deployments are equivalent. |
| `deployment_revision` | The serving generation. Bump it when the deployment changes. |
| `max_parallel` | Advisory concurrent capacity. Unset means never saturated. |
| `telemetry` | Opt-in passive polling of the engine's own metrics. |
| `cost_model` | Power and hardware cost, for cost and utilization views. |

`max_parallel` is not a hard limit. A hard limit with foreground reserves and
bounded waiting is the `routing.dispatch` setting, described with
[routing profiles](routing-profiles.md).

Telemetry adapters exist for Ollama, vLLM, SGLang, llama.cpp and TensorRT-LLM.
`workload_scope` defaults to `shared`, meaning other clients may call the
engine. Declare `gateway_only` only when all work on that resource enters
through ixway.

Placement across replicas runs after a profile's strategy has ranked models.
It permutes replicas only when they share the same model, revisions,
quantization, context limit and quality class. The local inference fleet guide
covers placement and calibration in full.

**Capability probing.** The Probe local capabilities operation on
[Instance › Operations](instance.md) asks each Ollama backend for its
installed models and their capabilities. Today Ollama is the only engine it
probes. Results are stored as `verified` descriptors on that node. A probe
never sets a quality class.

## Subscription pools {: #subscription-pools}
<!-- doc: summary="Spreading requests across independent subscription accounts, with quota feeds, reserves and pauses." keys="" keywords="subscription pool quota allowance round robin remaining quota foreground reserve paused z.ai ollama cloud codex" access="configure_gateway" -->

A subscription pool is a routing profile whose models sit on several
independent accounts. Each account is its own backend with its own
credential; several keys on one account share its allowance and belong in a
credential pool instead.

A backend's `subscription` block holds its policy:

- `quota`: `required` (fresh quota must exist; the default) or `optional`
  (unknown quota is allowed, so round robin works without fabricating usage);
- `adapter` and `quota_path`: where quota comes from. `push` (the default)
  takes observations through the admin API, `json` polls a normalized JSON
  endpoint at a relative path on the backend's own origin, and `zai` polls
  Z.AI Coding Plan's quota API;
- `foreground_reserve_percent`: the share kept back from batch work;
- `marginal_usd_per_request` and optional `scarcity_usd_per_request`: declared
  costs for Economic profile planning. The scarcity cost is weighted by the
  fraction of the limiting allowance used. An omitted marginal cost stays unknown;
- `paused`: stop new dispatches without removing the backend.

The profile then uses the Pool strategy, with the round robin or remaining
quota objective; see [routing profiles](routing-profiles.md). Every window
still constrains admission, whichever window ranks.

A subscription backend that answers 401, 403, 429, 500, 502, 503, 504 or 529
before delivery is blocked for 60 seconds, and the block is shared with
peers. Subscription requests cost what the
[subscription pricing policy](pricing.md#undeclared-prices) says: unpriced as
`subscription_unallocated` by default, or $0.00 or an estimated API equivalent
if you choose.

## ChatGPT connections {: #chatgpt-connections}
<!-- doc: summary="Codex accounts signed in through ChatGPT: how they become backends, their states, and their model and key policy." keys="" keywords="chatgpt codex account sign in oauth device code reauth pending active subscription openai_codex" access="configure_gateway" -->

Open **Subscription Management**, choose **Add subscription**, then select **ChatGPT subscription**.

A ChatGPT connection is a Codex subscription account that ixway holds and
refreshes. Signing in stores an encrypted credential and transfers refresh
ownership to ixway, so no other client should refresh the same login.

An account becomes routable only when its backend, `codex-<account id>`, is in
the topology. The backend's `models` list is the account's model policy, and a
policy also names which keys may use the account. Managed Codex backends take
priority 5, ahead of a client-passthrough Codex backend.

A routing profile's target on an account whose policy does not allow the
requesting key, or the model, is left out before the profile's strategy ranks
its models. The decision records it as excluded (`key_not_allowed` or
`model_not_allowed`), so a strategy such as System One never ranks a model
the key cannot use ahead of one it can. When every candidate is refused this
way, the request is refused with that reason rather than routed.

| State | Meaning |
|---|---|
| `pending` | A quota check is running. A request whose only candidate is pending waits up to ten seconds, then gets a 503 with `retry-after`. |
| `active` | Routable. |
| `reauth_required` | Needs a fresh sign-in. Reconnect keeps the account's id, routing and policy. |

A policy edit returns the account to `pending` for one check. A Codex target
is described by the OpenAI catalogue row for its model id, for context and
output limits; which ids an account may use is its own entitlement, not the
API catalogue. The Codex pooling guide covers deployment.

## Health, cooldown and lifecycle {: #health-and-lifecycle}
<!-- doc: summary="How failures cool a backend, what is not counted as failure, and the ready, draining and disabled states." keys="" keywords="health cooldown failover 429 529 502 lifecycle draining disabled ready drain maintenance pool saturated 404" access="configure_gateway" -->

**Cooldown.** Before the first byte reaches the client, a failure can fail
over to the next candidate. The failed backend is put on a 15-second cooldown
when:

- the connection or transport fails; or
- the upstream answers 429, 500, 502, 503, 504 or 529, or reports
  saturation, and another candidate is available.

A cooldown is a preference, not a refusal. While another candidate
can serve, a cooling backend is skipped and the skip is recorded. When every
candidate is cooling they are all kept, soonest to recover first, so one
upstream failure does not become fifteen seconds of refusals. Cooldowns are per
node and reset when the topology is published again.

These do not cool a backend:

- a 404, which fails over without a cooldown, since it says the model is
  missing rather than the backend unhealthy;
- a full ixway connection pool, which answers 529 with `Retry-After`;
- a missing credential or a request ReqLLM refused to build.

Once content has reached the client, nothing fails over and a later error
arrives in band. A stream keepalive comment is not content, so failover still
runs after one (see [the instance page](instance.md)).

**Lifecycle.** `lifecycle` is `ready` (the default), `draining` or
`disabled`. Only `ready` accepts new work. Draining rejects new selections
and queued dispatches while existing streams finish. Disabled also rejects new
work. Neither unloads weights or stops an engine. A backend moved between
resource groups while local work is outstanding is held at draining until the
work clears.

**Health in the providers table.** Each provider is one row: the lifecycle
state as a word, its kind and endpoint, the models it serves, the
capabilities those models declare between them, and one figure: requests in
flight for a self-hosted engine, otherwise the mean time to first token over
the measured window, or "no traffic in 15 min". A ChatGPT connection's row
also shows its account state when it needs a sign-in or a quota check. Click
a row to edit the provider; a ChatGPT connection's row opens its account. The
row's ⋯ menu holds the rest: **Edit**, **Discover models**, **Drain** or
**Resume**, **Disable**, the routing profiles that use it, and **Delete
provider**, which stays unavailable while a profile still uses it.

`/readyz` reports a node unready when no routable backend exists. It never
probes a provider.

## On a managed install {: #managed}
<!-- doc: summary="Which provider fields a managed customer owns, and which stay with the host until the egress check ships." keys="" keywords="managed hosted customer owned deployment owned egress check base url credential deployment namespace" access="configure_gateway" -->

A managed customer owns their backends of any shipped provider
type (the reviewed provider inventory), with models, transport and
credentials. Customer credentials are provider-purpose vault entries and can
never use the reserved `deployment.` namespace; an environment reference or
`auth: provider` would sign with the host's key, so it is refused. A strategy
module the build does not ship, a strategy's `client` module, and a backend's
`telemetry` and capacity groups stay with the host. The full split is under
[topology import and export](instance.md#topology).

A customer-supplied URL is customer-owned behind the egress check
(`Ixway.EgressGuard`): a self-hosted engine's `base_url`, a URL inside
`provider_options`, and a System One `endpoint` judge's `base_url`. The check:

- accepts `https://` only, with a host and no credentials in the URL;
- resolves the name and refuses it if any address is private, carrier-grade
  NAT, loopback, link-local (every cloud's metadata address), unique-local,
  documentation, multicast or reserved, including their IPv4-mapped, NAT64
  and 6to4 forms; `localhost` names are refused outright;
- resolves again each time the gateway opens a connection to that host, and
  connects only to the addresses that passed, so a name that rebinds to a
  private address after it was saved is refused rather than reached.

The connection check runs on the proxy's passthrough and translation pools
and on the clients that reach a backend or judge directly (model discovery,
subscription quota polling, savings measurement, System One). A provider with
a fixed public endpoint needs no URL check. The External strategy's endpoint
is boot configuration, not a stored field, so it stays the host's.

:::standalone
On a standalone install the owner holds every field, including base URLs and
environment references.
:::

## Local deployment inspection {: #local-deployment-inspection}
<!-- doc: summary="Inspect and review local deployment facts without running inference; distinguish unknown identity and pending qualification." keys="" keywords="local engine identity qualification observation review activation unknown context template artifact" access="configure_gateway" -->

A standalone owner can open a local model's **Model specs**, expand
**Local Trials (Optional)** and choose **Inspect deployment**. This reads engine metadata without running inference.
Review the observation with the page's Review bar, then Save. Detected artifact,
template, quantization and engine-version facts retain their provenance;
unavailable build, tokenizer, parser or serving-context information reads
**Unknown**. Review records acceptance without turning a declaration into a
runtime observation.

The serving receipt covers the node serving this page. A committed setting can
still be pending or differ from its serving deployment. An observation becomes
stale after 30 seconds, and changing the endpoint or gateway treatment requires
fresh evidence. Inspect again to refresh it. Other nodes need their own current
authority before they can serve strict qualified credentials.

Inspection does not enable automatic qualification. Shared or uncertain engine
access cannot establish an enforced physical-resource envelope. Resource
ownership, bounded serving trials, independent task checks and expiring task
grants are separate gates. History Restore and Setup undo cannot renew a task
grant or clear unresolved engine work.

## Local trials and physical custody {: #local-trials}
<!-- doc: summary="Review local resource custody, bounded helper trials and finite task grants, with explicit incomplete evidence and recovery." keys="" keywords="qualification trial grant unknown usage cancellation uncertain resource_authority serial local-only UNPRICED why idle why cloud" access="configure_gateway" -->

:::standalone
A standalone owner can use Model specs to inspect a deployment, review its
observation, reserve a protected resource, and review a bounded helper trial.
Discovery alone performs no inference. Keep a shared or uncertain engine in
attach/observe mode. An empty engine queue does not prove exclusive ownership.

To opt in, choose **OpenAI-compatible** in the wizard, or choose **Custom endpoint**
under **Provider** in All fields. Set OpenAI Chat, no authentication, Local
location, one explicit model and the appropriate engine (for example Ollama).
An Ollama/vLLM provider adapter is outside this first contract; keep **Provider**
at Custom endpoint while **Engine** carries its discovery type. If attaching
first, drain the connection before adding its resource group. Set a shared
resource group, then expand **Local Trials (Optional)** and choose
**Protected serial trials** last. Every alias and
endpoint on that physical resource must share the contract. Enabling protection
closes inference until its owner reviews resource custody. Supply references
for control of all gateway and engine-direct clients and prior work. Ixway does
not restart, drain or fence an engine for you. The initial envelope is one
request, 4,096 request bytes, 256 output tokens, 4,096 context tokens and 512
reserved template tokens. Unsupported protocols or generation controls refuse.

Inspect and review the model. Under **Run development and confirmation**, choose a
split, supply an immutable-deployment assertion and confirm the gateway's
loopback HTTP address (filled from its running listener), and consent to retaining prompts and artifacts. Review
shows the full budget before Save starts inference: two tasks, four sends at
most, 256 output tokens each, 120 seconds per task and four minutes in total.
The helper can read only its isolated task file. Development and confirmation
use different file formats and sessions; independent JSON checks verify output.
This finite workflow does not qualify arbitrary repository tasks or reasoning.

After both splits report passing outcomes for the current resource generation,
the grant section offers searchable evidence pickers and a link to Access.
Follow **Create a local workflow key in Access**; it opens the existing mint form
with **Local workflow only** selected under its optional restriction. The key
is shown once and can be revoked like a standard key. It is never presented as
a general Claude Code or Codex credential. Model specs stages a grant for that credential and a
current routing profile. Review checks both runs, their private artifacts,
actual request settlements, deployment, treatment and physical generation. A
grant lasts at most five minutes. The gateway rechecks authority at admission,
after waiting, on every attempt and before cache fulfillment. A changed task,
missing profile, unknown identity or unavailable owner refuses. No cloud rescue
can award a local-only grant. UNPRICED outcomes support quality/latency evidence;
they do not establish cash savings.

Model specs lists trial states, grants and exact Request links. Request details
show the matched cohort, grant, assurance and engine completion/custody receipt.
These are recorded facts; current telemetry cannot rewrite a historical result.
The Model specs sample is bounded to 128 runs/grants and 512 trial requests,
with a snapshot time. It covers this node only and refreshes every five seconds
while an owner views a local model. Trial history, detailed identity, grants and
request receipts are collapsed. Ordinary model settings remain first.

Trial planning creates no inference. Discard or Unstage retires an unchanged,
never-started proposal so another trial can be planned immediately. Discarding
an obsolete draft cannot cancel a trial that has already started.

Unknown usage stops a trial and retains all offered tasks in its denominator.
Caller death, socket closure and lease expiry do not prove engine termination.
Uncertain engine work keeps its physical resource unavailable. Closing or
cancelling stops future admission while retaining active work. Recovery requires
closing admission, fencing the engine and old gateway clients, a full gateway
VM change, then a reviewed new reservation with fence references. An authority
process restart or History Restore cannot release the enclosing hold. Retiring
protection also requires that fenced recovery; ordinary topology edits cannot
strip it. Historical queue and engine work cannot be reconstructed by replay.

Native serial mechanics are socket-fixture qualified. Real model quality,
exclusive hardware control and engine termination need deployment-specific
qualification.
:::

## Local cost and capacity scenarios {: #local-scenarios}
<!-- doc: summary="Compare explicit capacity assumptions while preserving UNPRICED, failed work, request dependencies and excluded arrivals." keys="" keywords="scenario capacity local cost marginal amortized observed saturated UNPRICED direct clients outage planner" access="configure_gateway" -->

:::standalone
Model specs shows each finite trial's offered and reported passed tasks, known
cost subtotal, unknown/UNPRICED requests and missing ledger records. A known
subtotal is not a complete task cost when other work is unknown. Failed requests
stay charged. Artifact outcomes are historical; invoice and per-attempt costs
are not independently reconciled. Trial policies forbid cloud rescue and judges,
so they cannot qualify or price a combined rescue policy.

Use the read-only local capacity planner for explicit arrival/session bursts.
In the running gateway, `Ixway.LocalInference.Scenario.for_grant/4` requires a
current owner, grant, idle known gateway reservation and calibration v2. Outside
measured strata or the granted context/output bounds, it reports exclusions.
Additional replicas assume independent devices and equivalent deployments;
changed models, larger contexts or concurrency need their own qualification.
Unknown direct clients or uncertain initial work produce unknown forecasts.
Every offered arrival remains in the SLO denominator, including refused or
unfinished work. A child waits for its modeled parent; no future output or
quality score guides dispatch.

For an offline packet, run from a source checkout:

```
mix ixway.local.plan --packet packet.json --output new-forecast.json
```

The command boots no application and runs no inference. Its JSON output labels
all inputs as supplied assumptions; it cannot grant capacity or task eligibility.
An included synthetic packet exercises the format, not real hardware performance.
The forecast estimates engine-phase time from calibration medians, not actual
completion or physical GPU utilization. It reports no cash saving. Marginal,
observed-utilization amortized and saturated-amortized hardware assumptions remain
separate in the existing local cost model; without qualified allocation and power,
physical per-request cost remains UNPRICED. An explicit token route price can still be
valid independently of a hardware charging estimate.
:::
