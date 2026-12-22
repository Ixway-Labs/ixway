# Call the gateway from your application

Point your existing provider SDK at ixway and send an `ixk_` inference key
instead of a provider key. Your code keeps its usual client and response
types.

## Dialects and base URLs {: #dialects}

| Dialect | Endpoint | Base URL to configure | Streaming |
|---|---|---|---|
| Anthropic Messages | `POST /v1/messages`, `POST /v1/messages/count_tokens` | The origin, `https://ixway.example.com` | Anthropic SSE |
| OpenAI Chat Completions | `POST /v1/chat/completions` | `https://ixway.example.com/v1` | OpenAI SSE |
| OpenAI Responses | `POST /v1/responses` | `https://ixway.example.com/v1` | Responses SSE |
| Gemini | `POST /v1beta/models/<MODEL>:generateContent`, `:streamGenerateContent?alt=sse`, `:countTokens`; `GET /v1beta/models` | The origin, `https://ixway.example.com` | Gemini SSE |
| OpenAI embeddings | `POST /v1/embeddings` | `https://ixway.example.com/v1` | None |
| OpenAI legacy completions | `POST /v1/completions` | `https://ixway.example.com/v1` | OpenAI SSE |

Anthropic and Gemini clients take the origin; OpenAI clients take the origin
plus `/v1`.

ixway translates between Anthropic, OpenAI Chat, Responses and Gemini when a
model's provider speaks another dialect. Embeddings and legacy completions are
never translated: they need a provider that speaks OpenAI Chat. On a translated route, hosted tools such as web search are
dropped; use a matching-dialect route to keep them. See
[API](api.md#provider-schemas-and-streaming-errors).

## Send the key {: #key}

Send the inference key in any one of these headers:

| Header | Typical sender |
|---|---|
| `Authorization: Bearer ixk_…` | OpenAI SDKs, curl |
| `x-api-key: ixk_…` | Anthropic SDKs |
| `x-ixway-key: ixk_…` | Clients that keep their own provider key in the other headers |
| `x-goog-api-key: ixk_…` or `?key=ixk_…` | Gemini clients, on Gemini routes only |

A client that signs in to its own provider can keep that credential and add
`x-ixway-key`. ixway authenticates and attributes the request with your key.
It forwards the provider credential only to a provider your operator set up
to use the client's own sign-in, and never forwards an ixway key. Such
models appear in `GET /v1/models` only when the request carries both. ixway
strips every `x-ixway-*` header before the request leaves for the provider.

## Discover what you can call {: #discover}

Two reads tell a client what this installation serves, without calling a
provider or spending budget.

1. `GET /.well-known/ixway`, with no key, returns the release, the dialects
   and their base URL suffixes, the embeddings endpoint, the control MCP URL
   and the accepted key headers.
2. `GET /v1/models`, with your key, lists the models your key may use. Each
   entry carries its kind (`intent`, `alias` or `concrete`), the dialects it
   accepts and its capabilities. The `ixway_client` object holds your key's
   per-minute limits and default profile.

```sh
curl -sS https://ixway.example.com/v1/models \
  -H "Authorization: Bearer $IXWAY_API_KEY"
```

`IXWAY_API_KEY` holds your `ixk_` key. Always send a `model` from this list.
Profile names such as `ixway/standard` are set by your operator, so discover
them rather than assume them. See [API](api.md#discover-before-inference).

## Make a request {: #examples}

`<MODEL>` is a model ID from `GET /v1/models` that accepts the example's
dialect.

<!-- tabs-open -->

### curl {: #example-curl}

```sh
curl -sS https://ixway.example.com/v1/chat/completions \
  -H "Authorization: Bearer $IXWAY_API_KEY" \
  -H 'Content-Type: application/json' \
  -d '{"model": "<MODEL>", "messages": [{"role": "user", "content": "Say hello"}]}'
```

### Python (OpenAI SDK) {: #example-python}

```python
import os
from openai import OpenAI

client = OpenAI(
    base_url="https://ixway.example.com/v1",
    api_key=os.environ["IXWAY_API_KEY"],
)

response = client.chat.completions.create(
    model="<MODEL>",
    messages=[{"role": "user", "content": "Say hello"}],
)
print(response.choices[0].message.content)
```

### TypeScript (Anthropic SDK) {: #example-typescript}

```typescript
import Anthropic from "@anthropic-ai/sdk";

const client = new Anthropic({
  baseURL: "https://ixway.example.com",
  apiKey: process.env.IXWAY_API_KEY,
});

const message = await client.messages.create({
  model: "<MODEL>",
  max_tokens: 1024,
  messages: [{ role: "user", content: "Say hello" }],
});
console.log(message.content);
```

<!-- tabs-close -->

**Check:** the response carries an `x-ixway-request-id` header. Sign in and
open `https://ixway.example.com/requests/<REQUEST_ID>`, where `<REQUEST_ID>`
is that header's value. The page exists once the request is recorded,
normally within a second of the response.

## Name the session and the agent {: #sessions}

These optional headers are assertions, not credentials. They group requests
into conversations and agent trees, and never widen what your key may do.

| Header | What it states |
|---|---|
| `x-ixway-session-id` | The conversation this request belongs to |
| `x-ixway-agent-id` | Which actor in that conversation sent it |
| `x-ixway-parent-agent-id` | Which actor spawned this one |
| `x-ixway-user` | The person behind the request |
| `x-ixway-harness` | The client, from a fixed list such as `claude-code` or `codex` |
| `x-ixway-work-context` | The project, repository or workspace, as one JSON object |

Give a subagent the **same** session ID as its parent, its own agent ID, and
the parent's ID; a new session ID makes an unrelated session. ixway also
reads the session headers Claude Code and Codex send. See
[sessions, turns and threads](sessions-turns-and-threads.md#send-a-session-id)
and [API](api.md#tell-ixway-who-is-asking-sessions-agents-and-subagents).

## Errors {: #errors}

On model routes, ixway answers errors in your dialect's own shape, so your
SDK's error classes still work. Branch on the HTTP status and `error.type`,
never on the message.

| Status | `error.type` | Meaning | What to do |
|---|---|---|---|
| 401 | `authentication_error` | No key, or the key is mistyped, expired or revoked | Send a valid `ixk_` key |
| 403 | `permission_error` | The key may not use that routing profile | Ask for a different key or profile |
| 404 | `not_found_error` | No provider, alias or profile serves that model | Pick a model from `GET /v1/models` |
| 429 | `rate_limit_error` | Over the key's per-minute limit, or no dispatch slot is free | Wait for `retry-after`, then retry |
| 429 | `rate_limit_error` (`insufficient_quota` on OpenAI routes, `RESOURCE_EXHAUSTED` on Gemini) with `x-should-retry: false` | The key's budget is spent | Wait for `x-ixway-budget-reset` (`retry-after` counts down to it), send a smaller output cap, or ask for a bigger budget; do not retry blindly |
| 503 or 529 | `overloaded_error` | The gateway or every pooled account is busy | Wait for `retry-after`, then retry |

Once a stream has started, a failure arrives as the dialect's in-band error
event, not an HTTP status, and ixway never retries it.

ixway's own endpoints, such as `/v1/ixway/*` and `/api/*`, use one envelope
instead: `{"error": {"type", "message", "details"}}`. The full tables are in
[API](api.md#errors-from-ixway-owned-endpoints).

## Next {: #next}

- Add discovery checks and spans with the [client SDKs](client-sdks.md).
- Send application traces with
  [execution observability](execution-observability.md).
- For quotes, receipts, batches and everything else, read [API](api.md).
