# Anthropic-dialect wire fixtures

Real bytes, captured from a real Anthropic-dialect server — not hand-written.

These golden fixtures are captured from real passthrough traffic precisely
because the translated path's `Ixway.Egress.AnthropicSSEEncoder` *invents*
structure that does not exist in an OpenAI delta stream: block boundaries and
`index` values. Grading invented structure against hand-written expectations
only proves the encoder agrees with whoever wrote the expectations. These
fixtures are the independent oracle.

## Provenance

| File | Source | Captured |
| --- | --- | --- |
| `ollama_text_stream.sse` | Ollama 0.32.5, `gemma4:12b`, `POST /v1/messages`, `stream: true` | 2026-08-03 |
| `ollama_message.json` | same, non-streaming | 2026-08-03 |
| `ollama_model_not_found.json` | same, requesting a model that is not pulled | 2026-08-03 |

Ollama serves `/v1/messages` natively, so an Ollama-backed deployment can run
byte-faithful passthrough. These captures verify that fidelity per engine,
kept so a regression in the assumption is visible.

## What makes the stream fixture worth keeping

- **Two content blocks**, `thinking` then `text`, with their own
  start/delta/stop triples and ascending `index` values — the encoder has to
  synthesize exactly this shape, and a single-block fixture would not exercise
  block boundaries at all.
- **`input_tokens` changes mid-stream**: 7 in `message_start`, 22 in
  `message_delta`. That is the case the last-wins merge rule in
  `Ixway.Dialect.Anthropic.extract_usage/3` exists for, and no hand-written
  fixture would have thought to include it.
- **`thinking_delta`**, which carries reasoning content the normalized struct
  must pass through opaquely.

## Re-capturing

These are checked in deliberately: the suite must not need a running Ollama.
To refresh after an engine upgrade, re-run the requests in the table against a
local Ollama and inspect the diff — a change here means the passthrough
assumption moved, which is a finding, not a chore.
