# Ixway Client for Python

Install the first-party Python conventions and structural telemetry helpers.
The package is not on PyPI. Each release ships its wheel in the
[SDK bundle](../../docs/releasing.md#sdk-packages) beside the container image.
Install that wheel, or install from a checkout of this repository:

```console
pip install ./sdk/python
```

The package adds no model transport. Use Anthropic, OpenAI, or another
compatible client against Ixway, and use `ixway_observe` for execution spans,
gateway request-ID correlation, and append-only annotations. OpenAI Agents
users can install the optional adapter with `pip install
"./sdk/python[openai-agents]"`.

Before issuing a billable inference, verify discovery, authentication, and
dialect compatibility:

```console
export IXWAY_API_KEY='ixk_…'
ixway-doctor https://ixway.example --dialect responses --expect-model ixway/frontier
```

The doctor performs only `GET /.well-known/ixway` and authenticated `GET
/v1/models`. It never calls a provider. The model key is read from
`IXWAY_API_KEY` unless `--key` is supplied and is never included in output.

Telemetry helpers accept the paired `ixt_...` credential separately; a
telemetry credential cannot spend model budget.

## Managed routing discovery

The doctor retains full compatible model metadata, authenticated client policy,
and the effective default model alongside the original model-ID list
(`models`, `client_policy`, `default_model` in Python; `models`, `clientPolicy`,
`defaultModel` in TypeScript). A configured but unavailable default produces no
automatic selection. Explicit caller choices win. Profile names are discovered,
not inferred from provider names or standardized quality classes.

Durable batches use the same model key through the HTTP contract in
[Routing and batches](../../docs/routing-and-batches.md). Setting background
priority on an inference request does not submit durable work. The running
OpenAPI and conformance documents describe all four batch operations and the
validated per-item constraint headers.

### Route economics and typed inference

```python
from ixway_economics import EconomicsClient
client = EconomicsClient("http://localhost:4003", ixway_key)
models = client.models()
quote = client.quote({"dialect": "openai_chat", "request": pending_body})
receipt = client.receipt(request_id, receipt_token)
```

`evaluate(payload, quote_token=None, max_cost_usd=None)` calls `/v1/systemone`
once; `advice(payload)` requests deterministic advice. Results preserve status,
data and receipt headers. On an HTTP error, `result["error"]` is Ixway's parsed
error envelope, `{"type", "message", "details"}` (also `parse_error(body)`):
branch on `type` and the status, show `message` to a person, and never parse it.
It is `None` on success. Validate scope/expiry and `cost.kind`; only a sufficient
upper bound may pass a dollar gate. Forward the quote token on your own identical
chat request. Null remains unknown; 202 is pending. Transport errors can leave a
billable evaluation's outcome uncertain. No retries or redirects are automatic.
Use the instance origin without `/v1`. [Contract](../../docs/route-economics.md).

The doctor and economics clients send the model key only to the configured origin: plain `http://` is accepted for loopback and private-network hosts only (`localhost`, `127.0.0.0/8`, `::1`, RFC 1918 ranges, IPv6 unique-local and link-local addresses, and single-label or `.local`, `.lan`, `.internal`, `.home.arpa` names); public hosts need HTTPS. Redirects are never followed. The doctor requests `/v1/models` only: an instance descriptor whose `models_url` is anything else is refused with an error, and an absent or null `models_url` means `/v1/models`.
