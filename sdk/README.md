# ixway client SDKs and instrumentation helpers

The client packages, Connect tool and conformance files in this directory are
licensed under [Apache-2.0](LICENSE). You can use them in commercial applications.

To connect existing coding harnesses, use **[Ixway Connect](connect/README.md)**:
one interactive setup for 21 harnesses, among them Codex, Claude Code, Cursor,
OpenCode, Pi, Lemieux, Aider, Gemini CLI and Qwen Code, with companion skills,
connection checks and guarded rollback. Fourteen are configured directly; for
the other seven, Cursor and six editor agents, Connect writes a private receipt
to paste from. This package is independent of instrumentation below.

The standard OpenTelemetry SDK and OTLP/HTTP exporter are the protocol. These
helpers only name ixway's small set of stable attributes, propagate W3C context
into model calls, and attach the gateway's response ID to the active model
span. They do not define a private transport.

Model gateway configuration is independent from these helpers. An ordinary
Lemieux/`lmx` session pointed at ixway needs only its `ixk_` model credential;
it does not need an OTel SDK, an exporter, an `ixt_` credential, or synthetic
trace context. An application embedding Lemieux may explicitly attach
`Lemieux.OpenTelemetry` to the host's existing tracer provider, but
`ixway_client` deliberately has no compile-time or runtime dependency on
Lemieux. See the [three deployment recipes](../docs/execution-observability.md#lemieux-three-deliberately-separate-modes).

[`elixir/`](elixir/README.md), [`python/`](python/README.md), and
[`typescript/`](typescript/README.md) are independently versioned, installable
packages. All three provide a non-billable discovery check, structural
instrumentation, annotation delivery, and optional framework adapters while
leaving model transport with the application's existing client. Configure the
exporter for `https://IXWAY/v1/traces` and pass a telemetry credential as
`Authorization: Bearer ixt_...`.

The language-neutral names that must remain compatible live in
[`conformance/client_contract.json`](conformance/client_contract.json), with
terminal and error behavior in
[`conformance/streaming_contract.json`](conformance/streaming_contract.json).

Content capture is off by default. The helpers emit names, versions, timing,
status, and correlation only; application code must explicitly add any input
or output attributes, and the server still applies its project retention tier.

Both modules also expose an `AnnotationClient` for append-only outcomes,
feedback, and artifact metadata. Delivery uses the project telemetry credential
on a single background worker. Call its `flush()` before a short-lived process
exits; call the module-level `flush()`/your OpenTelemetry provider's force-flush
for spans as well. Annotation payloads require explicit idempotency keys, source
and rubric identity instead of inventing a universal success score.

## OpenAI Agents native processors

`python/ixway_openai_agents.py` and
`typescript/ixway-openai-agents.ts` adapt the OpenAI Agents SDK's native trace
processor callbacks into OTLP/HTTP spans. Install them with
`install_openai_agents_processor(...)` or
`installOpenAIAgentsProcessor(options)`. The add operation keeps the SDK's
default exporter in place; use the SDK's replace operation separately only
when that is intentional.

The processors export on a serialized background lane and surface delivery
errors from `force_flush()`/`forceFlush()`. They exclude native inputs, outputs,
handoff payloads, and function payloads by default. Enabling content at the
processor only makes it eligible for the server's independent retention and
sampling policy.

LangChain/LangGraph and OpenInference already emit standard OpenTelemetry, so
they need no ixway transport package. The server's versioned adapter boundary
normalizes their structural conventions; the operator guide documents the
resource and metadata assertions that make comparisons stable.

## Route economics and public System One

The clients expose explicit helpers for quotes, key-owned receipts, optional
compaction advice, System One discovery and unary typed evaluations. See the
[wire contract](../docs/route-economics.md) and
[economics conformance file](conformance/economics_contract.json). These helpers
make no automatic retries, redirects or compaction decisions. Applications must
preserve unknown costs, validate quote scope/expiry, and forward quote/cap headers
on their own chat transport. Provider SDKs remain application choices.
