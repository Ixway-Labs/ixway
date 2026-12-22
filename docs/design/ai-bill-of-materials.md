# AI bill of materials

Status: the first slice (page and export) is built, and so are the record of
what the provider reported serving (ADR-0295) and provider-declared MCP
servers (ADR-0296), both carried into the bill; so are Ixway itself as a
component, operator declarations (ADR-0297), harness package identities and
tool and skill definition hashes (ADR-0298). The rest of [Gaps](#gaps) is
open.

An AI bill of materials (AIBOM) is an inventory of the models, suppliers,
datasets, software and data flows behind an AI system, in a format an auditor
or customer can process. Ixway sees an organization's model traffic, so it can
generate the runtime half of that inventory from evidence instead of from a
questionnaire. This note records what the document must contain, what Ixway
already holds, what is missing, and what each gap costs to close.

## What a bill must contain

No released standard covers agents, tools, MCP servers or prompts. The model,
supplier and document parts are settled.

| Source | State on 2026-11-30 | What it fixes |
|---|---|---|
| [CycloneDX 1.7](https://github.com/CycloneDX/specification/releases) (ECMA-424 2nd edition) | Current release; ML-BOM part unchanged since 1.6; 2.0 still in development | `machine-learning-model` and `data` components, `modelCard`, `services` with data flows, `compositions`, `citations` |
| [SPDX 3.0.1](https://spdx.github.io/spdx-spec/v3.0.1/model/AI/Classes/AIPackage/) AI and Dataset profiles | Current final; 3.1 at release candidate | `ai_AIPackage`, `dataset_DatasetPackage`, explicit `NoAssertion` values |
| [G7 minimum elements for AI SBOMs](https://www.bsi.bund.de/SharedDocs/Downloads/EN/BSI/KI/SBOM-for-AI_minimum-elements.html) (2026) | Voluntary | Element clusters for system, model, dataset, infrastructure, security and KPIs |
| [CISA 2026 SBOM minimum elements](https://www.cisa.gov/sites/default/files/2026-07/2026_cisa_sbom_minimum_elements_508c.pdf) | Voluntary; defers AI additions to the G7 text | Author, tool, timestamp, generation context, signature; state unknowns explicitly |
| [NIST AI 600-1](https://nvlpubs.nist.gov/nistpubs/ai/NIST.AI.600-1.pdf) GV-1.6-003 | Guidance | Inventory lists foundation models, their versions and access modes |
| EU AI Act Annex XII and Art. 26(6) | GPAI provider duties apply; high-risk deployer duties deferred to December 2027 (secondary sources) | Vendor documentation a deployer may cite; deployers keep generated logs six months |

A schema-valid CycloneDX document needs little: `bomFormat`, `specVersion`,
and a `type` and `name` per component. The government minimum elements ask for
more, and both say an element the author cannot know is stated as unknown, not
left out.

Three points shape the design:

- **A deployer cannot fill producer fields.** Weight hashes, training data,
  hyperparameters and energy use are unknowable for a hosted API. Completeness
  scores built for model producers, such as the OWASP generator's, undervalue a
  deployer bill.
- **Hosted models have no identifier scheme.** There is no package URL type for
  an API model, and practice is split on component versus service.
- **Runtime evidence is what a gateway adds.** First seen, last seen, volume and
  the observed agent-to-model-to-tool graph are not in any vendor's
  documentation.

## What Ixway holds

Basis: **observed** from traffic, **configured** by the operator (settings
Ixway acts on), **catalogue** from `llm_db` or Ixway's harness identity map,
**inferred**, or **declared** (the operator's statement about a third party,
which Ixway neither uses nor checks; ADR-0297).

| Element | Ixway source | Basis | Held today |
|---|---|---|---|
| Model name, as requested | `gateway_requests.requested_model` | observed | Yes |
| Model name, as dispatched | `gateway_requests.resolved_model`, `backend_id` | observed | Yes |
| Model name, as the provider reported it | `gateway_requests.served_model`, `served_source` | observed | Yes, from provider-authored bytes; translated and cached responses say why not |
| Provider response id, `system_fingerprint`, service tier | `served_response_id`, `served_config_fingerprint`, `served_service_tier` | observed | Yes, same source |
| Provider request id | `gateway_requests.upstream_request_id` (`request-id`, else `x-request-id`) | observed | Yes, outside the hash chain; echoes of the client's id dropped |
| Provider conversation id | `gateway_requests.provider_conversation_id` (OpenAI Responses `conversation.id`) | observed | Yes, from provider-authored bytes, outside the hash chain; not listed in the bill |
| Model release date, knowledge cutoff, modalities, context limit, lifecycle, deprecation and retirement dates, task | `LLMDB.Model` | catalogue | Yes, joined when the bill is read; a task only where the catalogue's modalities or flags support one |
| Latency and availability | `gateway_requests` `upstream_started_at`, `first_byte_at`, `completed_at`, `status` | observed | Yes, per model and backend in the bill: upstream first-byte and duration percentiles, outcomes |
| Model revision, quantization, Hugging Face source | Topology `model_profiles`, operator model cards | configured | Where declared; the source's owner is a local model's producer |
| Local model digest | `local_inference_deployments.facts` | observed | Ollama only, on manual capture |
| Model licence | `aibom.suppliers` terms, or a per-model override | declared | Where declared |
| Supplier and endpoint | `Ixway.Gateway.Backend` | configured | Yes for a hosted backend; a self-hosted one's engine is not its supplier, which needs declaring |
| Hosting region | Backend host or `provider_options`; else `aibom.suppliers` | inferred, configured or declared | Bedrock and Vertex hosts, a literal option, or where declared; a disagreement is a `declaration_conflict` |
| Supplier retention, training-use terms, data classification | `aibom.suppliers` | declared | Where declared, with evidence and staleness |
| Author, subject system, sharing marking | `aibom.document` | declared | Where declared; exports always carry a TLP marking (AMBER by default) |
| Ixway itself | Application version, `IXWAY_SOURCE_REVISION`, settings | configured | Yes: `gateway:ixway`, its controls and storage tiers; its image SBOM is not cited, because the bill can't tell which image digest is running |
| Harness package identity | `Ixway.Observe.HarnessIdentity` | catalogue | Package URLs and CPEs for recognised harnesses; versioned only for the channel the user agent numbers |
| Billing channel and access mode | `cost_basis`, `auth_mode` | observed | Yes |
| Client or harness | `sessions.harness`, `harness_source` | observed or inferred | Yes, unauthenticated |
| Client version | `sessions.client_version`, from the release in a verified user agent | observed | Codex, Roo Code, Kilo Code, Gemini CLI, Qwen Code, Zed, oh-my-pi, Claude Code; raw user agent not stored |
| Application, environment, release | `x-ixway-*` assertions | observed | Yes, when sent |
| Subagents | `agents`, `content_blocks.invoked_kind` | observed | Yes |
| Declared tools and tool calls | `content_blocks`, `tool_calls` | observed | Yes |
| Tool definition identity | `tools_fingerprint`, then each definition's block hash through the logical input | observed | Yes: per-definition hashes and drift (ADR-0298) |
| Skill body identity | Stored `skill_body` text, normalised | observed | Where the text is kept; never the raw hash or the home path |
| MCP server name and tools | Tool-name parsing in `ToolSource` | inferred | Yes |
| MCP server URL and transport | Request bodies, client telemetry | observed | Codex-reported origin, and the origin, transport and auth mode a request declared to a provider (ADR-0296) |
| Tool executor | Use-block type (`server_tool_use`, `web_search_call`, `mcp_tool_use`, `mcp_call`) | observed | Yes: provider, MCP server or agent per tool; the provider as supplier of a tool only it ran |
| MCP server version | MCP handshake | | **No**, never crosses the gateway |
| System prompt identity | `gateway_requests.system_fingerprint` | observed | Hash only |
| Tool egress hosts | `content_blocks.tool_network` | observed | Yes |
| Retrieval sources, vector stores | None | | Built-in search tools only |
| Datasets, training, fine-tune lineage | None | | **No** |
| Guardrails and content filters | None | | **No**; allow-lists, budgets and refusals only |
| Usage, tokens, cost | `gateway_requests`, rollups | observed | Yes |
| Integrity | Ledger hash chain | observed | Not anchored off-box |

Most of this survives with capture off: hashes, names, lengths and counts are
always stored, and only text and schemas need capture.

## Gaps

Effort: **small** reuses an existing pipeline, **medium** adds a derivation or
table, **large** adds a subsystem. Capture-time items attach in
`Settlement.prepare/1`, where the bytes are already in hand, so none adds
request-path I/O.

| Gap | Why it matters | Where the signal is | Effort |
|---|---|---|---|
| Provider-reported model id, `system_fingerprint`, service tier | A bill that reports the dispatch target as what answered overstates certainty. Aliases resolve server-side. | Recorded at settlement from provider-authored bytes; translated responses are written by Ixway and cannot attest it. | Built: ledger columns, chain version 5, statements, query views, `mix ixway.served_backfill` |
| Catalogue facts on observed models | Fills most model-card fields a deployer can cite | In `llm_db` | Built: joined when the bill is read |
| Hosting region | Data-residency questions | Derivable from backend config for some engines | Built: inferred from the backend host or options, or declared, with conflicts flagged; recording residency per request is open |
| Client and harness version | Version is a minimum element for every component | `sessions.client_version` from verified user agents. Claude Code's `claude-cli/` agent counts only for a session that already derives to Claude Code, because Qwen Code sends it too. Cline, opencode, Copilot CLI, Aider, Continue, Goose and Crush send no verified distinctive agent. | Built for the eight verified agents; the rest need a client declaration |
| MCP server URL | Identifies a remote server beyond a name | Anthropic `mcp_servers[].url` and Responses `tools[].server_url` | Built: `request_mcp_servers` (ADR-0296), carried into the bill as endpoints, transport and `authenticated` |
| MCP server version | Minimum element; needed for vulnerability matching | Only the MCP handshake carries it. A registry match gives the published version, not the running one. | Large to observe (Ixway as an MCP gateway); medium for a registry match or operator declaration |
| Local MCP transport and health | Tells stdio from remote | Claude Code log events, which its bundle does not send today | Medium: decoder, ADR and privacy review |
| Harness and project as traffic filters | "The bill for this harness" is the obvious question | Bound on the Agents reports' request bindings as `EXISTS` over the project by slug and over the derived session's harness; harness is a request field with no query-surface column. Traffic not yet derived into a session has no harness. | Built: no migration |
| Durable tool, MCP and skill inventory | With `retention.ledger_days` set, this history falls out of every window | Computed at read time | Medium: rollup written by Derive |
| Model licence | Minimum element in every source | Not in `llm_db` | Built as an operator declaration (ADR-0297) |
| Supplier retention, training-use and contract terms | G7 "system data usage" | Not observable | Built: operator declarations keyed by backend, with evidence and a binding (ADR-0297) |
| Local engine facts beyond Ollama | Digest and version for self-hosted models | Engine APIs | Medium: periodic job per engine |
| Request data classification | Data-flow entries need a classification | `Security.Redact` exists, not run on the ledger | Medium, consent-gated |
| Signed bill | CISA and G7 list an author signature | No signing key or off-box anchor | Medium to large |
| Datasets, fine-tune lineage, vector stores | Dataset cluster | Not observable through a proxy | Operator input; large if modelled |
| Guardrails | G7 security controls | Ixway enforces none | Out of scope until Ixway has them |

## First slice

Read-only over existing data: no migration, no writer change, no new
dependency.

- **Page.** A tab under Organization › Observe › Agents, built on the Skills
  page pattern, admitted like the other aggregate pages.
- **Contents.** Models, supplier services, clients, subagent types, tools, MCP
  servers, skills, system-prompt identities and tool egress, each with its
  basis and usage evidence in the window. Elements Ixway cannot assert are
  listed as unknown with a reason.
- **Wording.** A model is named for the one Ixway dispatched to, so bills stay
  comparable. What providers reported is worded "provider-reported": the
  distinct ids with request counts, coverage by source, and the version when
  exactly one id was reported. The page puts the coverage on each model row
  and the ids and sources behind its (i); the exports carry them as data.
- **Filters.** The request dimensions the other Agents tabs use, plus backend,
  project and harness. Project offers only projects the reader may query.
- **Export.** CycloneDX 1.7 JSON and CSV, under the existing
  `export_aggregate` permission, audited. The file always holds the whole
  filtered bill. Hosted models are
  `machine-learning-model` components linked to a `service` for the supplier.
  Ixway-specific facts sit in `ixway:` properties. `compositions` never claims
  completeness.
- **Disclosure.** No people. System-prompt fingerprints show only with
  organization content access, and leave in a file only with `export_content`
  as well. They are Ixway section fingerprints, not hashes of prompt text, so
  the export carries them as properties. No prompt text or tool schemas in any
  export.

SPDX 3.0.1 JSON-LD is deferred: every surveyed generator emits CycloneDX, and
the SPDX AI profile's mandatory fields include a download location a hosted
model does not have.

## Decided

- **Six tabs.** Agents takes a sixth tab, and
  [the design system](../design-system.md) rule of five is amended in the same
  change.
- **Served model capture.** Built (ADR-0295): the provider's
  answer, a client version from allowlisted user agents and provider-labelled
  identifiers. Account-identifying headers (`anthropic-organization-id`,
  `openai-organization`) are a different privacy class and are not captured.

## Open decisions

1. **Regulatory class and per-request residency.** Operator declarations are
   built: two Data & Privacy settings under `configure_privacy`, with the basis
   `declared` (ADR-0297), including hosting region with conflict checks.
   Regulatory class is not declared yet, and residency is not recorded per
   request.
2. **CycloneDX 2.0.** It will add agent and gateway types. The encoding of
   agents, tools and MCP servers here is a convention and will need migrating.
