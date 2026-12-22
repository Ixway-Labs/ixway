# Gemini API wire samples

**Recorded**, unmodified, from `generativelanguage.googleapis.com/v1beta` on
2026-11-29 against `gemini-3.8-flash` with an API key, which is not in any
file here. Request bodies are the `request_*.json` files.

| File | Request |
|---|---|
| `generate_text.json` | `:generateContent` with `request_text.json` |
| `stream_text.sse` | `:streamGenerateContent?alt=sse` with `request_text.json` (CRLF framing) |
| `stream_text_array.json` | `:streamGenerateContent` without `alt`, a JSON-array stream, with `request_text.json` |
| `generate_tool.json` | `:generateContent` with `request_tool.json` (a forced function call; Gemini 3 sends `functionCall.id`) |
| `stream_tool.sse` | `:streamGenerateContent?alt=sse` with `request_tool.json` |
| `stream_thinking.sse` | `:streamGenerateContent?alt=sse` with `request_thinking.json` (`thoughtsTokenCount`, thought signatures) |
| `count_tokens.json` | `:countTokens` |
| `error_invalid_key.json` | HTTP 400, invalid API key |
| `error_permission_denied.json` | HTTP 403, no key, on a stream request (served as `text/event-stream`) |
| `error_model_retired.json` | HTTP 404, a model no longer offered to new keys |

Anything else a test needs, a cached-content count for example, is
**constructed** in the test and labelled there. The live API returned no
implicit cache hit while these were recorded.
