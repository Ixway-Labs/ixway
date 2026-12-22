# OpenAI- and Anthropic-compatible provider fixtures

Served by `Ixway.CompatibleStubProvider` to
`IxwayWeb.Plugs.GatewayOpenAICompatibleTest`.

## Provenance

**Constructed, not recorded.** No provider credentials existed on the machine
that wrote these. Each file below was written by hand from the provider's
published API documentation, read on 2026-11-26, to reproduce the documented
quirk. Ids, counts and timestamps are invented; field names and placement
follow the documentation. Where the documentation was silent or the shape is
unverified, that is stated. A passing contract test proves what Ixway does with
the documented shape, not that the provider still sends it; only
`mix test.live` with a key can.

| File | Quirk | Documentation (2026-11-26) |
| --- | --- | --- |
| `final_usage.sse` | usage on a final chunk with `choices: []`, `usage: null` before it | huggingface.co/docs/inference-providers/tasks/chat-completion; developers.openai.com chat completions reference |
| `finish_usage.sse` | usage on the `finish_reason` chunk, `choices` non-empty | docs.deepinfra.com/chat/streaming.md; docs.fireworks.ai/api-reference/post-chatcompletions |
| `deepseek.sse`, `deepseek.json` | `reasoning_content`; `prompt_cache_hit_tokens` / `prompt_cache_miss_tokens` | api-docs.deepseek.com/guides/thinking_mode; api-docs.deepseek.com/api/create-chat-completion |
| `cerebras.sse` | `delta.reasoning`; non-standard `time_info` (usage placement in the stream unverified) | inference-docs.cerebras.ai/api-reference/chat-completions |
| `openrouter.sse` | `: OPENROUTER PROCESSING` comments (comment text from memory, unverified); `reasoning`; `usage.cost` on a content-free final chunk | openrouter.ai/docs/api/reference/overview |
| `openrouter_midstream_error.sse` | top-level `error` plus `finish_reason: "error"` inside HTTP 200 | openrouter.ai/docs/api/reference/errors-and-debugging |
| `groq.sse` | `x_groq` on first and last chunks; timing fields in `usage` | console.groq.com/docs/api-reference |
| `groq_x_groq_only.sse` | usage only under `x_groq.usage` (historical shape; unverified) | console.groq.com/docs/api-reference |
| `moonshot.sse` | `choices[].usage` on the choice's final chunk, then the `include_usage` chunk | platform.kimi.ai/docs/api/chat |
| `zai.sse` | `reasoning_content`; usage only on the `finish_reason` chunk | docs.z.ai/guides/capabilities/streaming.md |
| `tool_call.sse`, `tool_call.json`, `answer.json` | an OpenAI-shaped tool call and the answer after its result | developers.openai.com chat completions reference |
| `nebius_401.json` | FastAPI `{"detail": ...}` error | docs.tokenfactory.nebius.com (401/404 shape probed unauthenticated) |
| `minimax_base_resp.json` | `base_resp{status_code,status_msg}` inside HTTP 200 (code 1004 from the error-code table; message text invented) | platform.minimax.io/docs/api-reference/errorcode.md |
| `llamacpp_401.json` | OpenAI-like error with an integer `code` (quoted from the server source) | github.com/ggml-org/llama.cpp tools/server/README.md |
| `responses.json` | a minimal OpenAI Responses answer | developers.openai.com responses reference |

## Recorded

These are real bytes, captured unmodified from a local Ollama 0.40.6 server
(`http://localhost:11434`) on 2026-11-26 with model
`NitrAI/VibeThinker-3B:latest`, prompt "Reply with one word: ready":

| File | Request |
| --- | --- |
| `ollama_chat_stream.sse` | `POST /v1/chat/completions`, `stream: true`, `stream_options.include_usage`, `max_tokens: 12` |
| `ollama_responses.json` | `POST /v1/responses`, `max_output_tokens: 16` |
| `ollama_message.json` | `POST /v1/messages`, `max_tokens: 16` |

The model reasons inline (`<think>`), so each answer stops at its token cap.

### Hosted, recorded by the live suite on 2026-11-29

Real response bytes from `mix test.live` runs (or a direct request with the
same body), with response ids and request ids replaced and no credential in
any file. Nothing else was changed.

| File | Provider and request | Quirk |
| --- | --- | --- |
| `gemini_thinking.json`, `gemini_thinking.sse` | Gemini OpenAI-compatible API, `gemma-4-31b-it`, `max_tokens: 32`, "Reply with one word: ready" | `completion_tokens: 0`, `total_tokens: 36`: thought tokens appear only in the total, with no reasoning detail; the stream repeats a running usage on every chunk |
| `cerebras_404.json` | Cerebras, unknown model | bare `{"message", "type", "param", "code"}` error with no `error` wrapper |
| `cloudflare_400.json` | Cloudflare Workers AI, unknown model | `{"errors": [...], "success": false}` envelope (task id zeroed) |
