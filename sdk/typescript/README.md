# Ixway Client for TypeScript

Install the first-party TypeScript conventions and structural telemetry
helpers. The package is not on npm. Each release ships its tarball in the
[SDK bundle](../../docs/releasing.md#sdk-packages) beside the container image.
Install that tarball, or build one from a checkout of this repository:

```console
cd sdk/typescript
npm ci && npm run build && npm pack
cd /path/to/your/app
npm install /path/to/ixway/sdk/typescript/ixway-client-0.1.0.tgz @opentelemetry/api
```

The package adds no model transport. Use your existing Anthropic, OpenAI, or
other compatible client against Ixway. Import structural spans and annotation
delivery from `@ixway/client`; the optional OpenAI Agents processor is exposed
at `@ixway/client/openai-agents`.

Verify discovery, model-key authentication, and ingress compatibility before
issuing a billable inference:

```console
export IXWAY_API_KEY='ixk_…'
npx ixway-doctor https://ixway.example --dialect responses --expect-model ixway/frontier
```

The doctor performs only `GET /.well-known/ixway` and authenticated `GET
/v1/models`, and never outputs the key. Use the separately minted `ixt_...`
credential for execution traces and annotations.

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

```typescript
import { EconomicsClient } from '@ixway/client';
const economics = new EconomicsClient('http://localhost:4003', process.env.IXWAY_API_KEY!);
const models = await economics.models();
const quote = await economics.quote({dialect: 'openai_chat', request: pendingBody});
// Inspect status, scope, expiry and cost.kind before forwarding data.token
// as x-ixway-quote on your identical chat request.
const receipt = await economics.receipt(requestId, receiptToken);
```

`evaluate(payload, quoteToken?, maxCostUsd?)` calls `/v1/systemone` once.
`advice(payload)` requests deterministic compaction advice. Results preserve
HTTP status, data and receipt headers; 202 is pending, and null is unknown.
On an HTTP error, `result.error` is Ixway's parsed error envelope,
`{type, message, details}` (also `parseError(body)`): branch on `type` and the
status, show `message` to a person, and never parse it. It is `null` on success.
A thrown transport error can leave a billable evaluation's outcome uncertain.
The endpoint must be an origin without `/v1`. See [the contract](../../docs/route-economics.md).

The doctor and economics clients send the model key only to the configured origin: plain `http://` is accepted for loopback and private-network hosts only (`localhost`, `127.0.0.0/8`, `::1`, RFC 1918 ranges, IPv6 unique-local and link-local addresses, and single-label or `.local`, `.lan`, `.internal`, `.home.arpa` names); public hosts need HTTPS. Redirects are never followed. The doctor requests `/v1/models` only: an instance descriptor whose `models_url` is anything else is refused with an error, and an absent or null `models_url` means `/v1/models`.
