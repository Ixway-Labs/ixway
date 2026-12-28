defmodule Ixway.ManagedPolicy do
  @moduledoc """
  Deployment-owned restrictions for an externally managed single organization.

  This is a closed customer-write catalogue, independent of actor/source labels.
  Standalone deployments keep their existing controls. In managed mode, stored
  overrides of deployment-owned fields are ignored; deployment configuration is
  authoritative. A new setting or maintenance operation requires classification.

  ## Presentation (ADR-0252 decisions 1 and 2)

  Every deployment-owned setting also declares how a managed customer sees it
  (`presentation/1`): `:shown` renders read-only with "managed by your host"
  wherever its page draws it (a field that belongs to a choice, such as the
  labeling route, is drawn only while that choice is in use), `:hidden` is
  absent. Shown covers the limits and behaviour a customer runs
  into; hidden is internal tuning. A setting named in neither list fails
  closed to hidden, and the catalogue test fails on it. A customer-owned
  setting is `:editable` on both installations.

  ## Customer documents (ADR-0252 decisions 3 to 5)

  `gateway.topology` and `routing.system_one.profiles` are customer-owned,
  but field by field: `Ixway.ManagedPolicy.Gateway` names what in them stays
  the host's — non-shipped modules, host credentials, host infrastructure and
  any destination that fails `Ixway.EgressGuard`. `setting_value_write/2` is
  that check at the persistence boundary, and `stored_admissible?/2` keeps a
  stored document that fails it from becoming effective.
  """

  alias Ixway.Gateway.Registry
  alias Ixway.ManagedPolicy.Gateway
  alias Ixway.Operator.Settings

  @customer_settings ~w(
    aibom.document
    aibom.suppliers
    analytics.local_enabled
    analytics.maintainer_enabled
    ask.enabled
    ask.include_content
    efficiency.detection
    extract.call_exclude_tools
    extract.call_policy
    extract.call_tools
    extract.ephemeral
    extract.include_compaction
    extract.include_utility
    extract.session_tier
    extract.thinking
    gateway.new_key_capture
    gateway.raw_capture
    gateway.topology
    inference_debt.downgrade_rules
    insights.individual_level
    insights.individual_narratives
    insights.min_group_size
    intel.contribute
    outputs.external_links
    outputs.free_text
    pricing.local_tokens
    pricing.subscription_requests
    pricing.tariffs
    prompt_cache.anthropic_mode
    prompt_cache.anthropic_ttl
    prompt_cache.enabled
    prompt_cache.openai_explicit_enabled
    prompt_cache.openai_key_enabled
    prompt_cache.provider_limit
    query.enabled
    query.prose_visible
    routing.batch_scheduling
    routing.profiles
    routing.stage.confidence_threshold
    routing.stage.picker
    routing.system_one.profiles
    routing.unknown_model
    security.browser_session_idle_minutes
    security.control_mcp_oauth_enabled
    security.require_mfa_for_all_roles
    security.require_mfa_for_authority_roles
    semantic_cache.enabled
    semantic_cache.threshold
    shaping.enabled
    shaping.families
    shaping.measure_savings
    shaping.retrieval
  )
  @deployment_settings ~w(
    analytics.plausible_endpoint
    analytics.plausible_domain
    analytics.maintainer_endpoint
    analytics.maintainer_bearer_secret
    analytics.minimum_export_events
    analytics.retention_days
    audit.retention_days
    ask.max_cost_usd_per_question
    ask.max_iterations
    ask.max_tool_calls
    ask.mode
    ask.model
    ask.result_row_cap
    classify.phrases
    classify.skill_tools
    classify.spawn_prompt_paths
    classify.spawn_tools
    egress.pool_count
    egress.pool_size
    egress.pool_timeout_ms
    execution.admission_timeout_ms
    execution.batch_size
    execution.export_bearer_secret
    execution.export_endpoint
    execution.max_queue_batches
    execution.max_queue_bytes
    execution.persist_timeout_ms
    execution.processor_concurrency
    extract.api_key_secret
    extract.backend
    extract.base_url
    extract.call_min_bytes
    extract.call_top_n
    extract.classification_key_secret
    extract.decisions
    extract.escalation
    extract.gateway_key_secret
    extract.gateway_url
    extract.model
    extract.turn_idle_ms
    gateway.admission.max_in_flight
    gateway.admission.max_observe_pending
    gateway.max_body_bytes
    gateway.max_capture_bytes
    gateway.max_settlement_copy_bytes
    gateway.stream_keepalive_ms
    inference_debt.min_occurrences
    intelligence.connections
    intel.batch_size
    intel.batch_timeout_ms
    intel.bits
    intel.cache_dir
    intel.embedder
    intel.epsilon
    intel.ladder_threshold
    intel.model_repo
    intel.model_revision
    intel.offline
    intel.params_filename
    intel.projection_seed
    intel.sequence_length
    intel.serve
    intel.turn_idle_ms
    jobs.default_concurrency
    jobs.derive_concurrency
    jobs.extract_concurrency
    jobs.inference_batch_concurrency
    jobs.intel_concurrency
    mailer.adapter
    mailer.api_key_secret
    mailer.domain
    mailer.from
    metrics.enabled
    metrics.max_series
    metrics.otlp_bearer_secret
    metrics.otlp_endpoint
    metrics.otlp_interval_ms
    metrics.otlp_service_name
    metrics.otlp_timeout_ms
    metrics.scrape_token_secret
    observe.batch_size
    observe.batch_timeout_ms
    observe.capture_compression
    observe.degrade_queue_bytes
    observe.degrade_queue_envelopes
    observe.max_queue_bytes
    observe.max_queue_envelopes
    observe.processor_concurrency
    observe.write_concurrency
    query.max_window_days
    query.row_cap
    query.statement_timeout_ms
    retention.forget_content_days
    retention.ledger_days
    retention.raw_capture_days
    retention.sweep_batch_size
    retention.sweep_time_budget_ms
    routing.batches_enabled
    routing.classifier.on_path
    routing.classifier.threshold
    routing.classifier.timeout_blocking_ms
    routing.classifier.timeout_deferred_ms
    routing.dispatch
    routing.external.advisory_min_interval_ms
    routing.external.timeout_advisory_ms
    routing.external.timeout_inline_ms
    routing.native_batches
    routing.task_intent.on_path
    routing.task_intent.timeout_blocking_ms
    routing.tariff_sources
    semantic_cache.lookup_timeout_ms
    semantic_cache.max_candidates
    sessions.identity_idle_boundary_seconds
    sessions.min_bridge_chars
    sessions.settle_after_seconds
    shaping.breaker_cooldown_ms
    shaping.breaker_threshold
    shaping.deadline_ms
    shaping.max_block_bytes
    tail.flush_ms
    tail.max_events
  )
  # ADR-0252 decision 1, per `docs/management.md`.
  # Shown: a limit or behaviour a hosted customer runs into.
  @shown_settings ~w(
    analytics.plausible_endpoint
    analytics.plausible_domain
    analytics.maintainer_endpoint
    analytics.minimum_export_events
    analytics.retention_days
    audit.retention_days
    ask.max_cost_usd_per_question
    ask.max_iterations
    ask.max_tool_calls
    ask.mode
    ask.model
    ask.result_row_cap
    extract.backend
    extract.model
    gateway.admission.max_in_flight
    gateway.admission.max_observe_pending
    gateway.max_body_bytes
    gateway.max_capture_bytes
    gateway.stream_keepalive_ms
    mailer.from
    query.max_window_days
    query.row_cap
    query.statement_timeout_ms
    retention.forget_content_days
    retention.ledger_days
    retention.raw_capture_days
    routing.classifier.on_path
    routing.classifier.threshold
    routing.tariff_sources
    routing.task_intent.on_path
  )
  # Hidden: internal tuning, and the host's own destinations and secrets.
  @hidden_settings ~w(
    analytics.maintainer_bearer_secret
    classify.phrases
    classify.skill_tools
    classify.spawn_prompt_paths
    classify.spawn_tools
    egress.pool_count
    egress.pool_size
    egress.pool_timeout_ms
    execution.admission_timeout_ms
    execution.batch_size
    execution.export_bearer_secret
    execution.export_endpoint
    execution.max_queue_batches
    execution.max_queue_bytes
    execution.persist_timeout_ms
    execution.processor_concurrency
    extract.api_key_secret
    extract.base_url
    extract.call_min_bytes
    extract.call_top_n
    extract.classification_key_secret
    extract.decisions
    extract.escalation
    extract.gateway_key_secret
    extract.gateway_url
    extract.turn_idle_ms
    gateway.max_settlement_copy_bytes
    inference_debt.min_occurrences
    intelligence.connections
    intel.batch_size
    intel.batch_timeout_ms
    intel.bits
    intel.cache_dir
    intel.embedder
    intel.epsilon
    intel.ladder_threshold
    intel.model_repo
    intel.model_revision
    intel.offline
    intel.params_filename
    intel.projection_seed
    intel.sequence_length
    intel.serve
    intel.turn_idle_ms
    jobs.default_concurrency
    jobs.derive_concurrency
    jobs.extract_concurrency
    jobs.inference_batch_concurrency
    jobs.intel_concurrency
    mailer.adapter
    mailer.api_key_secret
    mailer.domain
    metrics.enabled
    metrics.max_series
    metrics.otlp_bearer_secret
    metrics.otlp_endpoint
    metrics.otlp_interval_ms
    metrics.otlp_service_name
    metrics.otlp_timeout_ms
    metrics.scrape_token_secret
    observe.batch_size
    observe.batch_timeout_ms
    observe.capture_compression
    observe.degrade_queue_bytes
    observe.degrade_queue_envelopes
    observe.max_queue_bytes
    observe.max_queue_envelopes
    observe.processor_concurrency
    observe.write_concurrency
    retention.sweep_batch_size
    retention.sweep_time_budget_ms
    routing.batches_enabled
    routing.classifier.timeout_blocking_ms
    routing.classifier.timeout_deferred_ms
    routing.dispatch
    routing.external.advisory_min_interval_ms
    routing.external.timeout_advisory_ms
    routing.external.timeout_inline_ms
    routing.native_batches
    routing.task_intent.timeout_blocking_ms
    semantic_cache.lookup_timeout_ms
    semantic_cache.max_candidates
    sessions.identity_idle_boundary_seconds
    sessions.min_bridge_chars
    sessions.settle_after_seconds
    shaping.breaker_cooldown_ms
    shaping.breaker_threshold
    shaping.deadline_ms
    shaping.max_block_bytes
    tail.flush_ms
    tail.max_events
  )
  # Customer-owned documents whose fields are checked one by one.
  @field_checked ~w(gateway.topology routing.system_one.profiles)
  @customer_operations ~w(audit verify_chain)
  @deployment_operations ~w(extract intel_backfill reingest pricing_seed probe_capabilities latency_eval intel_eval rollups_rebuild tool_call_digests)

  @doc "Checks whether an external deployment controls this installation."
  @spec managed?() :: boolean()
  def managed?, do: Ixway.Installation.configured()[:mode] == :managed

  @doc "Maps each classified setting to the party that owns it in managed mode."
  @spec settings() :: map()
  def settings do
    Map.merge(
      Map.new(@customer_settings, &{&1, :customer}),
      Map.new(@deployment_settings, &{&1, :deployment})
    )
  end

  @doc "Identifies customer and deployment settings, preserving unknown keys as unclassified."
  @spec setting_owner(key :: term()) :: :customer | :deployment | :unclassified
  def setting_owner(key) when key in @customer_settings, do: :customer
  def setting_owner(key) when key in @deployment_settings, do: :deployment
  def setting_owner(_), do: :unclassified

  @doc "Checks whether deployment policy prevents customer edits to this setting."
  @spec setting_locked?(key :: term()) :: boolean()
  def setting_locked?(key), do: managed?() and setting_owner(key) != :customer

  @doc "Rejects changes to locked settings before a customer write."
  @spec setting_write(key :: term()) :: :ok | {:error, :managed_setting}
  def setting_write(key), do: if(setting_locked?(key), do: {:error, :managed_setting}, else: :ok)

  @doc """
  How a managed customer sees `key`: `:editable` (customer-owned), `:shown`
  (read-only, "managed by your host") or `:hidden` (absent). Unclassified
  fails closed to `:hidden`. A standalone installation shows every setting;
  see `visible?/1`.
  """
  @spec presentation(key :: term()) :: :editable | :shown | :hidden
  def presentation(key) when key in @customer_settings, do: :editable
  def presentation(key) when key in @shown_settings, do: :shown
  def presentation(_key), do: :hidden

  @doc "Every deployment-owned setting's declared presentation, for the catalogue test."
  @spec presentations() :: %{String.t() => :shown | :hidden}
  def presentations do
    Map.merge(
      Map.new(@shown_settings, &{&1, :shown}),
      Map.new(@hidden_settings, &{&1, :hidden})
    )
  end

  @doc "Whether `key` renders here: everywhere on a standalone installation, unless hidden on a managed one."
  @spec visible?(key :: term()) :: boolean()
  def visible?(key) do
    cond do
      not managed?() -> true
      customer_settings_only?() -> setting_owner(key) == :customer
      true -> presentation(key) != :hidden
    end
  end

  @doc "Whether this managed installation presents only customer-owned settings."
  @spec customer_settings_only?() :: boolean()
  def customer_settings_only? do
    managed?() and Application.get_env(:ixway, __MODULE__, [])[:presentation] == :customer_only
  end

  @doc "Whether `key` is a customer document whose fields are checked one by one (ADR-0252 decision 3)."
  @spec field_checked?(key :: term()) :: boolean()
  def field_checked?(key), do: key in @field_checked

  @doc "Whether the host may supply `key`'s default through `IXWAY_MANAGED_SETTINGS`."
  @spec deployment_default?(key :: term()) :: boolean()
  def deployment_default?(key), do: setting_owner(key) == :deployment or field_checked?(key)

  @doc """
  The persistence boundary's field check for a validated value: on a managed
  installation, a customer document may carry no value the host owns
  (`Ixway.ManagedPolicy.Gateway`). Customer URLs are resolved now.
  """
  @spec setting_value_write(key :: term(), value :: term()) :: :ok | {:error, String.t()}
  def setting_value_write(key, value) do
    if managed?() and field_checked?(key) do
      key
      |> Gateway.refusals(value, Gateway.baseline(key), :resolve)
      |> refused()
    else
      :ok
    end
  end

  defp refused([]), do: :ok
  defp refused(refusals), do: {:error, "Managed by your host: " <> Enum.join(refusals, "; ")}

  @doc """
  Whether a stored customer document may become effective here. On a
  managed installation it must pass the field check's static half; one that
  does not (written before the installation was managed, or carrying a host
  value the host has since changed) is ignored for the host's own document,
  as a stored deployment-owned value is.
  """
  @spec stored_admissible?(key :: term(), value :: term()) :: boolean()
  def stored_admissible?(key, value) do
    not managed?() or not field_checked?(key) or
      Gateway.refusals(
        key,
        value,
        Gateway.baseline(key),
        :static
      ) == []
  end

  @doc """
  The hosts a customer named, which `Ixway.EgressGuard.TCP` re-checks when a
  connection opens: every backend and System One judge URL host the
  effective configuration routes to that the host's own documents do not
  name. Read once per new connection on a managed installation.
  """
  @spec customer_hosts() :: MapSet.t(String.t())
  def customer_hosts do
    backends = Enum.map(Registry.backends(), & &1.base_url)

    judges =
      "routing.system_one.profiles"
      |> Settings.value!()
      |> Map.values()
      |> Enum.map(&Gateway.judge_url/1)

    MapSet.difference(Gateway.hosts(backends ++ judges), Gateway.deployment_hosts())
  end

  @doc "Boot-validated deployment defaults; never populated from customer settings."
  @spec setting_default(key :: String.t(), fallback :: term()) :: term()
  def setting_default(key, fallback) do
    :ixway
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:settings, %{})
    |> Map.get(key, fallback)
  end

  @doc "Maps operator actions to their owners under managed deployment policy."
  @spec operations() :: map()
  def operations do
    Map.merge(
      Map.new(@customer_operations, &{&1, :customer}),
      Map.new(@deployment_operations, &{&1, :deployment})
    )
  end

  @doc "Checks whether a customer can initiate this operation under deployment policy."
  @spec operation_write(kind :: term()) :: :ok | {:error, :managed_operation}
  def operation_write(kind) do
    if managed?() and kind not in @customer_operations,
      do: {:error, :managed_operation},
      else: :ok
  end

  @doc "Rejects local account admission when the deployment owns that decision."
  @spec local_admission() :: :ok | {:error, :externally_managed}
  def local_admission, do: if(managed?(), do: {:error, :externally_managed}, else: :ok)

  @doc "Unqualified deployment integrations cannot be enabled by a managed customer."
  @spec deployment_control() :: :ok | {:error, :managed_operation}
  def deployment_control, do: if(managed?(), do: {:error, :managed_operation}, else: :ok)

  @doc "Only external management changes ownership. Local roles and further restrictions remain local."
  @spec user_change(user :: map(), attrs :: map()) :: :ok | {:error, :externally_managed}
  def user_change(user, attrs) do
    role = cast_field(attrs, :role, user.role)
    status = cast_field(attrs, :status, user.status)
    ownership_change = role != user.role and "owner" in [role, user.role]
    unbound = user.identity_source != "external"
    revival = status == "active" and not Ixway.ManagedAuthority.user?(user.id)

    if managed?() and (ownership_change or unbound or revival),
      do: {:error, :externally_managed},
      else: :ok
  end

  defp cast_field(attrs, field, fallback) do
    value = Map.get(attrs, field, Map.get(attrs, Atom.to_string(field), fallback))

    case Ecto.Type.cast(:string, value) do
      {:ok, cast} -> cast
      :error -> value
    end
  end

  @doc "Deployment credentials must use the reserved deployment. namespace or live outside this store."
  @spec secret_write(name :: term(), purpose :: term(), previous_purpose :: term()) ::
          :ok | {:error, :managed_secret}
  def secret_write(name, purpose, previous_purpose) do
    customer =
      is_binary(name) and not String.starts_with?(name, "deployment.") and
        purpose == "provider" and previous_purpose in [nil, "provider"]

    if managed?() and not customer, do: {:error, :managed_secret}, else: :ok
  end
end
