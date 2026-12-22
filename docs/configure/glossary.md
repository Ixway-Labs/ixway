# Glossary

This is the one glossary for ixway, in the app and in the public
documentation. The interface and the code name some things differently. The
app uses the interface label. Stored setting keys, module names, API fields
and the topology document keep the code name. Each row gives both, one line
of meaning and the page that explains it. A page cell without a link names
where the term appears in the app.

## Terms {: #terms}
<!-- doc: summary="Interface labels mapped to their code and stored names, with a one-line meaning and the page that explains each." keys="" keywords="glossary terms vocabulary label code name stored name meaning definition" access="" -->

The terms are grouped by area. Every table has the same four columns.

### Configuration {: #configuration-terms}

| Interface label | Code / stored name | One-line meaning | Page |
|---|---|---|---|
| Settings | routes `/configure/<area>`, `IxwayWeb.Configure` | The administration space, opened from the sidebar's Settings link. Earlier releases labelled it Configure; its addresses and section IDs keep that name. | [How ixway is configured](how-ixway-is-configured.md#areas) |
| Settings store | `operator_settings` | Saved setting values, audited and shared by every node; the layer between the environment and defaults. | [How ixway is configured](how-ixway-is-configured.md#layers) |
| Managed by environment | `source: environment`, `environment_locked` | An `IXWAY_*` variable holds the setting, so Settings and the admin API cannot change it. | [How ixway is configured](how-ixway-is-configured.md#managed-by-environment) |
| Managed by your host | deployment-owned in `Ixway.ManagedPolicy` | On a managed install the host sets this value; the customer sees it read-only or not at all. | [How ixway is configured](how-ixway-is-configured.md#managed-installs) |
| Applies after restart | `apply: :restart` | The value is read when its process starts; a saved change waits for the next start. | [How ixway is configured](how-ixway-is-configured.md#live-or-restart) |
| Setting scope | setting control `scope` | Who a row's value applies to: Instance, Organization, Project, Unit or Key. | [How ixway is configured](how-ixway-is-configured.md#scope-badges) |
| Topology | `gateway.topology` | One validated document holding backends, aliases, routing profiles, declared capabilities, holdout and the baseline. | [How ixway is configured](how-ixway-is-configured.md#topology) |
| History | `operator_setting_changes` | A setting's saved changes: who, from which surface, old and new value. | [How ixway is configured](how-ixway-is-configured.md#saving) |
| Restore | `restore_setting`, source `settings_restore` | Re-applies an earlier value from History as a new checked write. | [How ixway is configured](how-ixway-is-configured.md#saving) |
| Managed install | installation mode `managed` | An install a host runs for one customer organization; a self-run install is standalone. | [How ixway is configured](how-ixway-is-configured.md#managed-installs) |
| Configure action | `configure_gateway`, `configure_pricing`, `configure_privacy`, `configure_intelligence`, `configure_organization`, `operate_instance` | The permission an area needs to open and to save in it. | [Access](access.md) |

### Routing {: #routing-terms}

| Interface label | Code / stored name | One-line meaning | Page |
|---|---|---|---|
| Routing profile | intent (`ixway/<name>`), `intents` in the topology | A stable model name clients send; it lists the models allowed to answer and the order to try them. | [Routing profiles](routing-profiles.md) |
| Models (in order) | `targets` | A profile's backend and model pairs, in the order they are tried. | [Routing profiles](routing-profiles.md) |
| Fallback models | intent `fallbacks` (`safety`, `capacity`) | Models a routing profile reserves for a safety refusal or an unavailable provider. Each is tried at most once, ahead of the remaining models, and never ranked otherwise. | [Routing profiles](routing-profiles.md#fallback-models) |
| Declared order | `reason: declared_order` | The order a profile lists its models; what is sent when the strategy is in Shadow, declines or falls back. | [Routing profiles](routing-profiles.md) |
| Strategy | intent `strategy`, `Ixway.Gateway.Routing.*` | The module that ranks a profile's models for each request; the default keeps declared order. | [Routing profiles](routing-profiles.md) |
| Shadow | `mode: :shadow` | The strategy ranks every request and the decision records it, but declared order is sent. The default. | [Routing profiles](routing-profiles.md) |
| Enforced | `mode: :enforce` | The strategy's ranking is what gets sent. | [Routing profiles](routing-profiles.md) |
| Keep each session on its first backend | intent `pin` | Later requests in a session go to the model its first request used, so a strategy acts only on the first. On by default. | [Routing profiles](routing-profiles.md) |
| Quality class | capability class `light`, `standard`, `frontier` | A model's declared tier, ordered Light, Standard, Frontier. | [Providers and models](providers-and-models.md) |
| Minimum quality | capability floor: intent `capability`, header `x-ixway-capability` | The lowest quality class a request may reach; models below it or with no declared class are excluded. | [Routing profiles](routing-profiles.md) |
| Requested tier | intent `requested_tier` (`floor`, `hint`) | When a routing policy default applies, whether the class of the model the client named is a floor (default) or a hint; hint needs Enforced. | [Routing profiles](routing-profiles.md) |
| Starts on | `efficient` tier option | The quality class a Stage or System One profile tries first, usually the cheaper one. | [Routing profiles](routing-profiles.md) |
| Escalates to | `capable` tier option | The quality class a session moves up to when an answer from its starting class fell short. | [Routing profiles](routing-profiles.md) |
| Model specs | `declared_capabilities`, backend `model_profiles`, `routing.profiles` | Per model: declared class and capabilities, deployment facts, and declared or measured performance. `routing.profiles` is not a routing profile. | [Providers and models](providers-and-models.md) |
| Max in flight | backend `model_settings.<model>.max_in_flight` | Requests one model may have in flight on one provider; over it, the request goes to the next model, as with Concurrent capacity. | [Providers and models](providers-and-models.md#max-in-flight) |
| Reasoning default | backend `model_settings.<model>` `reasoning_effort`, `thinking`, `thinking_budget` | The effort or extended thinking a model is asked for when a request sets none of its own. | [Providers and models](providers-and-models.md#reasoning-default) |
| Provider | backend, `backends` in the topology | One upstream connection with its models, transport and credentials. | [Providers and models](providers-and-models.md) |
| Dialect | backend `dialect`: `anthropic`, `openai_chat`, `responses` | The wire format a client or provider speaks, such as Anthropic Messages, OpenAI Chat Completions or OpenAI Responses. Matching dialects pass through byte for byte; different ones are translated, and what translation drops is recorded. | [Providers and models](providers-and-models.md#transport-and-dialects) |
| Providers (page) | route `/fleet`, earlier label Backends | Each provider's live health and capacity. Its Configure providers link opens Providers & Models, where connections and models are set; that area's Provider health tab returns here. | [Providers and models](providers-and-models.md) |
| Model alias | `aliases` in the topology | A client-facing name that resolves to models in order, with no strategy; it outranks routing policy defaults. | [A request's path](a-requests-path.md#model-name-resolution) |
| Intent mapping | `intent_mappings`, key `intent_mapping_patterns` | A rule that sends a model name to a routing profile, for keys that consent to it. | [A request's path](a-requests-path.md#model-name-resolution) |
| Routing policy | `default_intent` on keys, `principals` and `org_units` | Which routing profile a plain model name resolves through, for each key, person, team and the organization. | [Routing policy](routing-policy.md) |
| Enforced default | `default_intent_override`; formerly "locked" | A default that applies to everyone below it, even if they set their own; among enforced defaults the least specific wins. | [Routing policy](routing-policy.md#locked-defaults) |
| Dangling default | audit finding "dangling default" | A default naming a profile that does not exist; the request routes the client's own model. | [Routing policy](routing-policy.md) |
| Models without a quality class | `routing.unknown_model` (`fail_open`, `known_only`) | Whether a routing policy default passes through or refuses a model with no declared class. | [Routing policy](routing-policy.md) |
| Overrides profile option | `routing.stage.*` and other gateway-wide strategy settings | A gateway-wide value that beats what each profile declared for its strategy. | [Routing policy](routing-policy.md) |
| Holdout | `holdout` and `policies` in the topology | A fraction of sessions routed under another policy for their whole life, to measure what routing changed. | [Routing policy](routing-policy.md) |
| Draft replay | what would change, routing replay, `mix ixway.routing.eval` | A replay of recorded requests under a draft profile: where they would have gone and what they would have cost, never answer quality. | [Routing profiles](routing-profiles.md) |
| Cooldown | backend cooldown | 15 seconds in which a backend that failed a request is skipped. | [A request's path](a-requests-path.md#dispatch) |
| Failover | candidate attempt loop | Moving to the next model in order after a retryable failure, only before the first content byte. | [A request's path](a-requests-path.md#dispatch) |

### Judges and experiments {: #judge-terms}

| Interface label | Code / stored name | One-line meaning | Page |
|---|---|---|---|
| Judges | System One, classifier and escalation judges | The Routing tab for models that judge requests or answers for a routing profile. | [Judges and experiments](judges-and-experiments.md) |
| System One | `routing.system_one.profiles`, System One strategy | An optional judge that evaluates requests and answers in the background after serving; it informs later requests and never adds a call before one is sent. | [Judges and experiments](judges-and-experiments.md) |
| Judge | judge endpoint | The model endpoint a judge asks to evaluate a request or an answer; each evaluation is a paid call recorded in the ledger. | [Judges and experiments](judges-and-experiments.md) |
| Jev | Jev judge endpoint | TypeSafe's hosted judge model, one endpoint System One can call; any endpoint with the same evaluation contract can replace it. | [Judges and experiments](judges-and-experiments.md) |
| Capability card | System One capability card | A description of what one backend and model are good and bad at, written on the judge or generated from the model's card or the bundled catalogue; a declaration, not a benchmark score. | [Judges and experiments](judges-and-experiments.md) |
| Classifier judge | Classifier strategy, `routing.classifier.*` | A judge that forecasts what a request needs; it rides the gateway on a routing key and settles as `ixway_routing`. | [Judges and experiments](judges-and-experiments.md) |
| Escalation judge | Escalation strategy | A judge that reads a completed answer after settlement and can move later requests in the session to the capable tier. | [Judges and experiments](judges-and-experiments.md) |
| Routing experiment | System One campaign | A comparison between current routing and System One on your own traffic, before System One routes anything. | [Judges and experiments](judges-and-experiments.md) |
| Canary | campaign phase `canary` | The step after a qualifying shadow comparison: a fixed fraction of sessions, 1% to 50%, is routed by System One. | [Judges and experiments](judges-and-experiments.md) |
| Control arm | arm `control` | Sessions in an experiment that keep the current routing; their results are the baseline. | [Judges and experiments](judges-and-experiments.md) |
| Treatment arm | arm `treatment` | Sessions in an experiment that System One routes; a key and session stay on one arm for the experiment's life. | [Judges and experiments](judges-and-experiments.md) |

### Optimization {: #optimization-terms}

| Interface label | Code / stored name | One-line meaning | Page |
|---|---|---|---|
| Compression (request shaping) | `Ixway.Shape`, `shaping.*`, `IXWAY_SHAPING*` | Folding large or repeated blocks, such as tool results and diffs, before a request reaches the provider. | [Optimization](optimization.md) |
| Compress requests | `shaping.enabled` | The switch for compression; on reaches sessions that start afterwards, off applies at once. Off by default. | [Optimization](optimization.md) |
| Compression methods | `shaping.families` | The allowlist of block types compression may fold. Empty by default. | [Optimization](optimization.md) |
| Compression time budget | `shaping.deadline_ms` | How long a fold may take; it also sets the largest block each method accepts. | [Optimization](optimization.md) |
| Compression arm | shaping session arm, settlement value `shaped` | Whether a session is compressed, decided at its first request and kept for its life. | [Optimization](optimization.md) |
| No compression | policy field `shape: false` | A policy that keeps its sessions off the compression arm. | [Optimization](optimization.md) |
| Lossy method | lossy shaping family | A method that drops content; it needs retrieval and accepted evidence before it can be allowlisted. | [Optimization](optimization.md) |
| Retrieval | `shaping.retrieval` | The channel through which a client can fetch what a lossy method removed. | [Optimization](optimization.md) |
| Prompt cache | `prompt_cache.*`, `Ixway.PromptCache` | Provider prompt-cache controls ixway adds to forwarded bodies when evidence supports them. | [Optimization](optimization.md) |
| Response cache | `semantic_cache.*`, `Ixway.SemanticCache`, header `x-ixway-semantic-cache` | Answers an exact repeat of an eligible non-streaming request from a stored response, without a provider call. The `semantic` names are kept for compatibility; nothing is matched by similarity. | [Optimization](optimization.md#semantic-cache) |

### Pricing {: #pricing-terms}

| Interface label | Code / stored name | One-line meaning | Page |
|---|---|---|---|
| Price table | `price_rows` | Effective-dated rates per model and meter; a backend-scoped row beats an unscoped one. | [Pricing](pricing.md) |
| Catalogue | `llm_db`, spelled catalog in code | The bundled model catalogue: model metadata and providers' published prices. | [Pricing](pricing.md#refreshing-provider-pricing) |
| Catalogue rate | provenance `catalog` | A provider's published rate, loaded by Refresh provider pricing (`pricing_seed`). | [Pricing](pricing.md) |
| Price override | provenance `override` | A rate you declare; it beats the catalogue for an equally specific row. | [Pricing](pricing.md) |
| Negotiated rate | provenance `negotiated` | What you actually pay a provider; it beats overrides and the catalogue. | [Pricing](pricing.md) |
| Route price | `pricing.tariffs` | Captured economics for one backend and model, pricing a route that expects one. Formerly "route tariff". | [Pricing](pricing.md#route-tariffs) |
| Route tariff | `pricing.tariffs` | The former name of a route price. | [Pricing](pricing.md#route-tariffs) |
| Price feed | `routing.tariff_sources` | An HTTPS source of list prices, with its scope, provenance and freshness bounds. | [Pricing](pricing.md) |
| Baseline | `baseline` in the topology | The savings denominator: by default the model each request asked for, with a declared model as fallback or, if chosen, override. | [Pricing](pricing.md) |
| Counterfactual | `Ixway.Pricing.Counterfactual` | A request's actual usage re-priced at the baseline's rates. | [Pricing](pricing.md) |
| Unpriced | `unpriced`, `UNPRICED` | A request no rule could price, or whose usage was incomplete; its cost is unknown, counted beside cost totals and never recorded as $0. | [Pricing](pricing.md#unpriced) |
| Subscription | backend `subscription`, Codex account | A backend paid by a fee rather than per request. What each of its requests costs is set by the pricing policy, unpriced by default. | [Pricing](pricing.md) |
| Pricing policy | `pricing.local_tokens` (Local tokens without a rate), `pricing.subscription_requests` (Subscription requests) | What a self-hosted or subscription request with no declared price costs: Unpriced, $0.00 or Estimated API spend. Local tokens default to $0.00 and subscription requests to Unpriced; declared prices always win, and a change applies to requests settled afterwards. | [Pricing](pricing.md#undeclared-prices) |
| $0.00 by pricing policy | cost basis `policy_zero` | A $0.00 cost the pricing policy chose, not a measured price. Savings counts it on its own row and records no saving for it. | [Pricing](pricing.md#undeclared-prices) |
| Estimated API spend | cost basis `estimated_api_equivalent`, shown as Estimated API equivalent, not billed | A cost estimated at the served model's API rate; it is not an invoice. With no API rate the request stays unpriced. It counts toward key budgets but records no saving. | [Pricing](pricing.md#undeclared-prices) |

### Access and organization {: #access-terms}

| Interface label | Code / stored name | One-line meaning | Page |
|---|---|---|---|
| Inference key | virtual key, `virtual_keys`, prefix `ixk_` | The key a client sends with model requests; it carries limits, budget, default profile, allowed profiles, capture and privacy mode. Some pages call it a client key. | [Access](access.md#inference-keys) |
| Platform key | prefix `ixa_`, `Ixway.Automation` | A key for the administration and query APIs, limited to named capabilities and projects and never more than its custodian may do now. It cannot send model requests. | [Access](access.md#platform-keys) |
| MCP token | prefix `ixm_`, `Ixway.MCP.Tokens` | A personal, expiring token a coding harness uses to call the control MCP as you. It cannot send model requests or call the admin APIs. | [Coding harness MCP](coding-harness-mcp.md#connect) |
| Telemetry credential | prefix `ixt_`, `Ixway.Execution.Credential` | A project credential an application uses to send OpenTelemetry traces and annotations. It cannot proxy model traffic or change configuration. | [Instance](instance.md#execution) |
| Allowed profiles | key `allowed_intents` | The routing profiles a key may reach; with a list set, anything else is refused. | [Access](access.md) |
| Rate limit | key `rpm_limit`, `tpm_limit` | Requests and tokens per UTC minute for one key, counted per node. | [Access](access.md) |
| Budget | key `budget_usd`, `budget_window` | A soft spend limit for one key per UTC day, ISO week or month. It uses estimates and can be overshot; it is not a hard dollar ceiling. | [Access](access.md#key-limits) |
| Account | `users` | A sign-in identity with a role and disclosure grants. Linking it to an entry on People shows that person their own spend and grants nothing. | [Access](access.md#accounts-and-roles) |
| Role | `users.role` | The stored role an account holds, such as owner, operator, finance or member. | [Access](access.md) |
| Role preset | access preset (not stored) | A named bundle, from Member to Owner, that resolves to a role, project grants and disclosure bits. | [Access](access.md) |
| Disclosure | `people_read`, `content_read`, `export_aggregate`, `export_content` | Grants of what an account may read or export, independent of its role. | [Access](access.md) |
| Project | `projects` | The access boundary keys, grants and telemetry live in, with an envelope organization admins set. It is not a work repository. | [Access](access.md#projects) |
| Project envelope | project ceilings | What organization admins grant a project: its models, pick or build, rate ceiling and most content kept; project admins can only narrow it. | [Access](access.md) |
| Observe only | project `observe_only` | A project switch under which its keys' requests pass through unchanged: recorded and priced, never rerouted, compressed or cached. | [Access](access.md#observe-only) |
| Secret | `operator_secrets` | An encrypted credential in the vault, referenced by name and never shown again. | [Access](access.md) |
| Browser session inactivity timeout | `security.browser_session_idle_minutes` | How long an idle browser session remains open. | [Access](access.md#reauthentication) |
| Re-authentication | Recent authentication assurance | Verifying your sign-in and required factors before a protected change. | [Access](access.md#sign-in) |
| People (principal) | `principals`, kinds `human`, `agent`, `service` | Whoever spend is attributed to: a person, an agent (a harness with its own key) or a service. Each key is bound to one; a subagent never is. | [Organization](organization.md#principals) |
| Unit | `org_units`, routing policy level `team` | A node of the organization tree; its default routing profile is inherited by the units beneath it. Team is one kind of unit, beside Organization, Department and Other. | [Organization](organization.md) |

### Data and intelligence {: #data-terms}

| Interface label | Code / stored name | One-line meaning | Page |
|---|---|---|---|
| Capture | `gateway.raw_capture` (Store request and response bodies), key `raw_capture`, `raw_captures` | Storing readable, redacted request and response bodies. It needs the instance switch, on for new installations, and the key's own capture flag. | [Data and privacy](data-and-privacy.md#capture) |
| New key capture | `gateway.new_key_capture` | How a new inference key's capture flag is set on every path, MCP plans included: Key creator chooses (the default, starting ticked), or locked On or Off, which refuses the opposite. Existing keys keep their flag. | [Data and privacy](data-and-privacy.md#capture) |
| Privacy mode | key and project `privacy_mode` | The opt-out for traffic that must not be stored or read by a model: no bodies, labels, outputs, routing judges or router services. The ledger row, cost, routing and conversation structure are still recorded. | [Data and privacy](data-and-privacy.md#privacy-mode) |
| Retention window | `retention.raw_capture_days`, `retention.forget_content_days`, `retention.ledger_days` | How long raw bodies, prompt text and ledger rows are kept before the daily sweep removes them. | [Data and privacy](data-and-privacy.md) |
| Forget content | `retention.forget_content_days` | Blanks prompt text after a window while keeping hashes, lengths and every derived number. | [Data and privacy](data-and-privacy.md) |
| Content tier | project `content_tier` | How much span content a project's execution telemetry keeps: persistent, time-boxed, ephemeral or metadata-only (the default). Gateway body capture is set separately. | [Access](access.md#projects) |
| Ledger | `gateway_requests` | One tamper-evident row per settled request, with its routing, usage and cost. | [Data and privacy](data-and-privacy.md) |
| Provider-reported model | `served_model`, `served_source` | The model the provider's own response named, with where that answer came from; never filled in from the dispatched model. | [A request's path](a-requests-path.md#provider-reported) |
| Provider conversation id | `provider_conversation_id` | The conversation an OpenAI Responses answer says it joined, read from the provider's own bytes; outside the ledger's tamper evidence. | [A request's path](a-requests-path.md#provider-reported) |
| Settlement | observation plane settlement | The step after a response that records, redacts and prices the request, off the request path. A settled request can still be unpriced. | [A request's path](a-requests-path.md#settlement) |
| Refused | request outcome `refused` | Refused by the gateway for the key's rate limit or budget; nothing was sent to a backend. | [A request's path](a-requests-path.md#admission) |
| Labeling | extraction, `extract.*` | Model-assigned labels for turns, tool calls and sessions, made in the background. | [Intelligence](intelligence.md) |
| Ephemeral labeling | `extract.ephemeral` | Labeling finished turns from bytes in memory, storing only the label, subagent titles and web calls' masked queries and URLs. | [Intelligence](intelligence.md) |
| Ask | `ask.*` | Questions answered by a model over the query surface, through the gateway. | [Intelligence](intelligence.md) |
| Local intelligence | `intel.*` | Fingerprints and clustering computed locally in the background, never on the request path. | [Intelligence](intelligence.md) |

### Sessions and work {: #work-terms}

| Interface label | Code / stored name | One-line meaning | Page |
|---|---|---|---|
| Request | ledger row, `gateway_requests` | One HTTP call through the gateway, settled as one ledger row. One turn of a coding agent is often dozens of requests. | [A request's path](a-requests-path.md) |
| Turn | `turn_id`, `Accretion.turn_boundary?/2` | Everything an agent did from one user message to the next: usually a person's prompt, but any user message carrying something other than tool results opens one, including text a harness adds; a system message never opens one. | [Intelligence](intelligence.md#labeling-tiers) |
| Thread | an agent's accreted `messages` | One agent's conversation, each message stored once in the order it first appeared. It is a tree: an edit or rewind branches from where the conversation diverged. | [Data and privacy](data-and-privacy.md#capture-off) |
| Session | `sessions`, header `x-ixway-session-id` | One reconstructed conversation, holding every agent that took part. A request joins one by its content first, then by the session id its client sent. | [Intelligence](intelligence.md#sessions) |
| Agent | `agents`, header `x-ixway-agent-id` | One actor in a session: the main loop or a subagent it spawned, each with its own thread. It differs from an agent on People, which is a harness with its own key. | [Organization](organization.md#principals) |
| Topics | turn and session label `topics` | The products, companies, codebases, files or documents a turn or session concerned, as its label inferred them. | [Intelligence](intelligence.md#labeling-tiers) |
| Work repository | `work_repository`, header `x-ixway-work-context` | The repository a session's work concerned, from reported context, repository evidence or the session label. It groups reports, never assigns a project or grants access, and reading it needs the content grant. | [Access](access.md#accounts-and-roles) |
| Outputs | `outputs` | Commits, pull requests, merges, files and deployments the work produced, read from tool calls and their results. They need stored content. | [Data and privacy](data-and-privacy.md#outputs) |
| Findings | `Ixway.Efficiency`, route `/efficiency` | Large tool results, tool definitions and retried calls worth reviewing, each with evidence and a review state. They are experimental leads, not proven waste or savings. | Organization › Money › Efficiency › Findings |
| Purpose | route `/insights`, `Ixway.Observe.Extract.Insights` | What spend bought, read from labels: spend and turns by purpose, session archetypes and keywords. It needs labeling. | [Intelligence](intelligence.md#labeling-tiers) |
| Recurring work | inference debt, `Ixway.Intel.InferenceDebt`, route `/inference-debt`; Repetition, `/efficiency/repetition` | One page with two methods. Candidates: requests people make again and again, classified by what their runs did, with what they cost; scripts, workflows with a model step and duplicate work are candidates for software. Repeats (`method=repeats`, formerly Repetition): exact repeats, similar turns and tool calls made twice, in counts and tokens, never a price. | [Intelligence](intelligence.md#inference-debt) |
| Waste | `Ixway.Observe.Waste`, route `/waste` | Input that was paid for and thrown away, priced and split into parts you act on differently, such as replayed context and unused tool definitions. | Organization › Money › Waste |
| Workspace | route `/workspace` | Your projects, their recent model activity and your keys and connections, on one page. | Personal › Workspace |

### MCP and applications {: #integration-terms}

| Interface label | Code / stored name | One-line meaning | Page |
|---|---|---|---|
| Control MCP | `POST /api/mcp`, `Ixway.MCP` | ixway's own MCP server: a coding harness reads ixway as you and plans changes you approve. It authenticates with an MCP token. | [Coding harness MCP](coding-harness-mcp.md) |
| MCP plan | control MCP plan, tool `plan_changes` | A change a harness saves for you to review under Settings › MCP Changes. Approving it applies every step or none. | [Coding harness MCP](coding-harness-mcp.md#plans) |
| Retrieval MCP | `POST /mcp`, tool `ixway_retrieve`, `shaping.retrieval` | One tool that returns the original bytes a lossy compression method elided, only to the inference key that sent them. Off by default. | [Optimization](optimization.md#retrieval) |
| MCP servers | `Ixway.Observe.MCPUsage`, route `/agents/mcp-servers` | The MCP servers seen in your agents' traffic, with their tools, failures and definition cost. A server a request only declared to its provider has its own row. | Organization › Observe › Agents › MCP servers |
| Bill of materials | `Ixway.Observe.AIBOM`, `aibom.*` | An inventory of the models, providers, clients, tools, MCP servers, skills and destinations your AI traffic used. It is read from observed traffic, plus facts you declare. | [Bill of materials](bill-of-materials.md) |
| Application | `Ixway.Execution`, route `/applications` | A program registered in a project that sends OpenTelemetry traces with a telemetry credential. Model requests and the `x-ixway-application` header never create a trace by themselves. | [Instance](instance.md#execution) |
| Run | OTLP trace | One execution of an application, recorded from its trace and linked to the gateway requests it made. | [Instance](instance.md#execution) |
