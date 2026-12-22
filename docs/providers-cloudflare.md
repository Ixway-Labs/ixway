# Cloudflare Workers AI

Ixway connects directly to the account-scoped Workers AI REST API. No Worker
must be deployed. This is a first-class `cloudflare_workers_ai` inference
provider, separate from Cloudflare AI Gateway and Ixway's Clef routing adapter.

## Connect an account

In **Gateway → Providers & Models → Add provider**, choose **Cloudflare
Workers AI**, enter your 32-character Cloudflare Account ID, and select or save
an API token. Cloudflare's REST setup guide specifies **Workers AI Read** and
**Workers AI Edit** token permissions. Tokens use Bearer authentication and are
stored through the existing credential vault; do not paste them into topology.

Check the connection, select chat models, review prices, and save. Discovery
uses `/ai/models/search`, filtering for Text Generation, with bounded pagination.
A model-list read is not an inference qualification or proof of quota. Failed
discovery retains catalogue/configured suggestions and reports the failure;
it does not claim those models were checked against the account.

For advanced topology, an OpenAI Chat backend can be configured as:

```json
{
  "id": "workers-ai",
  "provider": "cloudflare_workers_ai",
  "dialect": "openai_chat",
  "engine": "cloud",
  "location": "cloud",
  "base_url": "https://api.cloudflare.com/client/v4/accounts/0123456789abcdef0123456789abcdef/ai/v1",
  "auth": {"type": "bearer", "env": "CLOUDFLARE_API_TOKEN"},
  "models": ["@cf/openai/gpt-oss-20b"]
}
```

Use your own Account ID and a server environment variable or vault reference.
The endpoint may end in `/ai` or `/ai/v1`; Ixway normalizes the version prefix
for both passthrough and translated requests. The full model ID, including
`@cf/`, is retained. Provider-native format uses the same Chat API through
ReqLLM; an explicit account endpoint is required in either format.

## Supported surface and limits

This integration is **chat generation**, buffered and streaming. Model-specific
tools, reasoning, vision and streaming depend on model evidence and operator
qualification, not provider registration. Catalogue entries are not account
entitlements. Check tool round trips and cancellation on the actual model before
routing agent workloads to it.

Observed live on 2026-11-29: Workers AI answers a tool call with
`"content": null` on the assistant message and then rejects that same
message on the next turn (`Type mismatch of '/messages/1/content', 'string'
not in 'null'`, HTTP 400). OpenAI Chat allows `null` there, and passthrough
relays client bytes unchanged, so clients must send `"content": ""` on
assistant tool-call turns to this provider. Tool arguments may also arrive
as a JSON-encoded string inside the arguments string.

Matching OpenAI Chat requests preserve provider fields and response bytes,
including `options.rejectIfBusy` when supplied. Ixway does not enable it
implicitly, add retries, or infer a quota. Cross-dialect clients use Ixway's
existing translation and loss reporting; this is not native Anthropic or native
Responses support. Provider-specific Chat extensions are not promised across
translation.

Native Cloudflare Responses, arbitrary `/run` tasks, embeddings, speech and
images are outside this adapter. Cloudflare's separate Responses API has its
own model and streaming limitations; do not configure a Responses wire dialect
on this backend.

## Usage and prices

Provider-reported usage is authoritative. Missing usage or rates remain unknown
or **UNPRICED**. The existing price seeder uses effective-dated, backend-scoped
catalogue rates with provenance; inspect or override these through the usual
pricing controls.

Published token rates value model usage; they do not reconcile a Cloudflare
invoice. Cloudflare bills Workers AI in Neurons and applies account allowances.
Ixway does not track the shared daily free allowance, assign it to keys, or
convert it into zero model rates.

References: [OpenAI compatibility](https://developers.cloudflare.com/workers-ai/configuration/open-ai-compatibility/),
[REST setup](https://developers.cloudflare.com/workers-ai/get-started/rest-api/),
[model search](https://developers.cloudflare.com/api/resources/ai/subresources/models/methods/list/),
[pricing](https://developers.cloudflare.com/workers-ai/platform/pricing/), and
[reject busy requests](https://developers.cloudflare.com/workers-ai/features/reject-if-busy/).
