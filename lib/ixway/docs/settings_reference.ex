defmodule Ixway.Docs.SettingsReference do
  @moduledoc """
  The settings reference, generated from `Ixway.Operator.Settings.definitions/0`:
  one row per declared setting, served at `/docs/settings-reference` after the
  stub page's prose.

  A row is what the code declares — key, label, effect line, control and
  bounds, declared default, environment variable, scope, managed-install owner,
  whether it applies live or after a restart — plus the section that explains
  the key (`Ixway.Docs.for_key/1`). It never carries an installation's value:
  the default is the code's (`Settings.declared_default/1`), not the one this
  node resolved.

  `note` is the technical line a setting row used to hide behind "Details &
  reset", kept here where a reader looking up a key will find it.

  On a managed installation the reference follows `Ixway.ManagedPolicy`'s
  presentation (ADR-0252 decision 1): a setting the host hides is omitted,
  and one it shows carries `presentation: :shown`, which the page tags
  "managed by your host". A standalone installation lists every setting.
  """

  alias Ixway.{Docs, ManagedPolicy}
  alias Ixway.Operator.Settings

  @notes %{
    "ask.enabled" =>
      "Serves /ask. Questions, query results and session summaries go to the model that serves ask.model; never prompt or response bodies.",
    "ask.include_content" =>
      "Lets Ask read stored prompts and tool-call content, a bounded amount per call, and send it to the model that serves ask.model.",
    "ask.max_cost_usd_per_question" =>
      "Stops a question once its settled loopback spend reaches this; the ask key's budget is the outer bound.",
    "ask.max_iterations" => "The most model turns one question may take, tool calls included.",
    "ask.max_tool_calls" =>
      "The most tool calls one question may make before the model is asked for a final answer.",
    "ask.mode" =>
      "How Ask asks: tools (the loop only), single_query (one validated query ixway runs and renders), or auto (the loop, falling through to single_query when it would answer ungrounded).",
    "ask.model" =>
      "The model Ask calls through this gateway; unset resolves Ask off. Needs an active role: ask key.",
    "ask.result_row_cap" =>
      "The most rows a tool result carries to the model; a cut result says truncated.",
    "efficiency.detection" =>
      "Which projects Ixway analyzes for efficiency findings: all active projects, only the selected ones, or off. Off deletes stored findings, recommendations and scan history.",
    "execution.export_bearer_secret" =>
      "The name of an encrypted credential in the secrets vault; never the plaintext value.",
    "execution.export_endpoint" =>
      "Optional secondary OTLP sink. Local execution storage remains authoritative.",
    "extract.api_key_secret" =>
      "The name of an encrypted credential in the secrets vault; never the plaintext value.",
    "extract.backend" =>
      "Enables prompt-digest labeling. A remote backend receives real prompt text.",
    "extract.classification_key_secret" =>
      "The name of an encrypted credential in the secrets vault; never the plaintext value.",
    "extract.ephemeral" =>
      "Labels finished turns and tool calls from request bytes in memory, storing the labels, subagent titles and web calls' masked queries and URLs. On by default; turning capture off does not turn it off.",
    "extract.gateway_key_secret" =>
      "The name of an encrypted credential in the secrets vault; never the plaintext value.",
    "extract.include_compaction" =>
      "Allows analysis of retained compaction requests. Session summaries still need their own permission. Ixway internal traffic is always excluded.",
    "extract.include_utility" =>
      "Allows analysis of retained utility requests and their tool calls. Session summaries still need their own permission. Ixway internal traffic is always excluded.",
    "extract.session_tier" =>
      "Allows session summaries, including turn summaries and the session opening line. On by default.",
    "gateway.new_key_capture" =>
      "Capture on new client keys: on and off lock every new key; creator_choice lets its creator choose, starting ticked. Role keys and existing keys are unaffected.",
    "gateway.raw_capture" =>
      "Global permission to retain readable request and response bodies; each key may still opt out.",
    "gateway.topology" =>
      "Atomic backends, aliases, intents, defaults, policies, and counterfactual baseline.",
    "insights.individual_level" =>
      "Allows per-person rows and person pages; off collapses every tree at its leaf unit.",
    "insights.individual_narratives" =>
      "Renders session purpose and narrative text on a named person's page.",
    "insights.min_group_size" =>
      "A unit with fewer active people than this is shown only inside its parent's total.",
    "intel.contribute" =>
      "Allows bounded, differentially private fingerprints to leave for a configured sidecar.",
    "intel.model_revision" =>
      "Pinned model commit hash. Branch names are refused because the fingerprint generation must be immutable.",
    "jobs.default_concurrency" =>
      "Maximum jobs executing concurrently on this queue on each node; changes scale the live queue.",
    "jobs.derive_concurrency" =>
      "Maximum jobs executing concurrently on this queue on each node; changes scale the live queue.",
    "jobs.extract_concurrency" =>
      "Maximum jobs executing concurrently on this queue on each node; changes scale the live queue.",
    "jobs.inference_batch_concurrency" =>
      "Durable batch workers per gateway node (default 2). Live changes do not preempt running work; dispatch limits still apply.",
    "jobs.intel_concurrency" =>
      "Maximum jobs executing concurrently on this queue on each node; changes scale the live queue.",
    "mailer.api_key_secret" =>
      "The name of an encrypted credential in the secrets vault; never the plaintext value.",
    "metrics.otlp_bearer_secret" =>
      "The name of an encrypted credential in the secrets vault; never the plaintext value.",
    "metrics.scrape_token_secret" =>
      "The name of an encrypted credential in the secrets vault; never the plaintext value.",
    "outputs.external_links" =>
      "Renders an output's http(s) locator — a pull request URL, a commit on a resolved repository — as a link out of the dashboard. Off, locators are quoted as text: they are captured content served to operators.",
    "outputs.free_text" =>
      "Stores commit subjects, PR titles, and the matched result line on outputs (Tier 2). On by default; may be lowered to locators only (Tier 1).",
    "pricing.tariffs" =>
      "Versioned conditional rates and declared coverage for exact backend/model routes.",
    "prompt_cache.enabled" =>
      "Requests evidence-gated provider prompt-cache controls for new sessions.",
    "prompt_cache.openai_explicit_enabled" =>
      "Requests evidence-gated explicit cache writes on native GPT-5.6+ Responses traffic.",
    "query.enabled" =>
      "Serves the explorer and the query API; off refuses every query with the pool still up.",
    "query.max_window_days" =>
      "The widest time range one query may cover; a wider request is refused before it runs.",
    "query.prose_visible" =>
      "Exposes summaries, purposes and narratives to queries; off removes them from the model.",
    "query.row_cap" =>
      "The most rows one query returns; a result cut here says so rather than hiding it.",
    "query.statement_timeout_ms" =>
      "Cancels a query on the server after this long; a pool parameter, so it applies at the next boot.",
    "retention.ledger_days" =>
      "Deletes billing-ledger history after this many days; blank keeps it forever.",
    "routing.batch_scheduling" =>
      "Default on within enabled batches: defer eligible Economic/enforce/unpinned items into known cheaper windows.",
    "routing.batches_enabled" =>
      "By default, accepts jobs for direct batch-capable providers. Explicitly enabling it also accepts ordinary queued jobs for other backends.",
    "routing.classifier.on_path" =>
      "Consents to the Classifier strategy calling a judge model inside the request. While false, an intent asking for it is refused at boot.",
    "routing.classifier.threshold" =>
      "Overrides what an intent declared as the Classifier's threshold. Unset, each intent's own option applies.",
    "routing.classifier.timeout_blocking_ms" =>
      "Receive timeout for the Classifier strategy's judge call, by call mode.",
    "routing.classifier.timeout_deferred_ms" =>
      "Receive timeout for the Classifier strategy's judge call, by call mode.",
    "routing.task_intent.on_path" =>
      "Consents to a Task intent profile with blocking discovery calling its judge inside a request, once per session scope. Read per request; an intent never fails to load for it.",
    "routing.task_intent.timeout_blocking_ms" =>
      "Longest a request waits on a blocking Task intent judge step (1–5000 ms) before falling back as judge_timeout; the call is also capped by the judge's own timeout.",
    "routing.dispatch" =>
      "Backend concurrency allocations, foreground reserves, bounded queues and aging.",
    "routing.external.advisory_min_interval_ms" =>
      "Minimum time between advisory refreshes of one session's External-strategy verdict.",
    "routing.external.timeout_advisory_ms" =>
      "Receive timeout for the External strategy's Switchyard client, by call mode.",
    "routing.external.timeout_inline_ms" =>
      "Receive timeout for the External strategy's Switchyard client, by call mode.",
    "routing.native_batches" =>
      "Explicit native provider batch backends and declared contract price multipliers. Submission consents to provider retention.",
    "routing.profiles" =>
      "Declared backend/model latency, throughput and optional marginal local cost, with source_ref.",
    "routing.stage.confidence_threshold" =>
      "Overrides what an intent declared for the Stage strategy. Unset, each intent's own options apply.",
    "routing.stage.picker" =>
      "Overrides what an intent declared for the Stage strategy. Unset, each intent's own options apply.",
    "routing.system_one.profiles" =>
      "Versioned decision-model connections, credential references, capability cards, thresholds and declared rates. Routing profiles opt in separately; preview is the default.",
    "routing.tariff_sources" =>
      "Automatic HTTPS price feeds, backend/model scope, provenance and freshness bounds.",
    "routing.unknown_model" =>
      "What a key's default intent does with a model no backend declares a capability class for: pass the client's own name through, or refuse it.",
    "security.require_mfa_for_all_roles" =>
      "Every local role must enroll and verify an authenticator before protected changes. The authority-role requirement is included while this is on.",
    "security.require_mfa_for_authority_roles" =>
      "Require owners, operators and security administrators to verify an authenticator before protected changes. Optional on a new self-hosted installation.",
    "semantic_cache.enabled" =>
      "Requests evidence-gated semantic reuse; no accepted artifact still means fail closed.",
    "shaping.measure_savings" =>
      "Permits count_tokens calls the client did not request to attest shaped-token savings."
  }

  @type row :: %{
          key: String.t(),
          label: String.t(),
          description: String.t(),
          group_label: String.t(),
          control: map(),
          options: [String.t()],
          default:
            {:value, term()}
            | {:boot, term()}
            | {:schedulers, pos_integer()}
            | :batch_provider_available,
          env: String.t() | nil,
          scope: String.t(),
          owner: :customer | :deployment | :unclassified,
          presentation: :editable | :shown | :hidden,
          apply: atom(),
          note: String.t() | nil,
          section: String.t() | nil
        }

  @doc """
  One row per declared setting, by key; on a managed installation (`managed?`)
  only the settings its host does not hide.
  """
  @spec rows(catalog :: Docs.catalog(), managed? :: boolean()) :: [row()]
  def rows(catalog \\ Docs.catalog(), managed? \\ ManagedPolicy.managed?()) do
    for setting <- Settings.definitions(),
        not managed? or ManagedPolicy.presentation(setting.key) != :hidden do
      %{
        key: setting.key,
        label: setting.label,
        description: setting.description,
        group_label: setting.group_label,
        control: setting.control,
        options: setting.options,
        default: Settings.declared_default(setting.key),
        env: setting.env,
        scope: setting.control.scope,
        owner: setting.management_owner,
        presentation: ManagedPolicy.presentation(setting.key),
        apply: setting.apply,
        note: Map.get(@notes, setting.key),
        section: with(%{id: id} <- Docs.for_key(setting.key, catalog), do: id)
      }
    end
  end
end
