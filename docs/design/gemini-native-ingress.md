# Gemini-native ingress

Status: implemented with ADR-0294. It closed a provider-coverage gap: Gemini
CLI and the GenAI SDKs could not point at Ixway, because they speak no other
wire.

Gemini CLI and the Google GenAI SDKs speak only the Gemini API
(`generateContent`). This note says how Ixway accepts that wire, where it sends
it, and what is lost when the backend is not Gemini.

## Routes

The paths below are what `@google/genai` and `google-genai` build from
`baseUrl` + API version. The model is in the path, so the gateway sets the
route's model and stream flag. The body does not carry them.

| Path | Kind | Egress |
|---|---|---|
| `POST /v1beta/models/{model}:generateContent` | chat, buffered | passthrough to Gemini; translated otherwise |
| `POST /v1beta/models/{model}:streamGenerateContent?alt=sse` | chat, SSE | passthrough to Gemini; translated otherwise |
| `POST /v1beta/models/{model}:streamGenerateContent` (no `alt`) | chat, JSON-array stream | passthrough only |
| `POST /v1beta/models/{model}:countTokens` | count tokens | passthrough only |
| `GET /v1beta/models`, `GET /v1beta/models/{model}` | model listing | synthesized from the model catalogue |

`/v1/models/{model}:{method}` (SDK `apiVersion: "v1"`) is accepted the same
way. The upstream call uses the version the client asked for. `GET /v1/models`
stays the OpenAI listing. `models/{model}` and a percent-encoded `:` are
accepted. Tuned models (`tunedModels/…`) are not served.

Embeddings (`:embedContent`, `:batchEmbedContents`) are deferred. They need
their own passthrough label, as ADR-0293 did for OpenAI. Gemini CLI does not
call them on its main loop.

## Authentication

A client presents an **Ixway key** in `x-goog-api-key` (the SDK default), in
`?key=`, or in any header the gateway already reads (`x-ixway-key`,
`Authorization: Bearer`, `x-api-key`). The `key` query parameter is always
removed before the query is forwarded upstream. It is never forwarded,
captured or logged, so an Ixway key cannot reach Google. A non-Ixway
`x-goog-api-key` is treated like any provider credential header. It is
stripped, or forwarded verbatim only to a `client_passthrough` backend.

## Matching dialect: byte-faithful relay

The ingress label is `gemini`. A **Gemini-wire backend** is a backend with
`provider: google` and neither a raw `dialect` nor a `transport_provider` set:
the provider-native Google AI Studio backend that operators already configure.
No new backend dialect is added. Gemini ingress to such a backend is relayed
byte for byte to
`<root>/{version}/models/{target_model}:{method}`, with the forwarded query
(`alt=sse`) attached. `<root>` is the backend's `base_url` with a trailing
`/v1beta` or `/v1` removed, or `https://generativelanguage.googleapis.com`.
Auth is the backend's credential, normally `x-goog-api-key`.

- The model lives in the path, so a rerouted request changes the URL, never
  the body.
- Thought signatures, `thoughtSignature` on function calls, `cachedContent`,
  `safetySettings`, built-in tools and the system-instruction order all pass
  through untouched.
- Gemini streams have no terminal sentinel. A stream counts as terminated
  when a candidate carries `finishReason` or the prompt was blocked
  (`promptFeedback.blockReason`); for a JSON-array stream, when the closing
  `]` arrives. A committed stream that ends early gets Gemini's in-band
  error, `data: {"error": {...}}`.
- SSE comment keepalives are **off** for this dialect. `@google/genai`
  parses frames with `^data: ` and stalls on a comment frame.
- Errors Ixway produces use Google's envelope
  `{"error": {"code", "message", "status"}}`, with `status` set to the
  canonical code (`INVALID_ARGUMENT`, `UNAUTHENTICATED`, `PERMISSION_DENIED`,
  `NOT_FOUND`, `RESOURCE_EXHAUSTED`, `UNAVAILABLE`, `INTERNAL`).

## Other backends: translation and its losses

The body is projected once (`Ixway.Dialect.Gemini.block_sections/1`) into
the Anthropic-shaped canonical vocabulary every reader already speaks:
`systemInstruction` becomes system, `contents[].parts` become messages
(`model` → `assistant`), `functionCall`/`functionResponse` become
`tool_use`/`tool_result`, and `functionDeclarations` become tools.
`generationConfig.maxOutputTokens`, `temperature`, `topP`, `topK` and
`stopSequences` map to their Anthropic names, and `thinkingConfig` maps to
`thinking`. On a translated attempt only `thinkingBudget: 0` has an effect:
it turns reasoning off. A positive budget is not forwarded, as on every
translated path. Routing facts, budgets, threading and translation all read this
projection. `ReqLLM` produces the response, and Ixway re-encodes it as a
`GenerateContentResponse`, buffered or in SSE.

Lost or refused on a translated attempt:

- **Images and files** (`inlineData`, `fileData`) are dropped and recorded as
  `image`/`document` losses, as on every translated path today.
- **Thinking**: `thought: true` parts and `thoughtSignature` are not sent to
  another provider. Translated reasoning comes back as `thought: true` text
  parts only when the client asked for thoughts
  (`thinkingConfig.includeThoughts`), and without a signature.
- **Tools**: function calling translates. Gemini call ids are optional, so
  Ixway invents stable ids when they are absent and pairs a
  `functionResponse` with the latest unanswered call of the same name.
  Built-in tools (`googleSearch`, `codeExecution`, `urlContext`) cannot be
  expressed. They are dropped and recorded as losses. `executableCode` and
  `codeExecutionResult` parts become text.
- **Structured output** (`responseMimeType`, `responseSchema`),
  `safetySettings`, `candidateCount > 1` and `cachedContent` are not
  translated. A request naming `cachedContent` skips non-Gemini candidates,
  because its prompt lives on Google's side.
- JSON-array streams and `countTokens` are passthrough-only, and Ixway skips
  non-Gemini candidates for them.

## Accounting

`usageMetadata` is normalized as follows:

| Gemini | Ixway usage |
|---|---|
| `promptTokenCount` + `toolUsePromptTokenCount` | `input_tokens` (includes cached: `input_includes_cached: true`) |
| `cachedContentTokenCount` | `cache_read_tokens` |
| `candidatesTokenCount` + `thoughtsTokenCount` | `output_tokens` (thoughts bill at the output rate) |
| `thoughtsTokenCount` | `reasoning_tokens` |

- A stream is read in either framing, SSE or JSON array. Its usage is the
  **last** chunk's `usageMetadata`, because chunks repeat the running totals.
- A response without `usageMetadata` stays unknown (UNPRICED), never zero.
- Cache writes are not reported by Gemini (explicit caches are created on
  another endpoint), so they stay unknown.
- `countTokens` settles like Anthropic's, as a priced-at-nothing probe.
- Settlement hashes and redacts the client's bytes, as for every dialect.
- Capture follows the key's policy.
- The thread reader walks the same projection, by body shape (`contents`), so
  a Gemini CLI session threads, classifies and replays on the same terms as a
  Claude Code one (ADR-0075).

## Gemini CLI setup

Gemini CLI's API-key mode (`gemini-api-key`) sends `GEMINI_API_KEY` in
`x-goog-api-key`. It sends that request to `GOOGLE_GEMINI_BASE_URL` when the
variable is set. The URL must be HTTPS unless it points at localhost.

Gemini CLI 0.71's core also defines a `gateway` auth type, which it derives
from that variable. Its CLI validator refuses `gateway` ("Invalid auth method
selected"), both as a selected type and when derived from the environment, so
API-key mode is selected explicitly.

```sh
export GOOGLE_GEMINI_BASE_URL="https://ixway.example.com"   # no /v1beta
export GEMINI_API_KEY="ixw_…"                               # an Ixway key
export GEMINI_CLI_CUSTOM_HEADERS="x-ixway-harness: gemini-cli"
gemini -m gemini-3.8-flash      # with security.auth.selectedType: gemini-api-key
```

Connect's `gemini-cli` adapter writes these three variables to
`~/.gemini/.env`, plus `GEMINI_MODEL` when a model is chosen. It also sets
`security.auth.selectedType: "gemini-api-key"` in `~/.gemini/settings.json`.
Gemini CLI reads `~/.gemini/.env` only in a trusted folder that has no closer
`.env`, and folder trust is on by default. A shell export overrides the file,
and Connect's instructions say so.

### Verified on 2026-11-29

Gemini CLI 0.71.1 ran headless (`-p`, `--yolo`) against a local Ixway, using
the files Connect writes.

- **Passthrough.** With `gemini-3.8-flash` on a Google backend, a two-turn
  tool session completed (list a directory, read a file). Both turns settled
  passthrough as `main`, threaded, harness `gemini_cli`. The second turn
  reported 8,378 implicitly cached tokens.
- **Translated.** With `gpt-oss:20b` on local Ollama, a translated
  `read_file` round trip completed. `qwen3-coder:30b` on Ollama answered, but
  its tool call came back as text. That is a limitation of that model's
  Ollama template, not of the translation.

## Terms: API key only

Google's Gemini CLI terms forbid reaching the services behind it (Gemini Code
Assist) through third-party tools with Gemini CLI OAuth. Google has banned
accounts for proxy use. Ixway therefore serves the public Gemini API with API
keys only:

- There is no `v1internal` / Code Assist route.
- Ixway never stores or relays Google OAuth tokens.
- Ixway has no subscription pool for Google plans.
- Connect never selects `oauth-personal`.

A Google-login Gemini CLI session never uses `GOOGLE_GEMINI_BASE_URL` in the
first place.
