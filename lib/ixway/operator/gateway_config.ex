defmodule Ixway.Operator.GatewayConfig do
  alias Ixway.Capabilities.PerformanceManifest
  alias Ixway.Gateway.{Subscription, SubscriptionPool}

  @moduledoc """
  Atomic, database-overridable gateway topology.

  The persisted representation is JSON-safe and uses strings for enum values,
  dates, decimals, and credential references. It is converted back to the
  existing gateway config contract only after the whole document validates.
  This keeps the request path on the published in-memory registry and prevents a
  sequence of partially valid backend/alias edits from becoming observable.
  """

  alias Ixway.Gateway.{
    Backend,
    Baseline,
    Dispatch,
    FleetConfig,
    FleetDepth,
    InFlight,
    Intent,
    ModelAlias,
    ModelCatalog,
    Policy,
    Registry
  }

  alias Ixway.LocalInference.Control
  alias Ixway.Operator.{ModelCard, Settings}

  @keys [
    :backends,
    :subscription_owners,
    :aliases,
    :intents,
    :catalog_defaults,
    :declared_capabilities,
    :model_cards,
    :intent_mappings,
    :policies,
    :default_policy,
    :holdout,
    :baseline
  ]

  @dialects [:anthropic, :openai_chat, :responses]
  @engines [:cloud, :ollama, :vllm, :sglang, :llamacpp, :trt_llm, :local, :bedrock, :vertex]
  @capabilities [:tools, :vision, :thinking, :audio, :completion]
  @classes [:light, :standard, :frontier]
  @policy_sources [:baseline, :oss_default, :sidecar, :holdout]
  @routing_modes [:shadow, :enforce]
  @requested_tiers [:floor, :hint]
  @fallback_triggers %{"safety" => :safety, "capacity" => :capacity}
  @strategy_call_modes %{
    "advisory" => :advisory,
    "blocking" => :blocking,
    "deferred" => :deferred,
    "inline" => :inline,
    "off" => :off
  }
  @strategy_pickers %{"capable_first" => :capable_first, "efficient_first" => :efficient_first}

  # Every field an intent object may state. Unknown keys are refused the way
  # `to_runtime!/1` refuses unknown top-level ones: silently dropping
  # `"mode": "enforce"` leaves an operator reading a document that says the
  # strategy is enforcing while the gateway shadows it.
  #
  # ADR-0090 decision 5: this list and `Ixway.Gateway.Intent`'s struct are the
  # same set, and `Ixway.Operator.GatewayConfigTest` says so — a field that
  # exists on the struct and not here is an operator lever only a redeploy can
  # pull, which is exactly what `requested_tier` was between ADR-0088 and this.
  @intent_fields ~w(name display_name capability latency residency max_cost_per_mtok
                    targets fallbacks strategy mode pin requested_tier placement local_first subscription_pool)

  @type catalogue_warning :: %{
          required(:code) => String.t(),
          required(:message) => String.t(),
          optional(:affected_backends) => [
            %{required(:id) => String.t(), required(:wildcard_models) => [String.t()]}
          ],
          optional(:ingress_dialect) => String.t()
        }

  @typedoc "The discoverable model count and warnings for a gateway configuration."
  @type catalogue_status :: %{
          discoverable_model_count: non_neg_integer(),
          warnings: [catalogue_warning()]
        }

  @doc """
  Every field an intent object in the stored topology may state.

  ADR-0090 decision 5: the set is `Ixway.Gateway.Intent`'s struct fields, and
  a test holds the two together so the next field cannot ship on one and not
  the other.
  """
  @spec intent_fields() :: [String.t()]
  def intent_fields, do: @intent_fields

  @doc "Every top-level field a topology document may state."
  @spec top_level_fields() :: [String.t()]
  def top_level_fields, do: Enum.map(@keys, &Atom.to_string/1)

  @doc "The effective topology as the existing runtime keyword contract."
  @spec current() :: keyword()
  def current, do: current_with_metadata().config

  @doc """
  The effective topology plus its layer and a stable content revision.

  This resolves from the boot-warmed settings ETS table only. It never starts
  the application or reaches Postgres, so offline tools may use it without
  becoming a second Oban node.
  """
  @spec current_with_metadata() :: %{
          config: keyword(),
          source: :store | :config,
          revision: String.t()
        }
  def current_with_metadata do
    {config, source} =
      case Settings.resolve("gateway.topology") do
        {:ok, %{source: :store, value: value}} when value != %{} -> {to_runtime!(value), :store}
        _config_owned -> {configured(), :config}
      end

    %{config: config, source: source, revision: revision(config)}
  end

  @doc "The effective topology in the JSON-safe shape accepted by the UI/API."
  @spec editable() :: map()
  def editable, do: current() |> Map.new() |> encode()

  @doc "Validates and canonicalizes one persisted topology document."
  @spec validate(map()) :: {:ok, map()} | {:error, String.t()}
  def validate(value) when is_map(value) do
    case preview(value) do
      {:ok, %{topology: topology}} -> {:ok, topology}
      {:error, _reason} = error -> error
    end
  end

  def validate(_value), do: {:error, "gateway topology must be a JSON object"}

  @doc "Validates a proposed topology and returns its effective catalogue projection status."
  @spec preview(map()) ::
          {:ok, %{runtime: keyword(), topology: map(), catalogue: catalogue_status()}}
          | {:error, String.t()}
  def preview(value) when is_map(value) do
    runtime = to_runtime!(value)
    validate_runtime!(runtime)
    entries = ModelCatalog.entries(runtime)

    {:ok,
     %{
       runtime: runtime,
       topology: runtime |> Map.new() |> encode(),
       catalogue:
         catalogue_status(
           Enum.map(Keyword.fetch!(runtime, :backends), &Backend.from_config!/1),
           Keyword.fetch!(runtime, :catalog_defaults),
           entries,
           ModelCatalog.models_by_backend(runtime)
         )
     }}
  rescue
    exception in [ArgumentError, KeyError] -> {:error, Exception.message(exception)}
  end

  def preview(_value), do: {:error, "gateway topology must be a JSON object"}

  @doc "The catalogue count and warnings for the topology currently served from ETS."
  @spec catalogue_status() :: catalogue_status()
  def catalogue_status do
    status =
      catalogue_status(
        Registry.backends(),
        Registry.catalog_defaults(),
        ModelCatalog.entries(),
        ModelCatalog.models_by_backend()
      )

    %{status | warnings: rejected_warning(Registry.rejected_backends()) ++ status.warnings}
  end

  @doc "Catalogue projection for a supplied runtime topology, without publishing shared state."
  @spec catalogue_status(keyword()) :: catalogue_status()
  def catalogue_status(config) do
    catalogue_status(
      config |> Keyword.get(:backends, []) |> Enum.map(&Backend.from_config!/1),
      Keyword.get(config, :catalog_defaults, %{}),
      ModelCatalog.entries(config),
      ModelCatalog.models_by_backend(config)
    )
  end

  # A backend the running node refused to build. `Settings.put/4` rejects an
  # invalid proposal, so this only fills when a topology that was valid when
  # written stops being so — which is exactly when an operator needs telling.
  defp rejected_warning([]), do: []

  defp rejected_warning(rejected) do
    [
      %{
        code: "backend_not_loaded",
        message:
          "These backends are in the stored topology but could not be built, so nothing " <>
            "routes to them and they publish nothing. The rest of the gateway is serving " <>
            "normally. First reason: " <> (rejected |> hd() |> Map.fetch!(:reason)),
        affected_backends: Enum.map(rejected, &%{id: &1.id, wildcard_models: []})
      }
    ]
  end

  @doc "Converts the persisted representation to the existing gateway config contract."
  @spec to_runtime!(map()) :: keyword()
  def to_runtime!(document) when is_map(document) do
    unknown = Map.keys(document) -- Enum.map(@keys, &Atom.to_string/1)

    if unknown != [] do
      raise ArgumentError, "unknown gateway topology fields: #{Enum.join(unknown, ", ")}"
    end

    [
      backends: document |> list("backends") |> Enum.map(&backend!/1),
      subscription_owners:
        SubscriptionPool.owners!(Map.get(document, "subscription_owners", %{})),
      aliases: document |> list("aliases") |> Enum.map(&model_alias!/1),
      intents: document |> list("intents") |> Enum.map(&intent!/1),
      catalog_defaults: catalog_defaults!(Map.get(document, "catalog_defaults", %{})),
      declared_capabilities:
        document |> list("declared_capabilities") |> Enum.map(&descriptor!/1),
      model_cards: model_cards!(document),
      intent_mappings: document |> list("intent_mappings") |> Enum.map(&mapping!/1),
      policies: document |> list("policies") |> Enum.map(&policy!/1),
      default_policy: nullable_string(Map.get(document, "default_policy")),
      holdout: holdout!(Map.get(document, "holdout")),
      baseline: baseline!(Map.get(document, "baseline"))
    ]
  end

  @doc "The deployment-provided topology before database overrides."
  @spec configured() :: keyword()
  def configured do
    config = Application.get_env(:ixway, Ixway.Gateway, [])
    Keyword.take(config, @keys)
  end

  @doc """
  `configured/0` in the JSON-safe document shape, without validating it:
  what a managed installation's host declared in boot configuration
  (`Ixway.ManagedPolicy.Gateway.baseline/1`).
  """
  @spec configured_document() :: map()
  def configured_document, do: configured() |> Map.new() |> encode()

  defp validate_runtime!(config) do
    backends = Keyword.fetch!(config, :backends)
    aliases = Keyword.fetch!(config, :aliases)
    intents = Keyword.fetch!(config, :intents)

    ensure_unique!(backends, :id, "backend")
    ensure_unique!(aliases, :name, "alias")
    ensure_unique!(intents, :name, "intent")

    parsed_backends = Enum.map(backends, &Backend.from_config!/1)

    FleetConfig.validate_groups!(
      parsed_backends,
      Settings.value!("routing.dispatch")
    )

    validate_resource_transitions!(parsed_backends)
    backend_ids = MapSet.new(parsed_backends, & &1.id)
    parsed_aliases = Enum.map(aliases, &ModelAlias.from_config!/1)
    parsed_intents = Enum.map(intents, &Intent.from_config!/1)

    validate_route_targets!(parsed_aliases ++ parsed_intents, backend_ids)
    SubscriptionPool.validate_members!(parsed_intents, parsed_backends)

    SubscriptionPool.validate_owners!(
      Keyword.get(config, :subscription_owners, %{}),
      parsed_backends
    )

    route_counts =
      Enum.frequencies(Enum.map(parsed_aliases, & &1.name) ++ Enum.map(parsed_intents, & &1.name))

    Registry.validate_catalog_defaults!(Keyword.fetch!(config, :catalog_defaults), route_counts)
    Policy.validate!(config)
    config |> Keyword.get(:baseline) |> Baseline.from_config!() |> validate_baseline!(backend_ids)

    intent_names = MapSet.new(parsed_intents, & &1.name)
    mappings = Keyword.fetch!(config, :intent_mappings)
    ensure_unique!(mappings, :id, "intent mapping")

    validate_mappings!(mappings, intent_names)

    :ok
  end

  # A baseline priced at a provider must name one that exists, or every
  # request records an unpriced baseline and nobody is told why.
  defp validate_baseline!(%Baseline{backend: backend}, backend_ids)
       when is_binary(backend) do
    unless MapSet.member?(backend_ids, backend) do
      raise ArgumentError, "baseline backend #{inspect(backend)} is not a configured backend"
    end

    :ok
  end

  defp validate_baseline!(_baseline, _backend_ids), do: :ok

  # Identity changes move admission into another domain. Keep the old domain
  # drained while outstanding leases still belong to it. This is a local and
  # fresh-peer preflight; coordinated rollout remains an operator requirement.
  @doc false
  @spec validate_resource_transitions!([Backend.t()]) :: :ok
  def validate_resource_transitions!(proposed) do
    Registry.backends()
    |> Enum.filter(&(&1.resource_authority == :qualified_v1))
    |> Enum.each(&validate_protected_transition!(&1, proposed))

    Enum.each(proposed, &validate_resource_transition/1)
    :ok
  end

  defp validate_protected_transition!(previous, proposed) do
    next = Enum.find(proposed, &(&1.id == previous.id))

    fields =
      ~w(resource_authority resource_group base_url api_prefix dialect provider transport_provider models)a

    changed = is_nil(next) or Map.take(previous, fields) != Map.take(next, fields)

    if changed and not Control.resource_retired?(Backend.capacity_key(previous)),
      do:
        raise(
          ArgumentError,
          "retire qualified resource authority with owner fencing evidence before changing its serving membership"
        )
  end

  defp validate_resource_transition(backend) do
    case Registry.backend(backend.id) do
      {:ok, previous} ->
        if Backend.capacity_key(previous) != Backend.capacity_key(backend),
          do: require_resource_drain!(previous, backend)

      :error ->
        :ok
    end
  end

  defp require_resource_drain!(previous, backend) do
    old_key = Backend.capacity_key(previous)
    members = Registry.resource_members(old_key)

    drained = is_list(members) and Enum.all?(members, &resource_member_drained?/1)

    if not drained or Map.get(backend, :lifecycle, :ready) == :ready or
         Dispatch.snapshot(old_key).active > 0 do
      raise ArgumentError,
            "backend #{backend.id}: drain the resource and finish outstanding work before changing resource_group; resume after publication"
    end
  end

  defp resource_member_drained?(id) do
    case Registry.backend(id) do
      {:ok, member} ->
        Map.get(member, :lifecycle, :ready) != :ready and
          InFlight.depth(id) + FleetDepth.remote_depth(id) == 0

      :error ->
        false
    end
  end

  defp catalogue_status(backends, catalog_defaults, entries, models_by_backend) do
    warnings =
      if backends == [] do
        []
      else
        empty_catalogue_warning(backends, entries) ++
          serves_nothing_warning(backends, models_by_backend) ++
          missing_default_warnings(catalog_defaults)
      end

    %{discoverable_model_count: length(entries), warnings: warnings}
  end

  # Louder than the per-backend warning below and worth keeping separate: a
  # client authenticating against this gateway sees an empty model list.
  defp empty_catalogue_warning(_backends, [_entry | _rest]), do: []

  defp empty_catalogue_warning(backends, []) do
    [
      %{
        code: "empty_model_catalogue",
        message:
          "No discoverable models will be published by /v1/models. " <>
            "Add explicit model IDs, or omit a backend's `models` so it follows its " <>
            "provider's bundled catalogue.",
        affected_backends:
          backends
          |> Enum.map(&%{id: Backend.id(&1), wildcard_models: []})
          |> Enum.sort_by(& &1.id)
      }
    ]
  end

  # Under ADR-0111 a backend's routable set and its discoverable set are the
  # same set, so there is one thing left to warn about: a backend that serves
  # nothing. That happens when it declares no model ids and its provider has
  # no llm_db catalogue to follow — `openai_codex` and `ollama` among them.
  # It is reachable by no request and publishes nothing.
  defp serves_nothing_warning(backends, models_by_backend) do
    published = invert_models_by_backend(models_by_backend)

    affected =
      backends
      |> Enum.filter(&(Map.get(published, Backend.id(&1), []) == []))
      |> Enum.map(&%{id: Backend.id(&1), wildcard_models: []})
      |> Enum.sort_by(& &1.id)

    if affected == [] do
      []
    else
      [
        %{
          code: "backend_serves_no_models",
          message:
            "These backends serve no models, so nothing routes to them and they publish " <>
              "nothing to /v1/models. A backend with no `models` follows its provider's " <>
              "bundled catalogue; a provider that catalogue does not carry (openai_codex " <>
              "and ollama among them) has nothing to follow, so state the model IDs.",
          affected_backends: affected
        }
      ]
    end
  end

  defp invert_models_by_backend(models_by_backend) do
    for {model, backend_ids} <- models_by_backend, id <- backend_ids, reduce: %{} do
      acc -> Map.update(acc, id, [model], &[model | &1])
    end
  end

  defp missing_default_warnings(catalog_defaults) do
    for dialect <- ModelCatalog.ingress_dialects(),
        atom_dialect = String.to_existing_atom(dialect),
        not Map.has_key?(catalog_defaults, atom_dialect) do
      %{
        code: "missing_catalog_default",
        message:
          "No catalogue default is configured for enabled #{dialect} ingress. " <>
            "Set catalog_defaults.#{dialect} to a concrete alias or intent so clients have a safe implicit default.",
        ingress_dialect: dialect
      }
    end
  end

  defp validate_route_targets!(routes, backend_ids) do
    Enum.each(routes, fn route ->
      Enum.each(route.targets, &validate_route_target!(&1, route.name, backend_ids))
    end)
  end

  defp validate_route_target!(target, route_name, backend_ids) do
    unless MapSet.member?(backend_ids, target.backend) do
      raise ArgumentError,
            "#{route_name} targets undeclared backend #{inspect(target.backend)}"
    end
  end

  defp validate_mappings!(mappings, intent_names) do
    Enum.each(mappings, fn mapping ->
      unless MapSet.member?(intent_names, mapping.intent) do
        raise ArgumentError,
              "intent mapping #{inspect(mapping.id)} names undeclared intent #{inspect(mapping.intent)}"
      end
    end)
  end

  @doc """
  Decodes one backend object from a topology document into the shape
  `Ixway.Gateway.Backend.from_config!/1` takes.

  Public for `mix ixway.models.expand`, which has to build a backend from a
  document whose `models` the loader would refuse, in order to rewrite it.
  """
  @spec runtime_backend!(map()) :: map()
  def runtime_backend!(value), do: backend!(value)

  defp backend!(value) do
    value = object!(value, "backend")

    %{
      id: required_string!(value, "id"),
      label: nullable_string(value["label"]),
      codex_account_id: nullable_string(value["codex_account_id"]),
      subscription: Subscription.validate!(value["subscription"]),
      provider: optional_atom!(value["provider"], Backend.logical_providers(), "provider"),
      transport_provider:
        optional_atom!(value["transport_provider"], ReqLLM.Providers.list(), "transport_provider"),
      dialect: optional_atom!(value["dialect"], @dialects, "dialect"),
      base_url: nullable_string(value["base_url"]),
      engine: optional_atom!(Map.get(value, "engine", "cloud"), @engines, "engine") || :cloud,
      location: optional_atom!(value["location"], [:local, :cloud, :unknown], "location"),
      resource_group: nullable_string(value["resource_group"]),
      resource_authority:
        optional_atom!(value["resource_authority"], [:qualified_v1], "resource_authority"),
      replica_group: nullable_string(value["replica_group"]),
      deployment_revision: nullable_string(value["deployment_revision"]),
      lifecycle:
        optional_atom!(
          Map.get(value, "lifecycle", "ready"),
          [:ready, :draining, :disabled],
          "lifecycle"
        ) || :ready,
      telemetry: value["telemetry"],
      model_profiles: Map.get(value, "model_profiles", %{}),
      model_settings: model_settings!(Map.get(value, "model_settings", %{})),
      auth: auth!(Map.get(value, "auth", "none")),
      provider_options: provider_options!(Map.get(value, "provider_options", %{})),
      credentials: value |> list("credentials") |> Enum.map(&credential!/1),
      models: string_list!(Map.get(value, "models", []), "models"),
      supports_count_tokens: boolean!(Map.get(value, "supports_count_tokens", false)),
      max_parallel: nullable_positive_integer!(value["max_parallel"], "max_parallel"),
      receive_timeout_ms:
        nullable_positive_integer!(value["receive_timeout_ms"], "receive_timeout_ms"),
      upstream_path: nullable_string(value["upstream_path"]),
      # Validated and normalized with the rest of the address when the
      # backend is built (`Ixway.Gateway.Backend`); `/` means no prefix.
      api_prefix: nullable_string(value["api_prefix"]),
      trace_context:
        optional_atom!(
          Map.get(value, "trace_context", "strip"),
          [:strip, :preserve],
          "trace_context"
        ) ||
          :strip,
      # Checked by `Ixway.Gateway.Forwarding.normalize!/3` when the backend
      # is built; absent keeps the installation's default.
      forwarding: value["forwarding"],
      priority: non_negative_integer!(Map.get(value, "priority", 100), "priority"),
      cost_model: atom_key_map(value["cost_model"])
    }
  end

  # ADR-0272. `Backend` holds the shape; this only names the stored keys.
  defp model_settings!(value) when is_map(value) do
    Map.new(value, fn {model, setting} ->
      setting = object!(setting, "model setting")

      known_fields!(
        setting,
        ~w(max_in_flight reasoning_effort thinking thinking_budget),
        "model setting"
      )

      {model,
       for({key, raw} <- setting, not is_nil(raw), into: %{}, do: setting_value!(key, raw))}
    end)
  end

  defp model_settings!(_value), do: raise(ArgumentError, "model_settings must be an object")

  defp setting_value!("thinking", raw),
    do: {:thinking, optional_atom!(raw, [:enabled, :disabled], "thinking")}

  defp setting_value!(key, raw), do: {String.to_existing_atom(key), raw}

  defp credential!(value) do
    value = object!(value, "credential")

    %{
      id: required_string!(value, "id"),
      enabled: boolean!(Map.get(value, "enabled", true)),
      weight: positive_integer!(Map.get(value, "weight", 1), "weight"),
      # Omitted is every model the backend serves, as `Backend` documents it.
      # A `"*"` default here was refused by `Backend` as a model pattern, so a
      # hand-written credential without `models` could not load.
      models: string_list!(Map.get(value, "models", []), "credential models"),
      auth: auth!(Map.get(value, "auth", "none"))
    }
  end

  defp auth!("none"), do: :none
  defp auth!("provider"), do: :provider
  defp auth!("client_passthrough"), do: :client_passthrough

  defp auth!(%{"type" => type, "env" => env})
       when type in ["api_key", "bearer", "google_api_key", "azure_api_key", "elevenlabs_api_key"] do
    {String.to_existing_atom(type), {:env, required_string!(%{"env" => env}, "env")}}
  end

  defp auth!(%{"type" => type, "secret" => secret})
       when type in ["api_key", "bearer", "google_api_key", "azure_api_key", "elevenlabs_api_key"] do
    {String.to_existing_atom(type), {:secret, required_string!(%{"secret" => secret}, "secret")}}
  end

  defp auth!(_value) do
    raise ArgumentError,
          "auth must be none, provider, client_passthrough, or a supported authentication scheme with an env or secret reference"
  end

  defp model_alias!(value) do
    value = object!(value, "alias")

    %{
      name: required_string!(value, "name"),
      display_name: nullable_string(value["display_name"]),
      effort: optional_atom!(value["effort"], [:low, :medium, :high], "effort"),
      latency: latency!(value["latency"]),
      residency:
        optional_atom!(Map.get(value, "residency", "any"), [:any, :local_only], "residency") ||
          :any,
      targets: targets!(Map.get(value, "targets", []))
    }
  end

  @doc """
  Decodes one intent object from a topology document into the shape
  `Ixway.Gateway.Intent.from_config!/2` takes. Public for a project's built
  profiles (`Ixway.Execution.ProjectProfiles`), which are stored in that
  same document shape outside the topology.
  """
  @spec runtime_intent!(map()) :: map()
  def runtime_intent!(value), do: intent!(value)

  defp intent!(value) do
    value = object!(value, "intent")
    known_fields!(value, @intent_fields, "intent")

    %{
      name: required_string!(value, "name"),
      display_name: nullable_string(value["display_name"]),
      subscription_pool: SubscriptionPool.metadata!(value["subscription_pool"]),
      capability: optional_atom!(value["capability"], @classes, "capability"),
      latency: latency!(value["latency"]),
      residency:
        optional_atom!(Map.get(value, "residency", "any"), [:any, :local_only], "residency") ||
          :any,
      max_cost_per_mtok: nullable_decimal!(value["max_cost_per_mtok"]),
      targets: targets!(Map.get(value, "targets", [])),
      fallbacks: fallbacks!(Map.get(value, "fallbacks", %{})),
      # ADR-0081's three: without them a store-managed deployment can persist
      # `"mode": "enforce"` or `"pin": false` and have the gateway keep
      # shadowing and keep pinning, with nothing anywhere saying otherwise.
      strategy: strategy!(value["strategy"]),
      mode:
        optional_atom!(Map.get(value, "mode", "shadow"), @routing_modes, "intent mode") ||
          :shadow,
      pin: boolean!(Map.get(value, "pin", true)),
      placement:
        optional_atom!(Map.get(value, "placement", "off"), [:off, :shadow, :enforce], "placement") ||
          :off,
      local_first: boolean!(Map.get(value, "local_first", false)),
      # ADR-0090 decision 5. `:floor` is the default, so a document that says
      # nothing keeps ADR-0083's behaviour exactly.
      requested_tier:
        optional_atom!(
          Map.get(value, "requested_tier", "floor"),
          @requested_tiers,
          "requested_tier"
        ) || :floor
    }
    # The file's rule, not a copy of it: ADR-0088 decision 2 refuses
    # `:hint` outside `mode: :enforce`, and a document that could save what
    # the file refuses is a lever whose two halves disagree.
    |> Intent.validate_requested_tier!()
    |> Intent.validate_cache_shadow_mode!()
    |> Intent.validate_placement!()
  end

  # `{module, opts}` (ADR-0081 decision 1), from the object `encode/1` writes.
  # Fail-closed at load, exactly as `Ixway.Gateway.Intent.from_config!/1` is:
  # a module that is not loaded or does not export `rank/3` cannot rank, and
  # discovering that on a request would be a fallback recorded on every one of
  # them rather than a configuration error anyone reads.
  defp strategy!(nil), do: nil

  defp strategy!(%{"module" => module} = value) when is_binary(module) do
    known_fields!(value, ~w(module opts), "strategy")
    {strategy_module!(module), strategy_opts!(Map.get(value, "opts", %{}))}
  end

  defp strategy!(_value) do
    raise ArgumentError, "strategy must be an object with a module and optional opts"
  end

  defp strategy_module!(name) do
    module = existing_module!(name)

    if Code.ensure_loaded?(module) and function_exported?(module, :rank, 3) do
      module
    else
      raise ArgumentError, "strategy #{inspect(name)} does not export rank/3"
    end
  end

  # `String.to_existing_atom/1` and nothing else: a persisted document is
  # operator input, and a module name that creates an atom is a leak whatever
  # the module then turns out to be.
  defp existing_module!(name) do
    qualified = if String.starts_with?(name, "Elixir."), do: name, else: "Elixir." <> name
    String.to_existing_atom(qualified)
  rescue
    ArgumentError ->
      reraise ArgumentError, [message: "unknown strategy module #{inspect(name)}"], __STACKTRACE__
  end

  defp strategy_opts!(opts) when is_map(opts) do
    Enum.map(opts, fn {key, value} ->
      {existing_atom!(key, "strategy option"), strategy_opt_value!(key, value)}
    end)
  end

  defp strategy_opts!(_opts), do: raise(ArgumentError, "strategy opts must be an object")

  # Persisted strategy enums are strings. Decode only a closed vocabulary for
  # the option that owns it; `String.to_atom/1` here would turn an operator's
  # topology document into a permanent VM allocation. Other values (model
  # IDs, paths, route IDs) remain strings even when they happen to look like
  # a capability class.
  defp strategy_opt_value!(_key, value) when is_number(value) or is_boolean(value), do: value

  defp strategy_opt_value!("call", value) when is_binary(value),
    do: Map.get(@strategy_call_modes, value, value)

  defp strategy_opt_value!("picker", value) when is_binary(value),
    do: Map.get(@strategy_pickers, value, value)

  defp strategy_opt_value!(key, value) when key in ["capable", "efficient"] and is_binary(value),
    do: Enum.find(@classes, value, &(Atom.to_string(&1) == value)) || value

  defp strategy_opt_value!("client", value) when is_binary(value), do: existing_module!(value)

  defp strategy_opt_value!("tasks", value), do: tasks!(value)

  defp strategy_opt_value!(_key, value) when is_binary(value), do: value

  defp strategy_opt_value!(key, value) do
    raise ArgumentError,
          "strategy option #{inspect(key)} must be a number, boolean, or string, " <>
            "got #{inspect(value)}"
  end

  # `Ixway.Gateway.Routing.TaskIntent`'s lanes: the one nested strategy
  # option. Its shape is decoded here, field by field from a closed set, so
  # no key becomes an atom and an unknown field is refused rather than
  # dropped; names and definitions stay strings. Sizes are bounded before
  # anything is walked. What the values mean — the name grammar, reserved
  # names, a lane's targets being the profile's — is the strategy's own
  # check, at intent load.
  @max_tasks 16
  @max_lane 32

  defp tasks!(tasks) when is_list(tasks) and length(tasks) <= @max_tasks,
    do: Enum.map(tasks, &task!/1)

  defp tasks!(_tasks),
    do:
      raise(ArgumentError, "strategy option tasks must be a list of at most #{@max_tasks} tasks")

  defp task!(task) when is_map(task) do
    known_fields!(task, ~w(name definition targets), "task")

    decoded = %{name: task["name"], targets: lane!(task["targets"])}

    case Map.fetch(task, "definition") do
      {:ok, definition} -> Map.put(decoded, :definition, definition)
      :error -> decoded
    end
  end

  defp task!(_task), do: raise(ArgumentError, "each task must be an object")

  defp lane!(targets) when is_list(targets) and length(targets) <= @max_lane do
    Enum.each(
      targets,
      &known_fields!(object!(&1, "task target"), ~w(backend model), "task target")
    )

    targets!(targets)
  end

  defp lane!(_targets),
    do: raise(ArgumentError, "a task's targets must be a list of at most #{@max_lane} models")

  defp known_fields!(value, allowed, label) do
    case Map.keys(value) -- allowed do
      [] -> :ok
      unknown -> raise ArgumentError, "unknown #{label} fields: #{Enum.join(unknown, ", ")}"
    end
  end

  defp targets!(targets) when is_list(targets) do
    Enum.map(targets, fn value ->
      value = object!(value, "target")
      %{backend: required_string!(value, "backend"), model: required_string!(value, "model")}
    end)
  end

  defp targets!(_value), do: raise(ArgumentError, "targets must be a list")

  defp fallbacks!(value) do
    value = object!(value, "fallbacks")
    known_fields!(value, ~w(safety capacity), "fallbacks")

    Map.new(value, fn {trigger, target} ->
      [target] = targets!([target])
      {Map.fetch!(@fallback_triggers, trigger), target}
    end)
  end

  defp policy!(value) do
    value = object!(value, "policy")

    %{
      id: required_string!(value, "id"),
      source: optional_atom!(value["source"], @policy_sources, "policy source"),
      exclude_engines:
        Enum.map(
          Map.get(value, "exclude_engines", []),
          &optional_atom!(&1, @engines, "excluded engine")
        ),
      shape: optional_boolean!(value["shape"]),
      cache_discipline: optional_boolean!(value["cache_discipline"]),
      measured_routing: optional_boolean!(value["measured_routing"])
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp descriptor!(value) do
    value = object!(value, "capability descriptor")

    descriptor = %{
      backend: required_string!(value, "backend"),
      model: required_string!(value, "model"),
      capabilities:
        Enum.map(
          Map.get(value, "capabilities", []),
          &optional_atom!(&1, @capabilities, "capability")
        ),
      class: optional_atom!(value["class"], @classes, "capability class")
    }

    case value["performance_evidence"] do
      nil ->
        descriptor

      evidence ->
        Map.put(
          descriptor,
          :performance_evidence,
          PerformanceManifest.validate_evidence!(evidence)
        )
    end
  end

  defp model_cards!(document) do
    backends = MapSet.new(Enum.map(list(document, "backends"), & &1["id"]))

    cards =
      Enum.map(list(document, "model_cards"), fn value ->
        value = object!(value, "model card entry")
        known_fields!(value, ~w(backend model card), "model card entry")
        backend = required_string!(value, "backend")
        model = required_string!(value, "model")

        unless MapSet.member?(backends, backend),
          do: raise(ArgumentError, "model card must name an existing backend")

        if String.contains?(model, "*") or not Map.has_key?(value, "card"),
          do: raise(ArgumentError, "model card requires an exact model and a card field")

        %{backend: backend, model: model, card: model_card!(value["card"])}
      end)

    if length(Enum.uniq_by(cards, &{&1.backend, &1.model})) != length(cards),
      do: raise(ArgumentError, "model cards must have unique backend/model pairs")

    cards
  end

  defp model_card!(nil), do: nil
  defp model_card!(value), do: ModelCard.validate!(value)

  defp mapping!(value) do
    value = object!(value, "intent mapping")

    %{
      id: required_string!(value, "id"),
      pattern: required_string!(value, "pattern"),
      intent: required_string!(value, "intent")
    }
  end

  defp catalog_defaults!(value) when is_map(value) do
    Map.new(value, fn {dialect, model} ->
      {optional_atom!(dialect, @dialects, "catalog default dialect"),
       required_string!(%{"model" => model}, "model")}
    end)
  end

  defp catalog_defaults!(_value), do: raise(ArgumentError, "catalog_defaults must be an object")

  defp holdout!(nil), do: nil

  defp holdout!(value) do
    value = object!(value, "holdout")
    fraction = value["fraction"]

    unless is_number(fraction) and fraction >= 0 and fraction <= 1 do
      raise ArgumentError, "holdout fraction must be between 0 and 1"
    end

    %{fraction: fraction * 1.0, policy: required_string!(value, "policy")}
  end

  defp baseline!(nil), do: nil

  defp baseline!(value) do
    value = object!(value, "baseline")

    %{
      model: required_string!(value, "model"),
      basis: baseline_basis!(value["basis"]),
      backend: nullable_string(value["backend"]),
      effective_from: datetime!(value["effective_from"], "effective_from"),
      effective_to: datetime!(value["effective_to"], "effective_to"),
      ref: nullable_string(value["ref"]),
      monthly_cap_usd: nullable_decimal!(value["monthly_cap_usd"]),
      monthly_cap_tokens:
        nullable_positive_integer!(value["monthly_cap_tokens"], "monthly_cap_tokens")
    }
  end

  # Requested is the default (ADR-0270): a document from before it, with no
  # basis, prices each request at the model it asked for.
  defp baseline_basis!(value) when value in [nil, "requested"], do: :requested
  defp baseline_basis!("declared"), do: :declared

  defp baseline_basis!(_value),
    do: raise(ArgumentError, "baseline basis must be \"requested\" or \"declared\"")

  defp provider_options!(value) when is_map(value) do
    value
    |> Enum.map(fn {key, nested} ->
      {existing_atom!(key, "provider option"), option_value!(nested)}
    end)
  end

  defp provider_options!([]), do: []
  defp provider_options!(_value), do: raise(ArgumentError, "provider_options must be an object")

  defp option_value!(%{"$env" => env}), do: {:env, required_string!(%{"env" => env}, "env")}

  defp option_value!(value) when is_map(value) do
    Map.new(value, fn {key, nested} ->
      {existing_atom!(key, "provider option"), option_value!(nested)}
    end)
  end

  defp option_value!(value) when is_list(value), do: Enum.map(value, &option_value!/1)
  defp option_value!(value), do: value

  defp atom_key_map(nil), do: nil

  defp atom_key_map(value) when is_map(value) do
    Map.new(value, fn {key, nested} -> {existing_atom!(key, "map key"), nested} end)
  end

  defp atom_key_map(_value), do: raise(ArgumentError, "cost_model must be an object")

  defp encode(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp encode(%Decimal{} = value), do: Decimal.to_string(value, :normal)

  defp encode(value) when is_map(value) do
    Map.new(value, fn {key, nested} -> {encode_key(key), encode(nested)} end)
  end

  defp encode([]), do: []

  defp encode(value) when is_list(value) do
    if Keyword.keyword?(value),
      do: value |> Map.new() |> encode(),
      else: Enum.map(value, &encode/1)
  end

  defp encode({kind, {:env, env}})
       when kind in [:api_key, :bearer, :google_api_key, :azure_api_key, :elevenlabs_api_key],
       do: %{"type" => to_string(kind), "env" => env}

  defp encode({kind, {:secret, secret}})
       when kind in [:api_key, :bearer, :google_api_key, :azure_api_key, :elevenlabs_api_key],
       do: %{"type" => to_string(kind), "secret" => secret}

  defp encode({kind, literal})
       when kind in [:api_key, :bearer, :google_api_key, :azure_api_key, :elevenlabs_api_key] and
              is_binary(literal),
       do: %{"type" => to_string(kind), "configured" => "hidden; replace with a secret reference"}

  # An intent's strategy, `{module, opts}` (ADR-0081 decision 1). A tuple is
  # not JSON and `/settings` renders this whole document through
  # `Jason.encode!/1`, so an intent that declared a strategy in application
  # config used to take the settings page down with a `Protocol.UndefinedError`
  # rather than show the operator what was configured. Read back by
  # `strategy!/1`.
  defp encode({module, opts}) when is_atom(module) and is_list(opts) do
    %{"module" => module_name(module), "opts" => opts |> Map.new() |> encode()}
  end

  defp encode({:env, env}), do: %{"$env" => env}
  defp encode(value) when value in [nil, true, false], do: value
  defp encode(value) when is_atom(value), do: Atom.to_string(value)
  defp encode(value), do: value

  defp encode_key(key) when is_atom(key), do: Atom.to_string(key)
  defp encode_key(key), do: key

  # The name an operator writes, not the VM's: `strategy!/1` puts the prefix
  # back before it resolves the atom.
  defp module_name(module),
    do: module |> Atom.to_string() |> String.replace_prefix("Elixir.", "")

  defp revision(config) do
    config
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp object!(value, _label) when is_map(value), do: value
  defp object!(_value, label), do: raise(ArgumentError, "#{label} must be an object")

  defp list(document, key) do
    case Map.get(document, key, []) do
      value when is_list(value) -> value
      _other -> raise ArgumentError, "#{key} must be a list"
    end
  end

  defp required_string!(map, key) do
    case map[key] do
      value when is_binary(value) and value != "" -> value
      _other -> raise ArgumentError, "#{key} must be a non-empty string"
    end
  end

  defp nullable_string(value) when value in [nil, ""], do: nil
  defp nullable_string(value) when is_binary(value), do: value
  defp nullable_string(_value), do: raise(ArgumentError, "expected a string or null")

  defp optional_atom!(value, _allowed, _label) when value in [nil, ""], do: nil

  defp optional_atom!(value, allowed, label) when is_binary(value) do
    Enum.find(allowed, &(Atom.to_string(&1) == value)) ||
      raise ArgumentError, "unknown #{label} #{inspect(value)}"
  end

  defp optional_atom!(_value, _allowed, label),
    do: raise(ArgumentError, "#{label} must be a string or null")

  defp existing_atom!(value, label) when is_binary(value) do
    String.to_existing_atom(value)
  rescue
    ArgumentError ->
      reraise ArgumentError, [message: "unknown #{label} #{inspect(value)}"], __STACKTRACE__
  end

  defp boolean!(value) when is_boolean(value), do: value
  defp boolean!(_value), do: raise(ArgumentError, "expected a boolean")
  defp optional_boolean!(nil), do: nil
  defp optional_boolean!(value), do: boolean!(value)

  defp positive_integer!(value, _label) when is_integer(value) and value > 0, do: value
  defp positive_integer!(_value, label), do: raise(ArgumentError, "#{label} must be positive")

  defp nullable_positive_integer!(nil, _label), do: nil
  defp nullable_positive_integer!(value, label), do: positive_integer!(value, label)

  defp non_negative_integer!(value, _label) when is_integer(value) and value >= 0, do: value

  defp non_negative_integer!(_value, label),
    do: raise(ArgumentError, "#{label} must be a non-negative integer")

  defp string_list!(values, _label)
       when is_list(values) and values != [] and is_binary(hd(values)) do
    if Enum.all?(values, &(is_binary(&1) and &1 != "")),
      do: values,
      else: raise(ArgumentError, "list values must be non-empty strings")
  end

  defp string_list!([], _label), do: []
  defp string_list!(_value, label), do: raise(ArgumentError, "#{label} must be a string list")

  defp latency!(nil), do: nil
  defp latency!(value) when is_integer(value) and value > 0, do: value
  defp latency!(value), do: optional_atom!(value, [:interactive, :batch], "latency")

  defp nullable_decimal!(nil), do: nil

  defp nullable_decimal!(value) do
    case Decimal.cast(value) do
      {:ok, decimal} -> decimal
      :error -> raise ArgumentError, "expected a decimal or null"
    end
  end

  defp datetime!(nil, _field), do: nil

  defp datetime!(value, field) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> datetime
      {:error, _reason} -> raise ArgumentError, "#{field} must be an ISO8601 timestamp"
    end
  end

  defp datetime!(_value, field), do: raise(ArgumentError, "#{field} must be a timestamp or null")

  defp ensure_unique!(entries, key, label) do
    values = Enum.map(entries, &Map.get(&1, key))

    if Enum.uniq(values) != values do
      raise ArgumentError, "#{label} #{key}s must be unique"
    end
  end
end
