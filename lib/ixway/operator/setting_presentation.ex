defmodule Ixway.Operator.SettingPresentation do
  @moduledoc """
  Operator-facing names, help and placement for the typed settings catalogue.

  Placement is presentation only: every key remains available through the same
  audited API. Primary fields describe policy or setup; tuning stays in each
  group's advanced drawer. The catalogue test requires deliberate copy for new
  keys, so new features cannot silently become anonymous number boxes.
  """

  alias Ixway.Operator.{ExtractOptions, Settings, SettingUnits}

  @documents [:gateway_topology, :json_object, :json_list]

  @groups %{
    "aibom" => "privacy",
    "analytics" => "privacy",
    "audit" => "privacy",
    "security" => "security",
    "pricing" => "routing",
    "gateway" => "gateway",
    "routing" => "routing",
    "shaping" => "routing",
    "prompt_cache" => "routing",
    "semantic_cache" => "routing",
    "extract" => "insights",
    "ask" => "insights",
    "intel" => "insights",
    "intelligence" => "insights",
    "classify" => "insights",
    "sessions" => "insights",
    "inference_debt" => "insights",
    "query" => "insights",
    "outputs" => "privacy",
    "efficiency" => "privacy",
    "insights" => "privacy",
    "retention" => "privacy",
    "metrics" => "integrations",
    "execution" => "integrations",
    "mailer" => "integrations",
    "observe" => "system",
    "jobs" => "system",
    "egress" => "system",
    "tail" => "system"
  }

  @primary ~w(
    analytics.local_enabled analytics.maintainer_enabled
    pricing.local_tokens pricing.subscription_requests
    security.browser_session_idle_minutes security.require_mfa_for_all_roles security.require_mfa_for_authority_roles
    security.control_mcp_oauth_enabled
    gateway.raw_capture gateway.new_key_capture
    routing.batches_enabled routing.batch_scheduling routing.unknown_model routing.classifier.on_path routing.task_intent.on_path
    shaping.enabled shaping.families shaping.retrieval shaping.measure_savings shaping.deadline_ms
    shaping.max_block_bytes shaping.breaker_threshold shaping.breaker_cooldown_ms
    prompt_cache.enabled prompt_cache.anthropic_mode prompt_cache.anthropic_ttl
    prompt_cache.openai_key_enabled prompt_cache.openai_explicit_enabled semantic_cache.enabled
    ask.enabled ask.model ask.include_content ask.max_cost_usd_per_question
    extract.decisions extract.backend extract.model extract.base_url extract.api_key_secret extract.gateway_url
    extract.gateway_key_secret extract.include_utility extract.include_compaction extract.call_policy extract.session_tier extract.ephemeral
    intel.embedder intel.model_repo intel.model_revision intel.contribute
    retention.raw_capture_days retention.forget_content_days retention.ledger_days
    insights.individual_level insights.min_group_size insights.individual_narratives efficiency.detection
    outputs.free_text outputs.external_links query.enabled query.prose_visible
    metrics.enabled metrics.scrape_token_secret metrics.otlp_endpoint metrics.otlp_bearer_secret
    execution.export_endpoint execution.export_bearer_secret
    mailer.adapter mailer.from mailer.domain mailer.api_key_secret
  )

  # Words people search for that a setting's own copy does not use. Job
  # concurrency, queues, pools and batching are deployment tuning and stay
  # out of @primary.
  @search_terms %{
    "pricing.tariffs" => "price prices pricing tariff tariffs",
    "pricing.local_tokens" =>
      "price pricing unpriced free zero local self-hosted ollama api equivalent estimate",
    "pricing.subscription_requests" =>
      "price pricing unpriced free zero subscription plan api equivalent estimate",
    "routing.tariff_sources" => "pricing",
    "ask.max_cost_usd_per_question" => "budget",
    "aibom.document" =>
      "bill of materials sbom aibom cyclonedx tlp sharing marking author organization subject intended use licence",
    "aibom.suppliers" =>
      "bill of materials sbom aibom cyclonedx supplier retention training licence terms region classification evidence"
  }

  # Order inside a feature follows setup, consent, policy, then tuning.
  @copy [
    {"analytics.maintainer_bearer_secret", "Maintainer receiver credential",
     "Optional encrypted credential reference for the configured receiver. Missing credentials stop delivery."},
    {"analytics.local_enabled", "Collect local platform usage",
     "Count page views and terminal workflow outcomes without storing account or session identifiers."},
    {"analytics.maintainer_enabled", "Share aggregate platform usage",
     "Separately permit closed-day counters to leave for the configured maintainer endpoint. No security audit records are shared."},
    {"analytics.plausible_endpoint", "Plausible event endpoint",
     "Optional local analytics destination, including /api/event. It receives sanitized events and transient browser IP and User-Agent for visitor counting."},
    {"analytics.plausible_domain", "Plausible site",
     "Logical site configured in your Plausible instance. Actual deployment addresses are never included in event URLs."},
    {"analytics.maintainer_endpoint", "Maintainer aggregate endpoint",
     "Explicit HTTPS receiver for the versioned aggregate protocol. There is no built-in destination."},
    {"analytics.minimum_export_events", "Minimum events to share",
     "Suppress a daily counter below this many events. This is an event floor, not a guarantee about distinct people."},
    {"analytics.retention_days", "Platform usage retention",
     "Delete local and unshared aggregate counters older than this many days. Security audit retention is separate."},
    {"audit.retention_days", "Security audit retention",
     "Keep security audit history indefinitely unless an explicit number of days (at least 30) is set. Export required records before shortening it."},
    {"security.browser_session_idle_minutes", "Browser session inactivity timeout",
     "Ask people to sign in again after this much inactivity in the web app. An identity provider can require an earlier sign-in."},
    {"security.control_mcp_oauth_enabled", "Control MCP OAuth",
     "Allow Claude and ChatGPT connectors to sign in and request access on this HTTPS installation."},
    {"security.require_mfa_for_all_roles", "Require an authenticator for all roles",
     "Everyone must verify an authenticator before making protected changes. This includes owners, operators and security administrators."},
    {"security.require_mfa_for_authority_roles", "Require an authenticator for authority roles",
     "Owners, operators and security administrators must enroll an authenticator and verify it before they administer anything. A password sign-in alone is not enough."},
    {"pricing.tariffs", "Route prices",
     "Reviewed rates for one provider and model, used when a routing profile reaches it, and for quotes."},
    {"pricing.local_tokens", "Local tokens without a rate",
     "What a self-hosted request costs when its model has no declared token rate: unpriced, $0.00, or an estimate at the model's API catalogue rate. Declared rates always win."},
    {"pricing.subscription_requests", "Subscription requests",
     "What a request served under a subscription costs: unpriced (the fee is not split), $0.00, or an estimate at the model's API list price."},
    {"gateway.topology", "Providers and routing",
     "Configure connections, model names, routing defaults and the savings baseline."},
    {"gateway.raw_capture", "Store request and response bodies",
     "Allow readable bodies to be retained. Individual keys can still opt out."},
    {"gateway.new_key_capture", "New key capture",
     "Whether new client keys capture request content. Existing keys keep their own setting."},
    {"gateway.max_capture_bytes", "Capture limit",
     "Larger bodies keep metadata only; captured bodies are never truncated."},
    {"gateway.max_body_bytes", "Request size limit",
     "Reject requests larger than this before forwarding them."},
    {"gateway.stream_keepalive_ms", "Stream keepalive interval",
     "Write an SSE comment after this much silence on a streamed response, so a proxy in front does not time it out. 0 turns it off."},
    {"gateway.max_settlement_copy_bytes", "Observation copy limit",
     "Bound the response copy kept for observation; the client stream is unaffected."},
    {"gateway.admission.max_in_flight", "Concurrent request limit",
     "Refuse new requests at this node's limit. Existing streams continue."},
    {"gateway.admission.max_observe_pending", "Observation backlog limit",
     "Refuse new requests when pending observations exceed this count."},
    {"routing.unknown_model", "Models without a quality class",
     "When a routing policy default applies, pass through or refuse a model with no declared quality class."},
    {"routing.system_one.profiles", "System One judge connections",
     "Configure typed judges, credential references, capability cards, thresholds and declared rates. The judge editor on this tab writes the same document."},
    {"routing.profiles", "Model specs: declared performance",
     "Declare latency and throughput by backend/model, with the measurement source."},
    {"routing.dispatch", "Backend capacity and waiting",
     "Set measured concurrency, foreground reserves and bounded waiting queues."},
    {"routing.native_batches", "Provider batch connections",
     "Enable native batch providers with a declared pricing source. Native submissions retain work at the provider."},
    {"routing.tariff_sources", "Price feeds",
     "Configure scoped HTTPS feeds for time-limited prices."},
    {"routing.batches_enabled", "Accept batch jobs",
     "Accept encrypted, billable jobs for supported batch providers by default. Turn on for all backends or off to pause."},
    {"routing.batch_scheduling", "Schedule batches for cheaper windows",
     "Defer eligible work for Economic routing profiles that are Enforced and unpinned when a complete cheaper forecast exists."},
    {"routing.classifier.on_path", "Allow blocking classification",
     "Allow a judge model call while the client waits. Required by blocking Classifier routing profiles."},
    {"routing.classifier.threshold", "Classifier confidence override",
     "Use each routing profile's threshold unless you set a gateway-wide override."},
    {"routing.classifier.timeout_blocking_ms", "Blocking judge timeout",
     "Limit how long an interactive request waits for classification."},
    {"routing.classifier.timeout_deferred_ms", "Background judge timeout",
     "Limit how long a background classification call waits."},
    {"routing.task_intent.on_path", "Allow blocking task judging",
     "Allow a task judge call while the client waits. Used only by Task intent routing profiles whose discovery is Before the first request."},
    {"routing.task_intent.timeout_blocking_ms", "Blocking task judge timeout",
     "Limit how long a request waits for its task to be judged before it falls back."},
    {"routing.stage.confidence_threshold", "Stage confidence override",
     "Use each routing profile's threshold unless you set a gateway-wide override."},
    {"routing.stage.picker", "Stage fallback override",
     "When Stage cannot decide, send to each routing profile's own choice of Starts on or Escalates to, unless you override it here."},
    {"routing.external.timeout_inline_ms", "Inline router timeout",
     "Limit waiting for an external router on an interactive request."},
    {"routing.external.timeout_advisory_ms", "Advisory router timeout",
     "Limit waiting for an external router in background work."},
    {"routing.external.advisory_min_interval_ms", "Advisory refresh interval",
     "Wait at least this long before refreshing a session's routing advice."},
    {"shaping.enabled", "Compress requests",
     "Compress eligible tool results for newly started sessions; turning off applies immediately."},
    {"shaping.families", "Compression methods",
     "Choose the compression methods allowed for new sessions."},
    {"shaping.retrieval", "Retrieve original tool results",
     "Let the originating key retrieve originals of shortened results held in memory."},
    {"shaping.measure_savings", "Measure token savings",
     "Permit additional provider count_tokens calls to measure compression savings."},
    {"shaping.deadline_ms", "Compression time budget",
     "Bound compression time and the size of blocks each method will attempt."},
    {"shaping.max_block_bytes", "Maximum block size",
     "Skip larger blocks before attempting any compression."},
    {"shaping.breaker_threshold", "Failures before pausing",
     "Pause compression after this many failures to protect request delivery."},
    {"shaping.breaker_cooldown_ms", "Pause after failures",
     "Wait this long before retrying compression after the circuit breaker opens."},
    {"prompt_cache.enabled", "Provider prompt caching",
     "Let ixway add provider cache markers so a repeated prompt start is read from the provider's cache at a lower rate. Needs accepted evidence; reaches new sessions only."},
    {"prompt_cache.provider_limit", "Provider cache-marker limit",
     "Most cache markers a request may carry; ixway removes the oldest per-turn markers above it. Anthropic allows 4."},
    {"prompt_cache.anthropic_mode", "Anthropic cache placement",
     "Where ixway adds a marker when the client sent none: on the last tool definition, or a top-level marker Anthropic moves forward each turn."},
    {"prompt_cache.anthropic_ttl", "Anthropic cache lifetime",
     "How long Anthropic keeps a cached prefix after its last read: 5 minutes, or 1 hour at a higher write price."},
    {"prompt_cache.openai_key_enabled", "OpenAI older-model cache key",
     "For OpenAI models before GPT-5.6, add a stable per-session cache key when the client set none, so a session's turns share one cache."},
    {"prompt_cache.openai_explicit_enabled", "OpenAI explicit cache writes",
     "On GPT-5.6 and later (Responses API), cache only a long opening developer message. Requests without one stop reading the cache. Needs its own evidence."},
    {"semantic_cache.enabled", "Response cache",
     "Answer an exact repeat of an earlier request from memory, without calling the provider. Only non-streaming text requests to backends without credentials; answers are kept five minutes."},
    {"semantic_cache.threshold", "Similarity threshold (no effect)",
     "No effect: the response cache matches exactly and ignores it. For the separate similarity lookup only. Minimum similarity for reusing a response."},
    {"semantic_cache.lookup_timeout_ms", "Cache lookup timeout (no effect)",
     "No effect: the response cache ignores it. For the separate similarity lookup only. Bounds time spent looking for a similar response."},
    {"semantic_cache.max_candidates", "Cache candidates (no effect)",
     "No effect: the response cache ignores it. For the separate similarity lookup only. Most stored responses one lookup compares."},
    {"extract.decisions", "Category source",
     "Where activity, domain, archetype and outcome come from: the labeling model, or System One."},
    {"intelligence.connections", "Intelligence connections",
     "Named inference sources available for Ixway’s own features. Each assignment pins a connection revision."},
    {"extract.backend", "Labeling backend",
     "Through ixway, direct to a provider, or off. Labeling sends real prompt and tool-result text."},
    {"extract.model", "Labeling route",
     "The model or routing profile labeling asks for. Light models label well and cost least."},
    {"extract.base_url", "Provider endpoint",
     "The provider's address. It receives the text labeling reads."},
    {"extract.api_key_secret", "Provider credential",
     "The provider's API key, by its name under Access › Secrets."},
    {"extract.gateway_url", "Gateway address",
     "Another ixway gateway's address. Labeling sends its text there instead of to this node."},
    {"extract.gateway_key_secret", "Gateway credential",
     "A virtual key for labeling through another ixway gateway, by its name under Access › Secrets."},
    {"extract.include_utility", "Label utility requests",
     "Also label short utility requests. Session summaries require their own consent; internal traffic stays excluded."},
    {"extract.include_compaction", "Label compaction requests",
     "Also label context compactions. Session summaries require their own consent; internal traffic stays excluded."},
    {"extract.call_policy", "Tool-call coverage",
     "Label every eligible tool call, or a sample: the largest, the failures and the tools you name."},
    {"extract.session_tier", "Allow session summaries",
     "Send turn summaries and each session's opening line to the labeling model."},
    {"extract.ephemeral", "Analyze without stored bodies",
     "Label turns and tool calls from memory, keeping labels, subagent titles and web calls' masked queries and URLs. Separate from storing bodies."},
    {"extract.call_top_n", "Calls sampled per session",
     "Under sampled coverage, the largest N calls, plus failures and named tools."},
    {"extract.call_min_bytes", "Minimum tool-result size",
     "Under full coverage, skip smaller results. Zero removes the floor; failures still qualify."},
    {"extract.call_tools", "Always label tools",
     "Tool names labeled under either coverage. They beat an exclusion."},
    {"extract.call_exclude_tools", "Never label tools",
     "Under full coverage, skip these names, or prefixes ending in *. Failures still qualify."},
    {"extract.escalation", "Escalate to",
     "Where a turn goes when local fingerprints are not confident: through ixway or to a provider."},
    {"extract.classification_key_secret", "Escalation gateway credential",
     "A virtual key for escalating through another ixway gateway, by its name under Access › Secrets."},
    {"extract.thinking", "Model reasoning",
     "Inherit sends nothing. Off asks the model not to reason; on requests reasoning from Anthropic models."},
    {"extract.turn_idle_ms", "Turn idle time",
     "How long a turn must be quiet before it is labeled."},
    {"ask.enabled", "Enable Ask",
     "Answer questions from your data. The model sees query results and summaries, never raw bodies."},
    {"ask.model", "Ask model", "A gateway model. Ask also needs a key with the ask role."},
    {"ask.include_content", "Let Ask read stored content",
     "Let the Ask model read stored prompts and tool-call content when a question needs it."},
    {"ask.max_cost_usd_per_question", "Spending stop threshold (USD)",
     "Stop a question once its spend reaches this; the last call can pass it."},
    {"ask.mode", "Answer mode",
     "Automatic uses tools and falls back to one query. The others force one approach."},
    {"ask.max_tool_calls", "Tool-call limit",
     "Tool calls per question before a final answer is required."},
    {"ask.max_iterations", "Model-turn limit", "Model turns per question, tool turns included."},
    {"ask.result_row_cap", "Rows sent to the model",
     "Rows of each query result Ask sends to the model."},
    {"intel.embedder", "Local fingerprinting",
     "Fingerprint turns with a local model. Needs a model and a pinned revision."},
    {"intel.model_repo", "Embedding model", "The model repository that fingerprints turns."},
    {"intel.model_revision", "Pinned model revision",
     "An immutable commit hash. Changing it starts a new fingerprint generation."},
    {"intel.contribute", "Share private fingerprints",
     "Let redacted, noise-perturbed fingerprints leave for a configured sidecar."},
    {"intel.serve", "Host the model on this node",
     "Off on proxy-only nodes that use a peer's model."},
    {"intel.offline", "Use downloaded weights only",
     "Never download weights; the files must already be cached."},
    {"intel.cache_dir", "Model cache directory", "Where downloaded model files are kept."},
    {"intel.params_filename", "Model weights filename",
     "For a model repository with another file layout."},
    {"intel.bits", "Fingerprint width (bits)",
     "A positive multiple of eight. Changing it starts a new generation."},
    {"intel.epsilon", "Fingerprint privacy parameter",
     "Lower adds more privacy noise. Changing it starts a new generation."},
    {"intel.projection_seed", "Fingerprint projection seed",
     "Expert override. Changing it starts a new generation."},
    {"intel.sequence_length", "Embedding token limit",
     "Input past this length is cut. Changing it starts a new generation."},
    {"intel.batch_size", "Embedding batch size",
     "The most inputs the local model takes at once."},
    {"intel.batch_timeout_ms", "Embedding batch wait", "The longest wait while filling a batch."},
    {"intel.ladder_threshold", "Local labeling confidence",
     "How similar a labeled turn must be before its label is reused without a model call."},
    {"intel.turn_idle_ms", "Fingerprint idle time",
     "How long a turn must be quiet before it is fingerprinted."},
    {"classify.phrases", "Traffic classification rules",
     "Phrases that mark a request as a context compaction; only the compaction list is read."},
    {"classify.spawn_tools", "Subagent spawn tools",
     "Name every tool your harnesses call to start a subagent. Replaces the shipped " <>
       "Agent, Task, delegate and spawn_agent."},
    {"classify.spawn_prompt_paths", "Subagent brief paths",
     "Where in a spawn call's arguments the child's brief sits. Replaces the shipped " <>
       "prompt and tasks[].objective."},
    {"classify.skill_tools", "Skill tools",
     "Name every tool your harnesses call to load a skill, as Tool:path to its name. " <>
       "Replaces the shipped Skill:skill."},
    {"sessions.settle_after_seconds", "Session quiet period",
     "Settle a session after this long without activity."},
    {"sessions.identity_idle_boundary_seconds", "Identity idle boundary",
     "Start a new identity interval after this gap in activity."},
    {"sessions.min_bridge_chars", "Content bridge minimum (characters)",
     "Minimum matching content used to bridge a session identity break."},
    {"inference_debt.min_occurrences", "Recurring-work minimum",
     "Require this many occurrences before reporting recurring work."},
    {"inference_debt.downgrade_rules", "Model downgrade hypotheses",
     "Declare evidenced downgrade rules for recurring-work reports."},
    {"query.enabled", "Enable Explore and query API",
     "Allow read-only queries through Explore, the query API and Ask."},
    {"query.prose_visible", "Include summaries in queries",
     "Expose summaries, purposes and narratives to queries and their consumers."},
    {"query.max_window_days", "Maximum query range",
     "Refuse queries spanning a longer time range."},
    {"query.row_cap", "Maximum query rows",
     "Limit rows returned by each query; truncated results are identified."},
    {"query.statement_timeout_ms", "Query timeout",
     "Cancel database queries that exceed this time."},
    {"outputs.free_text", "Store output descriptions",
     "Keep commit subjects, PR titles and matched result text alongside output locators."},
    {"outputs.external_links", "Allow links to captured URLs",
     "Make output URLs clickable. Off keeps them visible as plain text."},
    {"insights.individual_level", "Show individual people",
     "Allow person-level rows and pages; off shows aggregated units."},
    {"insights.min_group_size", "Minimum visible group size",
     "Smaller groups appear only within their parent group's total."},
    {"insights.individual_narratives", "Show narratives on person pages",
     "Include session purposes and narratives on a named person's page."},
    {"efficiency.detection", "Efficiency detection",
     "Choose which projects Ixway analyzes for avoidable work. Off deletes stored findings."},
    {"retention.raw_capture_days", "Raw body retention",
     "Delete full request and response captures after this age. Stored blocks have a separate policy."},
    {"retention.forget_content_days", "Stored block retention",
     "Forget block text after this many days without use; identities and attribution remain."},
    {"retention.ledger_days", "Billing history retention",
     "Delete older billing-ledger history and its dependent records. Indefinite keeps history."},
    {"aibom.document", "Bill of materials: author and subject",
     "The organization that answers for the AI bill of materials, the system it describes, and the sharing marking its exports carry by default. Never a person."},
    {"aibom.suppliers", "Bill of materials: supplier declarations",
     "What you state about each backend's supplier: hosting region, retention, training use, data classification and terms, each with its evidence. Ixway neither uses nor checks them."},
    {"retention.sweep_batch_size", "Deletion batch size",
     "Maximum records processed per transaction during retention cleanup."},
    {"retention.sweep_time_budget_ms", "Cleanup time budget",
     "Bound each scheduled cleanup run; unfinished work continues on the next run."},
    {"metrics.enabled", "Publish metrics", "Enable the gateway's Prometheus metrics endpoint."},
    {"metrics.scrape_token_secret", "Metrics access credential",
     "Named encrypted bearer credential required to scrape metrics when configured."},
    {"metrics.otlp_endpoint", "Metrics collector endpoint",
     "Optional endpoint receiving exported metrics."},
    {"metrics.otlp_bearer_secret", "Metrics export credential",
     "Named encrypted bearer credential for the metrics collector."},
    {"metrics.otlp_service_name", "Metrics service name",
     "Service name attached to exported metrics."},
    {"metrics.max_series", "Metric series limit",
     "Bound the number of metric label combinations kept in memory."},
    {"metrics.otlp_interval_ms", "Metrics export interval", "Time between metrics exports."},
    {"metrics.otlp_timeout_ms", "Metrics export timeout",
     "Maximum wait for a metrics export response."},
    {"execution.export_endpoint", "Trace collector endpoint",
     "Optional secondary trace destination; local execution storage remains authoritative."},
    {"execution.export_bearer_secret", "Trace export credential",
     "Named encrypted bearer credential for the trace collector."},
    {"execution.max_queue_batches", "Trace queue batch limit",
     "Bound the number of pending trace batches."},
    {"execution.max_queue_bytes", "Trace queue memory limit",
     "Bound the memory occupied by pending trace batches."},
    {"execution.admission_timeout_ms", "Trace admission timeout",
     "Maximum wait to admit a trace batch."},
    {"execution.persist_timeout_ms", "Trace storage timeout",
     "Maximum wait to persist a trace batch."},
    {"execution.processor_concurrency", "Trace processors",
     "Number of concurrent trace ingestion processors."},
    {"execution.batch_size", "Trace storage batch size",
     "Maximum records written together by trace ingestion."},
    {"mailer.adapter", "Email provider",
     "Choose how login links and account notifications are delivered."},
    {"mailer.from", "Sender address", "Sender used for account email."},
    {"mailer.domain", "Email domain", "Domain required by the selected email provider, if any."},
    {"mailer.api_key_secret", "Email provider credential",
     "Named encrypted API credential for the email provider."},
    {"jobs.default_concurrency", "Maintenance workers per node",
     "Maximum concurrent jobs in the default queue; changes apply live."},
    {"jobs.derive_concurrency", "Observation workers per node",
     "Maximum concurrent derivation jobs; changes apply live."},
    {"jobs.extract_concurrency", "Labeling workers per node",
     "Maximum concurrent extraction jobs; raising this can increase provider spend."},
    {"jobs.intel_concurrency", "Intelligence workers per node",
     "Maximum concurrent fingerprint jobs; changes apply live."},
    {"jobs.inference_batch_concurrency", "Batch workers per node",
     "Maximum concurrent batch jobs. Changes do not interrupt running calls or resume stopped queues."},
    {"observe.degrade_queue_envelopes", "Metadata-only backlog threshold",
     "Drop captured bodies from observations above this queued-request count."},
    {"observe.degrade_queue_bytes", "Metadata-only memory threshold",
     "Drop captured bodies from observations above this queued-byte count."},
    {"observe.max_queue_envelopes", "Observation queue limit",
     "Maximum queued observations before overflow is dropped and reported."},
    {"observe.max_queue_bytes", "Observation memory limit",
     "Maximum queued observation bytes before overflow is dropped and reported."},
    {"observe.processor_concurrency", "Observation processors",
     "Number of concurrent settlement preparation processors."},
    {"observe.batch_size", "Observation batch size", "Maximum observations written together."},
    {"observe.batch_timeout_ms", "Observation batch wait",
     "Maximum wait while filling an observation batch."},
    {"observe.write_concurrency", "Observation storage connections",
     "Connections a batch's blocks and captures are stored across."},
    {"observe.capture_compression", "Compress captured bodies",
     "Losslessly reduce retained body storage. Enabled by default; does not enable body capture."},
    {"egress.pool_size", "Connections per pool",
     "Maximum upstream connections in each pool, per origin."},
    {"egress.pool_count", "Pools per origin", "Number of upstream connection pools per origin."},
    {"egress.pool_timeout_ms", "Connection checkout timeout",
     "Maximum wait for a free upstream connection before failure or failover."},
    {"tail.flush_ms", "Live-feed refresh interval", "Time between dashboard event updates."},
    {"tail.max_events", "Live-feed event limit",
     "Maximum events retained while coalescing dashboard updates."}
  ]

  @copy Map.new(Enum.with_index(@copy), fn {{key, label, help}, order} ->
          {key, %{label: label, description: help, order: order}}
        end)

  @doc "Presentation metadata; unknown settings must acquire deliberate copy."
  @spec fetch!(String.t()) :: map()
  def fetch!(key) do
    group = key |> String.split(".") |> hd()

    @copy
    |> Map.fetch!(key)
    |> Map.merge(%{
      section: section(key, group),
      advanced: key not in @primary,
      search_terms: Map.get(@search_terms, key, "")
    })
    |> Map.merge(area(key))
  end

  # O13: a setting is placed by its object, not by the subsystem that
  # implements it. `area` is the Configure area slug and `tab` the tab of that
  # area (`nil` where the area has none); `IxwayWeb.Configure` owns the slugs.
  @key_areas %{
    "gateway.topology" => {"instance", "topology"},
    "gateway.raw_capture" => {"data", nil},
    "gateway.new_key_capture" => {"data", nil},
    "gateway.max_capture_bytes" => {"data", nil},
    "query.prose_visible" => {"data", nil},
    "extract.decisions" => {"intelligence", "categories"},
    "routing.profiles" => {"providers", "local"},
    "routing.system_one.profiles" => {"routing", "judges"},
    "routing.tariff_sources" => {"pricing", "prices"},
    "pricing.tariffs" => {"pricing", "prices"},
    "pricing.local_tokens" => {"pricing", "prices"},
    "pricing.subscription_requests" => {"pricing", "prices"}
  }

  @group_areas %{
    "aibom" => {"data", nil},
    "analytics" => {"data", nil},
    "audit" => {"data", nil},
    "security" => {"access", "security"},
    "gateway" => {"instance", "system"},
    "routing" => {"routing", "advanced"},
    "shaping" => {"optimization", "shaping"},
    "prompt_cache" => {"optimization", "caching"},
    "semantic_cache" => {"optimization", "caching"},
    "extract" => {"intelligence", "labeling"},
    "ask" => {"intelligence", "ask"},
    "intel" => {"intelligence", "local"},
    "intelligence" => {"intelligence", "connections"},
    "classify" => {"intelligence", "advanced"},
    "sessions" => {"intelligence", "advanced"},
    "inference_debt" => {"intelligence", "advanced"},
    "query" => {"intelligence", "ask"},
    "outputs" => {"data", nil},
    "efficiency" => {"data", nil},
    "insights" => {"data", nil},
    "retention" => {"data", nil},
    "metrics" => {"instance", "integrations"},
    "execution" => {"instance", "integrations"},
    "mailer" => {"instance", "integrations"},
    "observe" => {"instance", "system"},
    "jobs" => {"instance", "system"},
    "egress" => {"instance", "system"},
    "tail" => {"instance", "system"}
  }

  @doc "The Configure area and tab that hold a setting."
  @spec area(key :: String.t()) :: %{area: String.t(), tab: String.t() | nil}
  def area(key) do
    {area, tab} =
      Map.get_lazy(@key_areas, key, fn ->
        Map.fetch!(@group_areas, key |> String.split(".") |> hd())
      end)

    %{area: area, tab: tab}
  end

  defp section(key, _group)
       when key in ~w(gateway.raw_capture gateway.new_key_capture gateway.max_capture_bytes
                      query.prose_visible),
       do: "privacy"

  defp section(_key, group), do: Map.fetch!(@groups, group)

  # Gateway-wide overrides of an option each routing profile or strategy
  # otherwise sets for itself.
  @global_overrides ~w(routing.stage.confidence_threshold routing.stage.picker routing.classifier.threshold
                       routing.external.timeout_inline_ms routing.external.timeout_advisory_ms
                       routing.classifier.timeout_blocking_ms routing.classifier.timeout_deferred_ms)

  @doc "Whether a setting overrides an option every routing profile or strategy sets for itself."
  @spec global_override?(key :: String.t()) :: boolean()
  def global_override?(key), do: key in @global_overrides

  @doc """
  What privacy mode on a key or project costs (ADR-0280), shown when it is
  chosen and in the review of a project change.
  """
  @spec privacy_mode_warning() :: String.t()
  def privacy_mode_warning,
    do:
      "Lower insight quality: this traffic gets no turn, call or session summaries, no outputs, " <>
        "no readable request bodies and no replay text. Spend, tokens, cost, routing and the " <>
        "conversation structure are still recorded."

  @doc """
  What a staged change does beyond the value itself, as the review dialog
  says it before saving (ADR-0248 decision 2), or `nil` when the change
  explains itself. `value` is the staged value, or `:reset` for a reset to
  the default. A change that applies only after a restart says so through
  its declaration's `apply`, not here.
  """
  @spec consequence(key :: String.t(), value :: term()) :: String.t() | nil
  def consequence("analytics.local_enabled", true),
    do:
      "Future participating page views and workflow outcomes will be counted locally. A configured Plausible endpoint also receives sanitized events and transient browser transport metadata."

  def consequence("analytics.maintainer_enabled", true),
    do:
      "Closed-day usage counters from this consent period may leave for the configured maintainer receiver. Browser histories and audit records are excluded."

  def consequence(key, _value)
      when key in ~w(analytics.local_enabled analytics.maintainer_enabled),
      do:
        "Stops future collection for this destination and fences its pending delivery. Existing aggregates remain until retention deletes them."

  def consequence("audit.retention_days", days) when is_integer(days),
    do:
      "Security audit entries older than #{days} days become eligible for irreversible deletion. The initial bootstrap marker is retained. Export required records first."

  def consequence(key, value)
      when key in ~w(pricing.local_tokens pricing.subscription_requests) do
    outcome =
      case value do
        "zero" ->
          "settle at $0.00 by policy. Savings counts them on their own row, not as saved."

        "api_equivalent" ->
          "settle at an estimated API equivalent, labelled estimated, and count toward key " <>
            "budgets. Savings counts them on their own row. With no catalogue rate they stay " <>
            "unpriced."

        "unpriced" ->
          "stay unpriced: counted beside totals, never as $0.00."

        _reset ->
          "return to the default."
      end

    "Applies to requests settled from now on; settled requests keep their price. " <>
      "Requests without a declared price " <> outcome
  end

  def consequence("gateway.raw_capture", true),
    do:
      "Readable request and response bodies are stored from now on, for every key that has " <>
        "not opted out."

  def consequence("gateway.raw_capture", _off),
    do:
      "New bodies stop being stored. Bodies already stored stay until retention deletes them. " <>
        "Threads, the flame graph and replay structure are still built, and turn, call and " <>
        "session labels, subagent titles and web calls' masked queries and URLs still come " <>
        "from memory, but " <>
        "the request inspector, replay text and outputs read from tool results need stored " <>
        "bodies and go dark for new traffic."

  def consequence("gateway.new_key_capture", "on"),
    do:
      "Every client key created from now on captures request content, and its creator " <>
        "cannot untick it. Existing keys keep their setting; privacy mode still stores nothing."

  def consequence("gateway.new_key_capture", "off"),
    do:
      "Every client key created from now on has capture off, and its creator cannot tick it. " <>
        "Existing keys keep their setting."

  def consequence("extract.ephemeral", false),
    do:
      "Traffic whose bodies are not stored gets no turn or call labels, and so no session " <>
        "summaries, and its subagent titles and web calls' queries and URLs are not kept. " <>
        "Its turns read as " <>
        "unlabeled. Labels already written stay."

  def consequence("extract.session_tier", false),
    do:
      "Sessions stop getting summaries, purposes and outcomes. Turn and call labels continue. " <>
        "Summaries already written stay."

  def consequence("efficiency.detection", "off"),
    do:
      "Detection stops for every project. Stored findings, recommendations, their reviews and " <>
        "scan history are deleted and cannot be recovered."

  def consequence("efficiency.detection", "selected"),
    do:
      "Only projects somebody turned on are analyzed. Findings already stored for other " <>
        "projects stay until they expire."

  def consequence("efficiency.detection", _all),
    do:
      "Every active project is analyzed unless it is turned off or in privacy mode. Findings " <>
        "are stored for each person's work; each person sees their own, and access and " <>
        "insight settings decide who else does."

  def consequence("retention.raw_capture_days", days) when is_integer(days),
    do:
      "Raw bodies older than #{days} days are deleted at the next cleanup and cannot be " <>
        "recovered."

  def consequence("retention.forget_content_days", days) when is_integer(days),
    do:
      "Block text unused for #{days} days is forgotten at the next cleanup and cannot be " <>
        "recovered."

  def consequence("retention.ledger_days", days) when is_integer(days),
    do:
      "Billing history older than #{days} days is deleted at the next cleanup; spend reports " <>
        "cannot reach past it."

  def consequence(key, nil)
      when key in ~w(retention.raw_capture_days retention.forget_content_days retention.ledger_days),
      do: "Nothing is deleted by age from now on, so storage grows without a limit."

  def consequence("security.browser_session_idle_minutes", _value),
    do:
      "Shorter timeouts apply to sessions using this policy as soon as you save. Longer timeouts apply at the next sign-in."

  def consequence("security.control_mcp_oauth_enabled", true),
    do: "This HTTPS installation will accept new connector sign-ins."

  def consequence("security.control_mcp_oauth_enabled", _off),
    do: "Existing OAuth connections are revoked. Reconnecting requires fresh consent."

  def consequence("security.require_mfa_for_all_roles", true),
    do: "Every role needs authenticator verification for protected changes as soon as you save."

  def consequence("security.require_mfa_for_all_roles", _off),
    do: "The separate authority-role requirement applies again."

  def consequence("security.require_mfa_for_authority_roles", true),
    do:
      "Applies at once: an owner, operator or security administrator without an " <>
        "authenticator can only enroll one until they do, so check each has one first."

  def consequence("security.require_mfa_for_authority_roles", _off),
    do:
      "Authority roles may administer after a recent password sign-in alone, as other " <>
        "accounts without an authenticator do."

  def consequence("shaping.enabled", true),
    do:
      "Your provider receives compressed content for sessions that start from now. Original " <>
        "client bytes remain the basis for identity and billing."

  def consequence("shaping.enabled", _off),
    do:
      "Compression stops at once, and every live compressed session misses its prompt cache once."

  def consequence("shaping.retrieval", true),
    do:
      "Originals of shortened tool results are held in memory, readable by the key that sent " <>
        "them."

  def consequence("shaping.retrieval", _off),
    do: "Retrieval markers in live lossy sessions stop redeeming."

  def consequence("shaping.families", _families),
    do: "Applies to sessions that start from now; live sessions keep their methods."

  def consequence("prompt_cache.enabled", true),
    do:
      "Sessions that start from now get cache markers wherever accepted evidence covers the " <>
        "policy; live sessions are left as they are."

  def consequence("prompt_cache.enabled", _off),
    do: "ixway stops adding and trimming cache markers in every session from the next request."

  def consequence(key, value)
      when key in ~w(prompt_cache.anthropic_mode prompt_cache.anthropic_ttl) and value != :reset,
      do:
        "Applies from the next request, live sessions included. Without accepted evidence for " <>
          "this placement and lifetime, ixway stops adding Anthropic markers."

  def consequence("prompt_cache.openai_key_enabled", true),
    do:
      "OpenAI sessions on older models that start from now get a cache key, if accepted " <>
        "evidence covers it."

  def consequence("prompt_cache.openai_explicit_enabled", true),
    do:
      "New GPT-5.6+ sessions cache only a long opening developer message; their other " <>
        "requests stop reading the provider cache. Needs accepted evidence."

  def consequence(key, false)
      when key in ~w(prompt_cache.openai_key_enabled prompt_cache.openai_explicit_enabled),
      do: "Applies to every OpenAI session from the next request."

  def consequence("semantic_cache.enabled", true),
    do:
      "From the next request, an exact repeat of an eligible request within five minutes is " <>
        "answered from memory without calling the provider, even if the right answer changed."

  def consequence("semantic_cache.enabled", _off),
    do: "Stored responses stop being served from the next request."

  def consequence("gateway.topology", :reset),
    do:
      "Discards every backend, model declaration, routing profile, savings baseline and Codex " <>
        "backend saved in this instance, and goes back to the config files. Stored credentials " <>
        "are kept, and the discarded version stays in Activity."

  def consequence("gateway.topology", _document),
    do:
      "Replaces every backend, model declaration, routing profile and savings baseline at once; " <>
        "the current version stays in History."

  def consequence(key, value) when key in @global_overrides and value != :reset,
    do:
      "Overrides this option in every routing profile and strategy, over their own " <>
        "configuration."

  # Labeling runs on every turn and tool call, so the model's class is most
  # of its cost. Settings › Intelligence warns as the model is chosen; the
  # dialog says it again before anything is saved.
  def consequence("extract.model", model) when is_binary(model) and model != "" do
    case ExtractOptions.class_of(model) do
      :frontier ->
        "#{model} is a frontier model. Labeling calls it for every turn and tool call, " <>
          "which can cost many times a light model."

      :standard ->
        "#{model} is a standard model. Labeling with it costs several times a light model."

      _light_or_undeclared ->
        nil
    end
  end

  def consequence("extract.backend", "self"),
    do:
      "Labeling goes through this gateway on the labeling key. A saved provider endpoint " <>
        "and credential stay, unused."

  def consequence("extract.backend", direct) when direct in ~w(openai anthropic),
    do:
      "Labeling text goes straight to the provider endpoint, and its spend does not reach " <>
        "the ledger. A saved gateway credential stays, unused."

  def consequence("extract.backend", "off"),
    do: "Labeling stops. Labels already written are kept."

  def consequence(_key, _value), do: nil

  @doc """
  Everything a staged change says beyond its value, in review order: its
  `consequence/2`, then "Applies after the next restart." for a setting
  declared `apply: :restart`. `setting` is a `Ixway.Operator.Settings.definitions/0`
  entry; `value` is the staged value, or `:reset`. The Configure review dialog
  and a control-MCP plan both read this.
  """
  @spec review_consequences(setting :: map(), value :: term()) :: [String.t()]
  def review_consequences(%{key: key} = setting, value) do
    Enum.reject(
      [
        consequence(key, value),
        Map.get(setting, :apply) == :restart && "Applies after the next restart."
      ],
      &(&1 in [nil, false])
    )
  end

  @doc """
  A stored change-log value (`%{"value" => …}`, or `nil` for the default) in
  the setting's own terms: "on", "15 minutes", "No limit". A document says
  only "document".
  """
  @spec value_text(setting :: map(), stored :: map() | nil) :: String.t()
  def value_text(%{type: type}, _stored) when type in @documents, do: "document"
  def value_text(_setting, nil), do: "default"

  def value_text(%{key: "security.browser_session_idle_minutes"}, %{"value" => minutes})
      when is_integer(minutes),
      do: browser_inactivity_label(minutes)

  def value_text(setting, %{"value" => value}), do: shown(setting.control, value)
  def value_text(_setting, _stored), do: "—"

  @doc "A browser inactivity preset expressed as minutes or hours."
  @spec browser_inactivity_label(non_neg_integer()) :: String.t()
  def browser_inactivity_label(60), do: "1 hour"

  def browser_inactivity_label(minutes) when rem(minutes, 60) == 0,
    do: "#{div(minutes, 60)} hours"

  def browser_inactivity_label(minutes), do: "#{minutes} minutes"

  @doc "A setting's value in force, as a review's before column says it."
  @spec before_text(setting :: map()) :: String.t()
  def before_text(%{key: "routing.batches_enabled"} = setting) do
    if Settings.automatic_batches?(setting),
      do: batch_mode(:reset),
      else: batch_mode(setting.value)
  end

  def before_text(%{type: type}) when type in @documents, do: "saved document"
  def before_text(setting), do: value_text(setting, %{"value" => stored(setting.value)})

  @doc "A staged value (`:reset` for the default), as a review's after column says it."
  @spec after_text(setting :: map(), value :: term()) :: String.t()
  def after_text(%{key: "routing.batches_enabled"}, value), do: batch_mode(value)
  def after_text(_setting, :reset), do: "default"
  def after_text(%{type: type}, _value) when type in @documents, do: "edited document"
  def after_text(setting, value), do: value_text(setting, %{"value" => stored(value)})

  defp batch_mode(:reset), do: "Automatic · supported providers"
  defp batch_mode(true), do: "On for all backends"
  defp batch_mode(false), do: "Off"

  defp stored(:infinity), do: "infinity"
  defp stored(value), do: value

  defp shown(_control, true), do: "on"
  defp shown(_control, false), do: "off"
  defp shown(%{none: %{value: none, label: label}}, value) when value == none, do: label
  defp shown(_control, "infinity"), do: "No limit"
  defp shown(_control, nil), do: "—"

  defp shown(%{control: kind} = control, value)
       when kind in [:duration, :bytes] and is_integer(value) do
    {amount, unit} = SettingUnits.display(control, value)
    "#{amount} #{SettingUnits.unit_label(unit)}"
  end

  defp shown(%{control: :money}, value) when is_number(value), do: "$#{value}"
  defp shown(_control, value) when is_list(value), do: Enum.join(value, ", ")
  defp shown(_control, value), do: to_string(value)
end
