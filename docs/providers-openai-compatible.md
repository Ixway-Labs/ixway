# OpenAI-compatible providers

Most hosted inference APIs speak OpenAI Chat Completions, and many also
speak Anthropic Messages or OpenAI Responses. Ixway reaches all of them
through one generic path: a backend with a raw `dialect`, an endpoint, a
credential scheme and, where the bundled catalogue (llm_db) knows the
provider, a logical `provider` for catalogue and pricing identity. No
provider here has its own code path. Configuration reference:
[providers and models](configure/providers-and-models.md).

Every base URL below was read from the provider's documentation on
2026-11-26 (sources at the end). Providers change these; check before
relying on one. Rows marked **live** passed the [live provider suite](#live-tests)
with a real key on 2026-11-29; the others have not been run live. Contract tests prove what
Ixway does with each documented shape; only a live run (below) proves the
provider still sends it.

## Adding one

In Gateway › Providers & Models › Cloud Providers, choose **Add
provider**, then pick the provider from **More providers**. The preset fills
the provider, the OpenAI Chat format, the endpoint (and its API prefix),
the credential scheme and the conventional environment variable. Paste the
key, check the connection, choose models. The same fields in a topology
document:

```json
{
  "id": "zai",
  "provider": "zai",
  "dialect": "openai_chat",
  "base_url": "https://api.z.ai",
  "api_prefix": "/api/paas/v4",
  "auth": {"type": "bearer", "env": "ZAI_API_KEY"}
}
```

Omit `models` to follow the provider's catalogue, or list exact ids.

### Base URLs and `api_prefix`

A raw-dialect backend sends `<base_url><api_prefix><operation>`, where the
operation is `/chat/completions`, `/responses`, `/completions` or
`/models`, and `api_prefix` defaults to `/v1`. Translation through ReqLLM
uses the same `<base_url><api_prefix>` as its API base, so both paths reach
the same place.

- Paste the documented API base either way: a `base_url` that already ends
  in the prefix (`https://api.groq.com/openai/v1`, or
  `https://api.z.ai/api/paas/v4` with `api_prefix: "/api/paas/v4"`) is
  trimmed when the backend is built, so `/v1` is never doubled.
- `api_prefix: "/"` means operations sit directly under `base_url`
  (DeepSeek documents `https://api.deepseek.com/chat/completions`).
- An Anthropic-format backend's `base_url` is the URL its Anthropic SDK
  takes (`https://api.deepseek.com/anthropic`); `/v1/messages` is appended.
  A pasted trailing `/v1` is trimmed; `api_prefix` is refused there.
- `upstream_path` still replaces the whole path for one backend (ChatGPT
  Codex). A backend with `upstream_path` keeps its `base_url` exactly as
  written.

### Provider identities

`provider` gives a backend its catalogue (an omitted `models` list follows
it) and its pricing identity. An explicit wire and endpoint can use any
bundled catalogue identity, including Together AI, DeepInfra, Hugging Face,
Baseten, SambaNova, Nebius, Novita and Ollama Cloud. The preset declares the
hosted wire and credential. Native backends use the registered ReqLLM adapter
or ReqLLM's per-model catalogue execution contract. Check account access and
published prices for the deployment. The Perplexity Orchestrator preset leaves
the pricing identity empty because the matching tariff is unverified.

### When `transport_provider` is needed

`provider` stays the routing and pricing identity, but translation uses
that provider's ReqLLM adapter. Where the adapter speaks a different wire
from the endpoint, set `transport_provider`:

- Google (Gemini's OpenAI-compatible API), Cohere's Compatibility API,
  Bedrock's OpenAI routes and Azure's v1 API: `transport_provider: "openai"`.
  The presets set it.
- A ReqLLM provider's Anthropic-compatible route (DeepSeek, Moonshot, Z.ai,
  MiniMax, Fireworks): `transport_provider: "anthropic"`. Without it a
  translated request is encoded for Chat Completions and sent to the
  Anthropic URL. A catalogue identity without a registered adapter follows the declared wire.

## Provider table

Verified column: **contract** means a stub-upstream test through the real
gateway plug covers this provider's documented quirk profile
(`test/ixway_web/plugs/gateway_openai_compatible_test.exs`); **contract
(shape)** means that profile is covered through another provider's backend
that documents the same shape; **preset**
means only the preset itself is tested; **live** means the whole live suite
below passed with a real key on 2026-11-29; **needs a key** means no live run
exists.

| Provider | `provider` | Base URL (`api_prefix`) | Dialects | Auth | Env key | Known quirks | Verified |
|---|---|---|---|---|---|---|---|
| Groq | `groq` | `https://api.groq.com/openai` | Chat, Responses (stateless) | Bearer | `GROQ_API_KEY` | `x_groq`; timing fields in usage; 400 on `logprobs`, `logit_bias`, `messages[].name`; retires models the catalogue still lists | contract; live |
| DeepSeek | `deepseek` | `https://api.deepseek.com` (`/`) | Chat; Anthropic at `/anthropic` | Bearer; Anthropic also `x-api-key` | `DEEPSEEK_API_KEY` | `reasoning_content` must be echoed on tool turns; `prompt_cache_hit/miss_tokens` | contract; needs a key |
| xAI | `xai` | `https://api.x.ai` | Chat (legacy), Responses | Bearer | `XAI_API_KEY` | `reasoning_content`; `cost_in_usd_ticks` | preset; needs a key |
| Mistral | `mistral` | `https://api.mistral.ai` | Chat, Responses (preview) | Bearer | `MISTRAL_API_KEY` | reasoning as typed `thinking` chunks | preset; needs a key |
| Fireworks AI | `fireworks_ai` | `https://api.fireworks.ai/inference` | Chat, Responses; Anthropic at `/inference` | Bearer | `FIREWORKS_API_KEY` | usage on the finish chunk; default `truncate` lowers `max_tokens` | contract (shape); needs a key |
| Cerebras | `cerebras` | `https://api.cerebras.ai` | Chat | Bearer | `CEREBRAS_API_KEY` | `delta.reasoning`; `time_info`; errors are a bare `{"message","type"}` | contract; live |
| Together AI | `togetherai` | `https://api.together.ai` | Chat, Responses; Anthropic at root | Bearer; Messages also `x-api-key` | `TOGETHER_API_KEY` | `reasoning` or `reasoning_content` by model | contract (tools); needs a key |
| DeepInfra | `deepinfra` | `https://api.deepinfra.com` (`/v1/openai`) | Chat; Responses at `/v1`; Anthropic at `/anthropic` | Bearer; Anthropic also `x-api-key` | `DEEPINFRA_API_KEY` | usage on the finish chunk | contract; live |
| Hugging Face router | `huggingface` | `https://router.huggingface.co` | Chat, Responses (beta); Anthropic at root | Bearer only | `HF_TOKEN` | `:provider`/`:cheapest` suffixes; model id rewritten upstream | contract; needs a key |
| Moonshot / Kimi | `moonshotai` | `https://api.moonshot.ai` | Chat, Responses (K3); Anthropic at `/anthropic` | Bearer | `MOONSHOT_API_KEY` | `choices[].usage`; K3 rejects temperature other than 1 | contract; needs a key |
| Z.ai | `zai` | `https://api.z.ai` (`/api/paas/v4`) | Chat; Responses at `/api/v1`; Anthropic at `/api/anthropic` | Bearer | `ZAI_API_KEY` | usage only on the finish chunk; key type decides billing | contract; needs a key |
| MiniMax | `minimax` | `https://api.minimax.io` | Chat, Responses; Anthropic at `/anthropic` | Bearer | `MINIMAX_API_KEY` | `base_resp` errors; `include_usage` off by default | contract (errors); needs a key |
| Alibaba Model Studio | `alibaba` | `https://dashscope-intl.aliyuncs.com/compatible-mode` | Chat; Anthropic at `/apps/anthropic` | Bearer | `DASHSCOPE_API_KEY` | region-locked keys; many `extra_body` fields | preset; needs a key |
| Cohere (Compatibility API) | `cohere`, `transport_provider: openai` | `https://api.cohere.ai/compatibility` | Chat | Bearer | `COHERE_API_KEY` | no `n`, `parallel_tool_calls`; `reasoning_effort` none or high | preset; needs a key |
| SambaNova | `sambanova` | `https://api.sambanova.ai` | Chat, Responses; Anthropic at root (header unverified) | Bearer | `SAMBANOVA_API_KEY` | unknown parameters return 400 | preset; needs a key |
| Nebius Token Factory | `nebius` | `https://api.tokenfactory.nebius.com` | Chat, Responses | Bearer | `NEBIUS_API_KEY` | `{"detail": ...}` errors | contract (errors); needs a key |
| Novita AI | `novita_ai` | `https://api.novita.ai` (`/openai/v1`) | Chat; Anthropic at `/anthropic` | Bearer | `NOVITA_API_KEY` | per-model endpoint support | preset; needs a key |
| Baseten | `baseten` | `https://inference.baseten.co` | Chat, Responses; Anthropic at root | Bearer only | `BASETEN_API_KEY` | errors after HTTP 200; 529 load shed | preset; needs a key |
| Perplexity Orchestrator | none (custom) | `https://api.perplexity.ai/orchestrator` | Chat, Responses; Anthropic at `/orchestrator` | Bearer | `PERPLEXITY_API_KEY` | unpriced; `x-ratelimit-*` on success only | preset; needs a key |
| Gemini (OpenAI-compatible) | `google`, `transport_provider: openai` | `https://generativelanguage.googleapis.com` (`/v1beta/openai`) | Chat | Bearer | `GEMINI_API_KEY` | Google error envelope (a JSON list); thinking in `extra_body`; thinking counted only in `total_tokens`; `/models` ids carry `models/` | contract; live |
| OpenRouter | `openrouter` | `https://openrouter.ai/api` | Chat, Responses, Anthropic | Bearer | `OPENROUTER_API_KEY` | SSE comments; `usage.cost`; errors inside HTTP 200 | contract; live |
| Ollama Cloud | `ollama_cloud` | `https://ollama.com` | Chat; Anthropic at root | Bearer only | `OLLAMA_API_KEY` | see the Ollama Cloud template | contract (Anthropic translation); needs a key |
| AWS Bedrock (API key) | `amazon_bedrock`, `transport_provider: openai` | `https://bedrock-runtime.REGION.amazonaws.com/openai` | Chat, Responses; Anthropic at `/anthropic` | Bearer; Anthropic route `x-api-key` | `AWS_BEARER_TOKEN_BEDROCK` | per-model route support; no `/models` on runtime | contract (Anthropic route); needs a key |
| Azure OpenAI (v1 API) | `azure`, `transport_provider: openai` | `https://RESOURCE.openai.azure.com/openai` | Chat, Responses; Claude at `RESOURCE.services.ai.azure.com/anthropic` | `api-key` or Bearer | `AZURE_API_KEY` | `model` is the deployment name | preset; needs a key |
| Local Ollama | none or `ollama` | `http://localhost:11434` | Chat, Responses, Anthropic | none | none | `reasoning`; ignores `max_completion_tokens` | live (local) |
| vLLM, llama.cpp, LM Studio | none, `vllm`, `lmstudio` | `http://host:port` | Chat, Responses, Anthropic | none or Bearer (vLLM Bearer only) | none | llama.cpp integer `error.code` | contract (llama.cpp errors) |

Cloudflare Workers AI (its own preset, [Cloudflare guide](providers-cloudflare.md))
also passed live on 2026-11-29, except that it rejects `"content": null` on an
assistant tool-call turn, which the guide describes.

## What settlement sees

Passthrough settles from the provider's own usage object; translation
settles Anthropic-shaped usage, where input excludes cache reads. From the
contract tests:

- Usage on a final chunk with empty `choices` and usage on the finish chunk
  both settle. Groq usage under `x_groq.usage` also settles.
- DeepSeek's `prompt_cache_hit_tokens` settles as a cache read on
  passthrough and on both buffered and streamed translation.
- OpenRouter's in-200 stream error settles as an upstream error. MiniMax's
  nonzero `base_resp.status_code` inside HTTP 200 settles as an upstream error.
- Non-OpenAI error envelopes (Nebius `{"detail": ...}`, llama.cpp's integer
  `code`) are relayed unchanged on passthrough and settle as upstream errors.
- `usage.cost` (OpenRouter) and `cost_in_usd_ticks` (xAI) are recorded with
  the raw usage but do not price a request; prices come from the catalogue.
- A `total_tokens` above `prompt_tokens + completion_tokens` is thinking the
  endpoint left out of `completion_tokens`. Gemini's OpenAI layer reports
  `completion_tokens: 2, total_tokens: 394` for 381 thought tokens, which
  Google bills as output. The difference settles as output and reasoning,
  on passthrough and translation alike. A total that adds up is left alone.
- Cerebras's bare error and Cloudflare's `errors` list are relayed unchanged
  and settle as upstream errors.

## Live tests

The live provider suite runs, for every preset whose credential is set, these
cases through the gateway with the preset's native ingress:

- `buffered`, `streamed`: a one-word chat, at most 32 output tokens.
- `tool`, then `tool_result`: a tool-call turn and the follow-up turn that
  returns the tool's output (the model's own call when it made one, so
  provider signatures round-trip). Tool turns allow 256 output tokens so
  reasoning models reach the call.
- `responses`, `responses_stream`: OpenAI Responses ingress translated onto
  the provider's Chat backend. A capped answer ends with
  `response.incomplete`, which counts as a terminal event.
- `cache_warm`, `cache`: the same ~1.5k-token prefix twice.
- `embeddings`: when an embedding model is known.
- `bad_model`, `bad_key`: an unknown model and an invalid credential.

Served cases must return 200 with a well-formed body and settle successfully,
with a cost or an explicit UNPRICED mark, and settled usage that accounts for
the provider's own `prompt_tokens`, `total_tokens` and cached-token count.
Refusals must be relayed as a 4xx with the provider's JSON error and settle
as errors. Whether a model called the tool or hit the cache is reported, not
asserted. The suite seeds catalogue prices for the configured connection, as
an operator's price refresh would, and prints settled tokens, cost and
per-provider spend.

Maintainers run the suite from a source checkout with keys for the
providers to check; its variables and command are in the
[testing guide](testing.md#live-provider-suite). A full run over six hosted providers cost under $0.01 on 2026-11-29.

## Sources

Read 2026-11-26: Groq console.groq.com/docs/openai; DeepSeek
api-docs.deepseek.com and its anthropic_api guide; xAI docs.x.ai/docs/api-reference;
Mistral docs.mistral.ai/api; Fireworks docs.fireworks.ai/tools-sdks/openai-compatibility;
Cerebras inference-docs.cerebras.ai/resources/openai; Together
docs.together.ai/docs/openai-api-compatibility; DeepInfra docs.deepinfra.com/chat/overview;
Hugging Face huggingface.co/docs/inference-providers/tasks/chat-completion;
Moonshot platform.kimi.ai/docs/api/chat; Z.ai docs.z.ai/api-reference/llm/chat-completion;
MiniMax platform.minimax.io/docs/api-reference/text-openai-api; Alibaba
alibabacloud.com/help/en/model-studio/base-url; Cohere docs.cohere.com/docs/compatibility-api;
SambaNova docs.sambanova.ai/docs/en/features/openai-compatibility; Nebius
docs.tokenfactory.nebius.com; Novita docs.novita.ai/guides/llm-api; Baseten
docs.baseten.co/development/model-apis/overview; Perplexity
docs.perplexity.ai/docs/orchestrator/quickstart.md; Gemini aistudio.google.com/docs/openai;
OpenRouter openrouter.ai/docs/api/reference/overview; Ollama
docs.ollama.com/api/openai-compatibility; Bedrock
docs.aws.amazon.com/bedrock/latest/userguide/inference-chat-completions.html;
Azure learn.microsoft.com/en-us/azure/foundry/openai/api-version-lifecycle.
