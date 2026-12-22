# Documentation

Read the document for the task in front of you. Code, module docs and tests own
implementation behavior; these guides explain how to use it and the contracts
that cross modules. Operators installing and running Ixway can start from the
published documentation site at [docs.ixway.ai](https://docs.ixway.ai), which
carries the operator guides and the configuration guide.

## Start here

| Need | Document |
|---|---|
| Install and send a first request | [README](https://github.com/Ixway-Labs/ixway/blob/main/README.md) |
| Product purpose, audiences and the OSS/hosted boundary | [Architecture: purpose and audiences](architecture.md#purpose-and-audiences) |
| Engineering contracts and module seams | [Architecture](architecture.md) |
| Unfinished work and acceptance gates | [Roadmap](roadmap.md) |
| Architectural choices and trade-offs | [Decision registry](adr/architecture-decisions.md) |

## Operate and integrate

| Need | Document |
|---|---|
| Configure the running application; ask about settings | [Configuration guide](configure/how-ixway-is-configured.md) and its [request walkthrough](configure/a-requests-path.md); [set up from a coding harness](configure/coding-harness-mcp.md) through the control MCP |
| Install, upgrade, recover and cluster | [Small-team self-hosting](team-self-hosting.md), [deployment reference](deployment.md), [versions and verified builds](deployment.md#versions-and-verified-builds) |
| Manage keys, settings and credentials | [API keys](api-keys.md), [operability](operability.md), [organization sign-in](organization-sign-in.md), [external management](management.md) |
| Client protocol, errors, discovery and telemetry | [API](api.md), [execution observability](execution-observability.md), [Ixway Connect](https://github.com/Ixway-Labs/ixway/blob/main/sdk/connect/README.md) |
| Providers and model selection | [Providers and models](configure/providers-and-models.md), [routing profiles](configure/routing-profiles.md), [OpenAI-compatible providers](providers-openai-compatible.md), [Cloudflare Workers AI](providers-cloudflare.md), [NVIDIA](providers-nvidia.md), [Ollama Cloud template](providers-ollama.md) |
| Local engines, replicas and finite qualification | [Local inference](local-inference-fleet.md) |
| Subscription relay, pools and quota observations | [Claude Code relay](claude-subscription-relay.md), [Subscription pooling](subscription-pooling.md), [Codex lifecycle](codex-pooling.md), [usage producer contract](subscription-usage.md) |
| Quotes, receipts and price approvals | [Route economics](route-economics.md) |
| Scheduling, custody and durable jobs | [Routing and batches](routing-and-batches.md) |
| Judge setup and routing validation | [Judges and experiments](configure/judges-and-experiments.md), [System One strategy](configure/routing-strategy-system-one.md), [qualification protocol](routing-qualification.md) |
| Ask, extraction and work projects | [Ask](ask.md), [Intelligence settings](configure/intelligence.md), [work projects](configure/intelligence.md#work-projects) |
| Metrics, gateway overhead and workload envelopes | [Metrics](metrics.md), [performance](performance.md), [local benchmarks](local-benchmarks.md), [workload qualification](workload-qualification.md) |
| Isolated demonstration data and observed-work rehearsal | [Demo](demo.md) |
| Contribute source or UI | [Contributing](https://github.com/Ixway-Labs/ixway/blob/main/CONTRIBUTING.md), [agent guidelines](https://github.com/Ixway-Labs/ixway/blob/main/AGENTS.md), [testing](testing.md), [design system](design-system.md) |
| Cut and verify a release | [Releasing](releasing.md) |

## Architecture decisions

The [decision registry](adr/architecture-decisions.md) groups the rationale
by engineering question. Its [lookup](adr/architecture-decisions.md#decision-lookup)
preserves numbered references from source code, including older clause names
and decisions that have been superseded. The
[changelog](https://github.com/Ixway-Labs/ixway/blob/main/CHANGELOG.md)
records releases.

## Maintenance

- Update an existing guide for changed behavior. Put cross-module invariants in
  architecture, detailed mechanisms in module docs/tests and setting defaults
  in the compiled settings reference. Keep one owner for each fact.
- Verify capability and "not built" claims against the owning code/tests before
  carrying them forward. Read dependency identity from `mix.lock` and runtime
  policy from `priv/runtime.exs`; dated research pins and UI previews do not
  establish today's behavior. Distinguish implemented source from qualified
  model, provider and deployment outcomes.
- Roadmap rows contain only remaining work, its trigger and the evidence that
  closes it. Remove shipped rows; do not append a run diary or copy test counts.
- Record a new architectural decision only when alternatives or a compatibility,
  trust or product boundary need lasting rationale. Add it to the registry;
  preserve earlier IDs/rationale and explicitly name any superseded contract.
  A bug fix, test repair or ordinary implementation step needs no new ADR.
- Keep dated campaigns, raw reports, wireframes and dispatch notes out of the
  default guide tree. Retain reproducible evidence in its owning fixture or
  artifact store and link its immutable identity when a current claim needs it.
- Preserve published configuration section IDs, settings ownership and Ask
  citations. Follow [the authoring grammar](configure/README.md).
- ExDoc uses explicit guide lists. Add a page only for a distinct ongoing user
  task; do not publish every Markdown file through a recursive wildcard. `mix docs`
  builds the contributor reference. `mix docs.site` builds the public site
  (docs.ixway.ai) from `@public_guides` in `mix.exs` and the configuration guide.
  It has no module reference, and a link to an unpublished repository file
  becomes a GitHub link (`docs/site/markdown.exs`). Precommit builds both with
  warnings as errors.
