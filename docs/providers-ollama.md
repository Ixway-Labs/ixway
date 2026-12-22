# Ollama Cloud topology template

This is a parser-tested configuration example, not an entitlement or live
provider claim. Model IDs were selected in a historical account snapshot;
replace them with exact models independently verified for your account before
use. Local Ollama setup and hardware custody are in [local inference](local-inference-fleet.md).

Use `engine: "cloud"` for cloud service even when its API is Ollama-shaped.
Both legs declare `"provider": "ollama_cloud"`, the bundled catalogue's Ollama
Cloud identity. Fixed catalogue rates can seed prices. The DeepSeek V4 Pro and
V4.1 Flash families have weekday peak and off-peak rates. Automatic flat-rate
seeding skips those models and their dated tags. An unlisted model such as
`deepseek-v4-flash:0731` also stays UNPRICED without a declared tariff.
Choose the wire dialect separately from engine/location. The Anthropic leg is translated through the
Anthropic encoder and both legs send the key as Bearer, which Ollama Cloud
requires (see the OpenAI-compatible providers guide).

## Importable example

`gateway.topology` replaces the entire stored topology. On a populated
installation merge backend objects by ID into its current document, preserving
unrelated backends, aliases, intents, capabilities and defaults. Create the
referenced secret through the existing secret-management surface; no credential
is included here. Preview the complete merged document and review its revision
before publishing it.

<!-- ollama-cloud-topology:start -->
```json
{
  "backends": [
    {
      "id": "ollama-cloud-anthropic",
      "provider": "ollama_cloud",
      "dialect": "anthropic",
      "engine": "cloud",
      "base_url": "https://ollama.com",
      "auth": {"type": "bearer", "secret": "ollama_cloud_api_key"},
      "models": ["gemma4:31b", "deepseek-v4-flash:0731"],
      "supports_count_tokens": false,
      "priority": 14
    },
    {
      "id": "ollama-cloud",
      "provider": "ollama_cloud",
      "dialect": "openai_chat",
      "engine": "cloud",
      "base_url": "https://ollama.com",
      "auth": {"type": "bearer", "secret": "ollama_cloud_api_key"},
      "models": [
        "deepseek-v4-pro:0813",
        "glm-5.3",
        "gpt-oss:120b",
        "kimi-k2.7-code"
      ],
      "supports_count_tokens": false,
      "priority": 40
    }
  ],
  "aliases": [],
  "intents": [],
  "catalog_defaults": {},
  "declared_capabilities": [],
  "intent_mappings": [],
  "policies": [],
  "default_policy": null,
  "holdout": null,
  "baseline": null
}
```
<!-- ollama-cloud-topology:end -->

The template intentionally has no routing strategy, class or enforcement mode.
A catalog entry or advertised tool flag does not establish task quality.
Anthropic and Chat legs are separate; Responses ingress to a Chat backend needs
its own translated stream/tool test. Confirm current provider endpoints and
supported features before use.

## Validate and qualify

A source test checks that the persisted topology parser accepts this template,
without contacting Ollama or altering settings
([testing guide](testing.md#provider-configuration-and-system-one-checks)).
That proves the template's shape, not the provider. A bounded, authorized provider canary separately exercises
buffered and streamed output, tools/results, error recovery, finish/usage and
pricing coverage. Record the exact backend/model/dependency and preserve
unknown costs. A catalog match alone does not close it.

Start quality-based routing in shadow; use [the qualification protocol](routing-qualification.md)
before recommending enforcement. Judge changes need new generation/provenance
and evidence. Unknown verdicts retain the requested floor.
