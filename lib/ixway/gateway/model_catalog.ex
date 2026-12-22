defmodule Ixway.Gateway.ModelCatalog do
  @moduledoc """
  The authenticated model-discovery projection shared by the gateway and
  operator-facing integration surfaces.

  The projection deliberately keeps three facts separate:

  * `ixway_ingress_dialects` says which request grammar may address an entry;
  * `ixway_model_kind` says whether the entry is an intent, alias, or concrete
    model; and
  * `ixway_capabilities` reports support with provenance instead of collapsing
    `unknown` into `false`.

  Resilience is a possibility, not a promise. A multi-target entry can fail
  over only before the first response byte, and runtime constraints or
  cooldowns may still leave one candidate. The catalogue therefore publishes
  `pre_first_byte_failover_possible`, never a guaranteed target count.

  Effort is published apart from capability because they answer different
  questions. `ixway_capabilities.thinking` says whether a target reasons at
  all; `ixway_reasoning_effort` lists the values a client may actually send as
  `reasoning_effort`. A client cannot derive the second for itself, because it
  does not know which target a route resolves to.

  `ixway_fast_modes` maps faster-service mode names to their wire service tiers.
  It requires agreement across every eligible target, including conditional
  fallbacks; an unknown target removes the mode. This describes model support,
  never an account entitlement or a promise that upstream grants the tier.

  The topology inventory reads the gateway registry, capability ETS, and
  ReqLLM's in-memory llm_db catalogue. Request-scoped discovery also reads
  local credential and Codex account snapshots. It performs no provider
  probes and no database work.

  A managed Codex target is described by the OpenAI row for the same model
  id — llm_db carries no `openai_codex` catalogue and Codex serves OpenAI's
  ids — so its context window, output cap, effort vocabulary and release date
  are the API model's (ADR-0170, through `Backend.catalogue_providers/1`).
  Which ids a Codex account may use stays the account's policy; the row
  describes a model, never an entitlement or a quota.
  """

  alias Ixway.Gateway.{
    Backend,
    Capability,
    CodexAccounts,
    Fallback,
    Intent,
    ModelAlias,
    ProfileAccess,
    Registry,
    SubscriptionPool
  }

  @ingress_dialects ~w(anthropic openai_chat responses)
  # The Gemini wire addresses every chat entry too (ADR-0294), but it always
  # names its model in the path, so it has no catalogue default and is not
  # one of the dialects a default, a harness bundle or a warning is kept for.
  @addressable_dialects @ingress_dialects ++ ["gemini"]
  @capabilities [:tools, :vision, :thinking, :audio, :completion]

  @type entry :: map()

  @doc """
  The ingress dialects a catalogue default, harness bundle or warning is kept
  for. Gemini addresses every chat entry too but is not one of them; see
  `addressable_dialects/0`.
  """
  @spec ingress_dialects() :: [String.t()]
  def ingress_dialects, do: @ingress_dialects

  @doc """
  The request grammars that may address a chat-capable entry: every value
  an entry's `ixway_ingress_dialects` carries, Gemini included.
  """
  @spec addressable_dialects() :: [String.t()]
  def addressable_dialects, do: @addressable_dialects

  @doc "Every intent, routing alias, and concrete model offered by this node."
  @spec entries() :: [entry()]
  def entries, do: live_context() |> project_entries()

  @doc """
  The live catalogue scoped to credentials this request can use. A virtual
  key alone cannot authorize a client-passthrough backend. Managed Codex
  targets additionally require an active account and the key/model policy.
  A key whose project lists its models discovers only those as models and
  aliases (ADR-0269). Operator inventory continues to use `entries/0`.
  """
  @spec entries_for_request(map(), boolean()) :: [entry()]
  def entries_for_request(%{id: key_id} = key, client_credential?)
      when is_boolean(client_credential?) do
    live_context()
    |> restrict_to_credentials(key_id, client_credential?)
    |> restrict_to_personal_pools(key)
    |> restrict_to_envelope(Map.get(key, :allowed_models))
    |> project_entries()
  end

  @doc "Models for a new key's trusted ownership policy, before any managed-account grant."
  @spec entries_for_new_key(dialect :: String.t() | atom(), policy :: map()) :: [entry()]
  def entries_for_new_key(dialect, policy \\ %{})
      when (is_binary(dialect) or is_atom(dialect)) and is_map(policy) do
    dialect = to_string(dialect)

    live_context()
    |> restrict_to_credentials(nil, false)
    |> restrict_to_personal_pools(policy)
    |> restrict_to_envelope(Map.get(policy, :allowed_models))
    |> project_entries()
    |> Enum.filter(&(dialect in &1["ixway_ingress_dialects"]))
  end

  @typedoc """
  Why `entries_for_new_key/1` leaves a backend's models out:

    * `:client_passthrough` — the backend forwards the harness's own
      provider login, so the Ixway key alone cannot use it;
    * `:managed_account` — an imported Codex subscription account, usable
      only by the keys its policy names; and
    * `:no_credential` — the gateway holds no provider key for it yet.
  """
  @type exclusion_reason :: :client_passthrough | :managed_account | :no_credential

  @type exclusion :: %{
          backend_id: String.t(),
          reason: exclusion_reason(),
          models: [String.t()]
        }

  @doc """
  The backends whose models `entries_for_new_key/1` leaves out, and why.

  The exclusion itself is deliberate — a newly minted key cannot use those
  models on its own — but a page that offers nothing must be able to say
  what it skipped. Same ETS reads as the catalogue: no database work and no
  provider probe. Wildcard model patterns are not listed, the same filter
  the catalogue applies.
  """
  @spec new_key_exclusions() :: [exclusion()]
  def new_key_exclusions do
    for backend <- live_context().backends,
        excluded =
          backend
          |> Backend.served_models()
          |> Enum.reject(
            &(String.contains?(&1, "*") or discoverable_model?(backend, &1, nil, false))
          ),
        excluded != [] do
      %{
        backend_id: Backend.id(backend),
        reason: exclusion_reason(backend),
        models: Enum.sort(excluded)
      }
    end
    |> Enum.sort_by(& &1.backend_id)
  end

  defp exclusion_reason(%{codex_account_id: id}) when is_binary(id), do: :managed_account
  defp exclusion_reason(%{auth: :client_passthrough}), do: :client_passthrough
  defp exclusion_reason(_backend), do: :no_credential

  @doc """
  Every discoverable concrete model id, mapped to the backend id(s) that
  serve it. Wildcards contribute no entry — same filter as the catalogue
  projection's backend-model discovery — and a bare id served by more than
  one backend collapses `entries/0`'s per-backend duplicates back into one
  list rather than losing all but the last.
  """
  @spec models_by_backend() :: %{String.t() => [String.t()]}
  def models_by_backend, do: live_context() |> project_models_by_backend()

  @doc """
  `models_by_backend/0` for a validated runtime topology rather than the
  serving one, so a proposal can be told what it would publish before it is
  saved.
  """
  @spec models_by_backend(config :: keyword()) :: %{String.t() => [String.t()]}
  def models_by_backend(config) when is_list(config),
    do: config |> config_context() |> project_models_by_backend()

  defp project_models_by_backend(context) do
    for backend <- context.backends,
        model <- backend_models(context, backend),
        reduce: %{} do
      acc -> Map.update(acc, model, [Backend.id(backend)], &[Backend.id(backend) | &1])
    end
    |> Map.new(fn {model, backend_ids} -> {model, backend_ids |> Enum.uniq() |> Enum.sort()} end)
  end

  defp live_context do
    %{
      backends: Registry.backends(),
      aliases: Registry.aliases(),
      intents: Registry.intents(),
      catalog_defaults: Registry.catalog_defaults(),
      capabilities: Map.new(Capability.all())
    }
    |> put_backend_index()
    |> put_model_index()
    |> restrict_to_pool_models()
  end

  @doc "The catalogue projection a validated runtime topology would publish."
  @spec entries(config :: keyword()) :: [entry()]
  def entries(config) when is_list(config), do: config |> config_context() |> project_entries()

  defp config_context(config) do
    backends =
      config
      |> Keyword.get(:backends, [])
      |> Enum.map(&Backend.from_config!/1)

    capabilities =
      Capability.all()
      |> Enum.reject(fn {_key, descriptor} -> descriptor.provenance == :declared end)
      |> Map.new()
      |> Map.merge(declared_capabilities(config))

    %{
      backends: backends,
      aliases: config |> Keyword.get(:aliases, []) |> Enum.map(&ModelAlias.from_config!/1),
      intents: config |> Keyword.get(:intents, []) |> Enum.map(&Intent.from_config!/1),
      catalog_defaults: Keyword.get(config, :catalog_defaults, %{}),
      capabilities: capabilities
    }
    |> put_backend_index()
    |> put_model_index()
    |> restrict_to_pool_models()
  end

  # Run before credential and key filters can remove a member. A partial grant
  # must never turn that member's missing models into pool-wide availability.
  defp restrict_to_pool_models(context) do
    intents =
      for intent <- context.intents,
          targets = SubscriptionPool.shared_targets(intent, context.backends),
          targets != [],
          do: %{intent | targets: targets}

    %{context | intents: intents}
  end

  defp restrict_to_personal_pools(context, key) do
    backends =
      Enum.map(context.backends, fn backend ->
        served =
          backend
          |> Backend.served_models()
          |> Enum.filter(fn model ->
            ProfileAccess.authorize_target(%{backend: backend.id, model: model}, key) == :ok
          end)

        %{backend | served_models: MapSet.new(served)}
      end)

    context = put_backend_index(%{context | backends: backends})
    intents = Enum.filter(context.intents, &(ProfileAccess.authorize(key, %{intent: &1}) == :ok))

    %{
      context
      | aliases: restrict_routes(context.aliases, context),
        intents: restrict_routes(intents, context)
    }
  end

  defp restrict_to_credentials(context, key_id, client_credential?) do
    backends =
      Enum.map(context.backends, &restrict_backend(&1, key_id, client_credential?))

    context =
      %{context | backends: backends}
      |> put_backend_index()

    aliases = restrict_routes(context.aliases, context)
    intents = restrict_routes(context.intents, context)

    %{context | aliases: aliases, intents: intents}
  end

  # The router's rule for a direct request: a model or alias target outside
  # the project's list is no candidate. Profiles keep their own targets, so
  # the intents are left as they are.
  defp restrict_to_envelope(context, nil), do: context

  defp restrict_to_envelope(context, allowed) do
    backends =
      Enum.map(context.backends, fn backend ->
        id = Backend.id(backend)

        served =
          backend
          |> Backend.served_models()
          |> Enum.filter(&MapSet.member?(allowed, {id, &1}))

        %{backend | served_models: MapSet.new(served)}
      end)

    context = put_backend_index(%{context | backends: backends})
    %{context | aliases: restrict_routes(context.aliases, context)}
  end

  defp restrict_backend(backend, key_id, client_credential?) do
    served =
      backend
      |> Backend.served_models()
      |> Enum.filter(&discoverable_model?(backend, &1, key_id, client_credential?))

    %{backend | served_models: MapSet.new(served)}
  end

  defp discoverable_model?(%{codex_account_id: id}, model, key_id, _client_credential?)
       when is_binary(id),
       do: CodexAccounts.discoverable?(id, key_id, model)

  defp discoverable_model?(%{auth: :client_passthrough}, _model, _key_id, client_credential?),
    do: client_credential?

  defp discoverable_model?(backend, model, _key_id, _client_credential?),
    do: Backend.auth_configured?(backend, model)

  defp restrict_routes(routes, context) do
    Enum.flat_map(routes, fn route ->
      targets = Enum.filter(route.targets, &available_target?(context, &1))
      if targets == [], do: [], else: [%{route | targets: targets}]
    end)
  end

  defp available_target?(context, target) do
    case Map.get(context.backend_index, target_backend(target)) do
      nil -> false
      backend -> Backend.serves?(backend, target_model(target))
    end
  end

  defp project_entries(context) do
    intent_entries =
      for intent <- context.intents do
        model_entry(
          context,
          intent.name,
          intent.display_name || intent.name,
          "ixway",
          "intent",
          Fallback.primary_targets(intent),
          %{
            "ixway_intent" => %{
              "capability" => to_string(intent.capability),
              "latency" => intent.latency && to_string(intent.latency),
              "residency" => to_string(intent.residency),
              "latency_slo_ms" => Intent.slo_ms(intent),
              "max_cost_per_mtok" =>
                intent.max_cost_per_mtok && Decimal.to_string(intent.max_cost_per_mtok),
              "mode" => to_string(intent.mode),
              "session_pinning" => intent.pin,
              "requested_tier" => to_string(intent.requested_tier),
              "routing" => routing_description(intent.strategy)
            }
          }
        )
        |> put_fast_modes(context, intent.targets)
      end

    alias_entries =
      for model_alias <- context.aliases do
        model_entry(
          context,
          model_alias.name,
          model_alias.display_name || model_alias.name,
          "ixway",
          "alias",
          model_alias.targets
        )
      end

    backend_entries =
      for backend <- context.backends,
          model <- backend_models(context, backend),
          id <- backend_model_ids(backend, model) do
        targets = concrete_targets(context, backend, model, id)

        model_entry(
          context,
          id,
          id,
          Backend.id(backend),
          "concrete",
          targets,
          %{
            "ixway_provider" => backend |> Backend.logical_provider() |> provider_name(),
            "ixway_transport_provider" => transport_provider_name(backend),
            "ixway_wire_dialect" => backend |> Backend.wire_dialect() |> provider_name()
          }
        )
        |> Map.merge(release_date(context, targets))
      end

    (intent_entries ++ alias_entries ++ backend_entries)
    |> Enum.uniq_by(& &1["id"])
    |> Enum.sort_by(&{kind_rank(&1["ixway_model_kind"]), &1["id"]})
  end

  # Only publish routing semantics. Strategy options may contain private URLs
  # or credentials; the client never needs the strategy implementation config.
  defp routing_description({module, opts}) do
    kind =
      case Atom.to_string(module) do
        "Elixir.Ixway.Gateway.Routing." <> name -> Macro.underscore(name)
        _ -> "custom"
      end

    known = ~w(declared live pool economic stage capability classifier external)
    description = %{"kind" => if(kind in known, do: kind, else: "custom")}

    if kind in ~w(pool live) do
      Map.merge(description, %{
        "objective" =>
          Keyword.get(opts, :objective, if(kind == "pool", do: "round_robin", else: "latency")),
        "quota_window" => if(kind == "pool", do: Keyword.get(opts, :window, "limiting"))
      })
    else
      description
    end
  end

  @doc "Entries addressable through one ingress dialect."
  @spec entries_for(dialect :: String.t() | atom()) :: [entry()]
  def entries_for(dialect) when is_atom(dialect), do: entries_for(Atom.to_string(dialect))

  def entries_for(dialect) when is_binary(dialect) do
    Enum.filter(entries(), &(dialect in &1["ixway_ingress_dialects"]))
  end

  @doc "Whether a named catalogue entry accepts the requested ingress dialect."
  @spec compatible?(model :: String.t(), dialect :: String.t() | atom()) :: boolean()
  def compatible?(model, dialect) when is_binary(model) do
    Enum.any?(entries_for(dialect), &(&1["id"] == model))
  end

  defp model_entry(context, id, display_name, owned_by, kind, targets, metadata \\ %{}) do
    default_for = default_dialects(context, id)

    Map.merge(
      %{
        "id" => id,
        "display_name" => display_name,
        "object" => "model",
        "type" => "model",
        "created" => 0,
        "created_at" => "1970-01-01T00:00:00Z",
        "owned_by" => owned_by,
        "ixway_model_kind" => kind,
        "ixway_ingress_dialects" => @addressable_dialects,
        "ixway_recommended" => default_for != [],
        "ixway_default_for" => default_for,
        "ixway_resilience" => resilience(context, targets),
        "ixway_capabilities" => capability_summary(context, targets)
      },
      metadata
    )
    |> Map.merge(token_limits(context, targets))
    |> Map.merge(reasoning_effort(context, targets))
    |> put_fast_modes(context, targets)
  end

  # The Anthropic Models API's names for the context window and output cap.
  #
  # **Absent, never nil**: a null value claims the limit is known to be
  # unknown, and some llm_db rows carry no limits while passthrough backends
  # have no provider to look one up with.
  #
  # A multi-target route publishes the **minimum** only when every candidate
  # has a known limit. A route is a promise about every target it may pick;
  # one known 1M model cannot establish the limit of an unlisted cloud model.
  defp token_limits(context, targets) do
    limits = Enum.map(targets, &target_limits(context, &1))

    case {collect(limits, :input), collect(limits, :output)} do
      {[], []} ->
        %{}

      {input, []} ->
        %{"max_input_tokens" => Enum.min(input)}

      {[], output} ->
        %{"max_tokens" => Enum.min(output)}

      {input, output} ->
        %{"max_input_tokens" => Enum.min(input), "max_tokens" => Enum.min(output)}
    end
  end

  defp collect(limits, key) do
    values = Enum.map(limits, &Map.get(&1, key))
    if Enum.all?(values, &is_integer/1), do: values, else: []
  end

  defp target_limits(context, target) do
    case model_row(context, target) do
      %{limits: limits} -> limits
      nil -> %{}
    end
  end

  # One resolution shared by every llm_db-derived key: a target names a
  # backend, the backend names the catalogue providers that describe its ids
  # (`Backend.catalogue_providers/1` — its own, and for Codex the OpenAI row
  # behind the same id, ADR-0170), and the first provider with a row for the
  # model wins. Anything missing along the way means llm_db has nothing to say
  # about this target, which every reader treats as absence rather than as a
  # zero.
  defp model_row(context, target) do
    case Map.get(context.backend_index, target_backend(target)) do
      nil ->
        nil

      backend ->
        model = target_model(target)

        backend
        |> Backend.catalogue_providers()
        |> Enum.find_value(&Map.get(context.model_index, {&1, model}))
    end
  end

  # A concrete entry may address any eligible target. A date is useful for
  # sorting only when every target has a known, identical model release date.
  defp release_date(context, targets) do
    case Enum.map(targets, &target_release_date(context, &1)) do
      [date | rest] when is_binary(date) ->
        if Enum.all?(rest, &(&1 == date)),
          do: %{"ixway_release_date" => date},
          else: %{}

      _ ->
        %{}
    end
  end

  defp target_release_date(context, target) do
    case model_row(context, target) do
      %{release_date: date} -> date
      nil -> nil
    end
  end

  # Once per projection, not per target: `LLMDB.models/1` walks a provider's
  # whole catalogue. Every row is indexed, including one declaring neither
  # limits nor effort values — presence here is how a reader tells "llm_db
  # does not describe this model" from "it does, and states none".
  defp put_model_index(context) do
    index =
      context.backends
      |> Enum.flat_map(&Backend.catalogue_providers/1)
      |> Enum.uniq()
      |> Enum.flat_map(fn provider ->
        for model <- LLMDB.models(provider),
            do:
              {{provider, model.id},
               %{
                 limits: declared_limits(model),
                 efforts: effort_values(model),
                 fast_modes: fast_modes(model),
                 release_date: valid_release_date(model.release_date)
               }}
      end)
      |> Map.new()

    Map.put(context, :model_index, index)
  end

  # `context` is the window when llm_db states it and `input` is the older
  # spelling; they agree wherever both are present.
  defp declared_limits(%{limits: limits}) when is_map(limits) do
    %{input: limits[:context] || limits[:input], output: limits[:output]}
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp declared_limits(_model), do: %{}

  defp valid_release_date(value) when is_binary(value) and byte_size(value) == 10 do
    case Date.from_iso8601(value) do
      {:ok, date} -> if(Date.to_iso8601(date) == value, do: value)
      _ -> nil
    end
  end

  defp valid_release_date(_value), do: nil

  # The **intersection** across resolvable targets, for the same reason token
  # limits publish the smallest ceiling: a value outside it is one some
  # candidate would refuse. An unresolvable target is ignored rather than
  # emptying the list, following `Ixway.Gateway.Capability`'s rule that an
  # unknown lets the upstream be the authority.
  #
  # Absent, never empty, like the token limits above: the client's question is
  # only whether it may offer a menu, and `ixway_capabilities.thinking`
  # already separates unsupported from unknown.
  defp reasoning_effort(context, targets) do
    values =
      targets
      |> Enum.flat_map(&target_efforts(context, &1))
      |> intersection()

    if values == [], do: %{}, else: %{"ixway_reasoning_effort" => values}
  end

  defp put_fast_modes(entry, context, targets) do
    entry
    |> Map.delete("ixway_fast_modes")
    |> Map.merge(fast_modes(context, targets))
  end

  # Conditional fallback targets participate too: a fast selection must remain
  # valid if one is used. Unlike effort hints, unknown targets empty this
  # intersection: a paid tier requires every candidate to accept the same value. A
  # gateway alias is not a provider model and clients cannot derive this map.
  defp fast_modes(context, targets) do
    modes =
      Enum.map(targets, fn target ->
        case model_row(context, target) do
          %{fast_modes: modes} -> modes
          nil -> %{}
        end
      end)

    common =
      case modes do
        [] ->
          %{}

        [first | rest] ->
          Enum.reduce(rest, first, &shared_modes/2)
      end

    if map_size(common) == 0, do: %{}, else: %{"ixway_fast_modes" => common}
  end

  defp shared_modes(modes, acc), do: Map.filter(acc, fn {mode, tier} -> modes[mode] == tier end)

  defp fast_modes(%{provider: provider, extra: extra})
       when provider in [:openai, :openai_codex] do
    for mode <- ["fast", "ultrafast"],
        tier =
          get_in(extra || %{}, ["experimental", "modes", mode, "provider", "body", "service_tier"]),
        is_binary(tier) and tier != "",
        into: %{},
        do: {mode, tier}
  end

  defp fast_modes(_model), do: %{}

  defp target_efforts(context, target) do
    case model_row(context, target) do
      %{efforts: efforts} -> [efforts]
      nil -> []
    end
  end

  defp intersection([]), do: []

  # The first target's ordering survives. An effort vocabulary is ordered least
  # to most (`minimal, low, medium, high`), so a sorted intersection would hand
  # a client `high, low, medium` to render as a menu.
  defp intersection([first | rest]) do
    Enum.reduce(rest, first, fn values, acc -> Enum.filter(acc, &(&1 in values)) end)
  end

  # llm_db keeps effort values in two places and the canonical one is empty in
  # practice, so the capability map is read first and `extra` second.
  #
  # The `type` filter is load-bearing: Anthropic's rows carry a
  # `reasoning_options` entry too, and it is a `budget_tokens` minimum, not an
  # effort vocabulary. Reading it as one publishes an effort menu for a family
  # that has no effort levels.
  defp effort_values(%{capabilities: %{reasoning: %{effort: %{values: values}}}})
       when is_list(values) and values != [],
       do: clean_efforts(values)

  defp effort_values(%{extra: extra}) when is_map(extra) do
    extra
    |> Map.get("reasoning_options", Map.get(extra, :reasoning_options, []))
    |> List.wrap()
    |> Enum.find_value([], fn
      %{"type" => "effort", "values" => values} when is_list(values) -> clean_efforts(values)
      %{type: "effort", values: values} when is_list(values) -> clean_efforts(values)
      _other -> nil
    end)
  end

  defp effort_values(_model), do: []

  defp clean_efforts(values),
    do: values |> Enum.filter(&(is_binary(&1) and &1 != "")) |> Enum.uniq()

  defp resilience(context, targets) do
    resolvable =
      targets
      |> Enum.filter(&Map.has_key?(context.backend_index, target_backend(&1)))
      |> Enum.uniq_by(&{target_backend(&1), target_model(&1)})

    %{
      "pre_first_byte_failover_possible" => length(resolvable) > 1,
      "mid_stream_failover" => false
    }
  end

  defp capability_summary(context, targets) do
    Map.new(@capabilities, fn capability ->
      states = Enum.map(targets, &target_capability(context, &1, capability))
      {Atom.to_string(capability), aggregate_capability(states)}
    end)
  end

  defp target_capability(context, target, capability) do
    descriptor =
      Map.get(
        context.capabilities,
        {target_backend(target), target_model(target)},
        %{capabilities: MapSet.new(), provenance: :unknown, class: nil}
      )

    case descriptor do
      %{provenance: :unknown} ->
        {:unknown, :unknown}

      %{capabilities: capabilities, provenance: provenance} ->
        status = if MapSet.member?(capabilities, capability), do: :supported, else: :unsupported
        {status, provenance}
    end
  end

  defp aggregate_capability([]),
    do: %{"status" => "unknown", "provenance" => ["unknown"]}

  defp aggregate_capability(states) do
    statuses = states |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    status =
      case statuses do
        [status] -> status
        _mixed -> :partial
      end

    provenance =
      states
      |> Enum.map(&elem(&1, 1))
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.map(&Atom.to_string/1)

    %{"status" => Atom.to_string(status), "provenance" => provenance}
  end

  # Since ADR-0111 discovery publishes exactly what routing accepts: the ids
  # the backend declared, or its provider's catalogue when it declared none,
  # resolved once at construction. Publishing any wider set advertises ids the
  # router then refuses.
  defp backend_models(_context, backend), do: Backend.served_models(backend)

  defp backend_model_ids(backend, model) do
    case Backend.logical_provider(backend) do
      nil -> [model]
      provider -> [Atom.to_string(provider) <> ":" <> model, model]
    end
  end

  defp concrete_targets(context, backend, model, id) do
    if id == model do
      for candidate <- context.backends, Backend.serves?(candidate, model) do
        %{backend: Backend.id(candidate), model: model}
      end
    else
      provider = Backend.logical_provider(backend)

      for candidate <- context.backends,
          Backend.logical_provider(candidate) == provider,
          Backend.serves?(candidate, model) do
        %{backend: Backend.id(candidate), model: model}
      end
    end
  end

  defp default_dialects(context, id) do
    context.catalog_defaults
    |> Enum.filter(fn {_dialect, default_id} -> default_id == id end)
    |> Enum.map(fn {dialect, _id} -> Atom.to_string(dialect) end)
    |> Enum.sort_by(fn selected ->
      Enum.find_index(@ingress_dialects, fn dialect -> dialect == selected end)
    end)
  end

  defp target_backend(target), do: Map.get(target, :backend) || Map.get(target, "backend")
  defp target_model(target), do: Map.get(target, :model) || Map.get(target, "model")

  defp put_backend_index(context) do
    Map.put(context, :backend_index, Map.new(context.backends, &{Backend.id(&1), &1}))
  end

  defp declared_capabilities(config) do
    config
    |> Keyword.get(:declared_capabilities, [])
    |> Map.new(fn descriptor ->
      key = {Map.fetch!(descriptor, :backend), Map.fetch!(descriptor, :model)}

      value = %{
        capabilities: descriptor |> Map.get(:capabilities, []) |> MapSet.new(),
        provenance: :declared,
        class: Map.get(descriptor, :class)
      }

      {key, value}
    end)
  end

  defp transport_provider_name(backend) do
    case Backend.req_llm_provider(backend) do
      {:ok, provider} -> Atom.to_string(provider)
      {:error, :no_req_llm_provider} -> nil
    end
  end

  defp kind_rank("intent"), do: 0
  defp kind_rank("alias"), do: 1
  defp kind_rank("concrete"), do: 2

  defp provider_name(nil), do: nil
  defp provider_name(provider), do: Atom.to_string(provider)
end
