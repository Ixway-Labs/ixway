defmodule Ixway.Gateway.Router do
  alias Ixway.Gateway.CodexAccounts

  alias Ixway.Gateway.Routing.SystemOne.Observer, as: SystemOneObserver

  @moduledoc """
  Resolves a requested model to an ordered list of candidate targets and
  records the decision.

  Dispatch only: priority order with pre-first-byte fallback.
  The three-axis alias intent is carried as data; only `residency:
  :local_only` has semantics here — a hard candidate filter. The `policy` option is the per-request policy-override seam
  (docs/architecture.md#request-plane): a `(decision -> decision)` transform applied
  after candidate assembly, recorded by id in the trace. The plug passes
  `Policy.for_request/2` on every request; it is what makes a
  holdout a config change.

  An intent decision additionally runs its `Ixway.Gateway.Routing.Strategy`,
  after the policy transform and the measured-routing step and after the
  candidate snapshot — a strategy that ranks on in-flight depth has to see
  the same states the decision records. It runs in **shadow** by default:
  the ranking and its replay tuple are recorded and declared order is still
  dispatched. `mode: :enforce` dispatches the ranking and records
  `reason: :strategy` on every decision the strategy ranked — including one
  it ranked back onto the declared order, which is still the strategy
  deciding (ADR-0081 decision 4). Under `requested_tier: :hint` the
  requested model's floor is waived *for a strategy that decides*, so a
  result whose replay carries a `fallback` gets that floor back before
  dispatch, recorded as `constraints.floor_reinstated` (ADR-0088's
  correction). Cooldowns and the session pin come after either way, so a
  strategy can never route to a cooling backend, and `pin: false` is what
  lets a per-turn strategy act on a session's second request.
  """

  alias Ixway.Gateway.{
    Backend,
    Capability,
    Fallback,
    Intent,
    IntentSessions,
    ModelAlias,
    ProfileAccess,
    Registry,
    ReplicaPlacement,
    RoutingScorer,
    RoutingSnapshot,
    SubscriptionPool
  }

  alias Ixway.Gateway.Qualification.Eligibility
  alias Ixway.Gateway.RoutingDecision
  alias Ixway.Intelligence.Connections
  alias Ixway.Pricing.Table, as: PricingTable

  @type route_opts :: [
          policy: {atom() | String.t(), (RoutingDecision.t() -> RoutingDecision.t())},
          required_capabilities: [atom()],
          session_id: String.t() | nil,
          key_role: String.t() | nil,
          intelligence_role: String.t() | nil,
          virtual_key_id: String.t() | nil,
          intent: Intent.t() | nil,
          intent_constraints: map(),
          mapped_by: String.t() | nil,
          routing_features: map(),
          slo_ms: pos_integer() | nil,
          project_id: Ecto.UUID.t() | nil,
          allowed_models: MapSet.t({String.t(), String.t()}) | nil,
          dialect: atom() | nil,
          parsed_body: map() | nil,
          qualification: map() | nil,
          observe_only: boolean(),
          task_signals: map() | nil
        ]

  @doc "Resolve without paid classification or creating/touching a session pin."
  @spec preview(model :: String.t(), opts :: keyword()) ::
          {:ok, RoutingDecision.t()}
          | {:error, atom() | {:qualification_required, map(), String.t()}}
  def preview(model, opts) do
    intent =
      opts[:intent] ||
        case registered_intent(model, opts) do
          {:ok, value} -> value
          _ -> nil
        end

    if preview_safe?(intent),
      do: route(model, Keyword.put(opts, :preview, true)),
      else: {:error, :paid_preflight_not_supported}
  end

  @doc false
  @spec commit_quote_pin(decision :: RoutingDecision.t(), intent :: term(), session :: term()) ::
          {:ok, RoutingDecision.t()} | {:error, atom()}
  def commit_quote_pin(decision, intent, session) do
    if intent && intent.pin && session do
      scope = pin_scope(decision, intent)

      case IntentSessions.resolve(session, decision.intent, scope, fn -> decision.selected end) do
        {_, target} when target == decision.selected -> {:ok, decision}
        _ -> {:error, :quote_scope_changed}
      end
    else
      {:ok, decision}
    end
  end

  defp preview_safe?(nil), do: true

  defp preview_safe?(%{strategy: {module, opts}}) do
    case module do
      Ixway.Gateway.Routing.External ->
        Keyword.get(opts, :call, :advisory) == :advisory

      Ixway.Gateway.Routing.Classifier ->
        Keyword.get(opts, :call, :deferred) == :deferred

      other ->
        other in [
          Ixway.Gateway.Routing.Pool,
          Ixway.Gateway.Routing.Declared,
          Ixway.Gateway.Routing.Stage,
          Ixway.Gateway.Routing.Capability,
          Ixway.Gateway.Routing.Economic,
          Ixway.Gateway.Routing.SystemOne,
          Ixway.Gateway.Routing.TaskIntent
        ]
    end
  end

  # A request on behalf of a key names its project (`project_id:`), and a
  # profile another project built is no profile to it (ADR-0250 decision 3).
  # A caller that names no project — replay, evaluation, the bench — sees
  # every registered profile.
  defp registered_intent(model, opts) do
    case Keyword.fetch(opts, :project_id) do
      {:ok, project_id} -> Registry.intent_for(model, project_id)
      :error -> Registry.intent(model)
    end
  end

  @doc "Resolves a requested model or intent and ranks only the candidates that satisfy its constraints."
  @spec route(model :: String.t(), opts :: route_opts()) ::
          {:ok, RoutingDecision.t()}
          | {:error,
             :no_route
             | :cost_ceiling
             | :intent_constraints
             | :model_forbidden
             | :profile_forbidden
             | {:qualification_required, map(), String.t()}}
  def route(model, opts \\ [])

  def route("ixway-intelligence/" <> _ = model, opts) do
    role = opts[:intelligence_role]

    with true <- is_binary(role) and role == opts[:key_role],
         {:ok, target} <- Connections.target(model, role) do
      decision = %RoutingDecision{
        decision_id: Ecto.UUID.generate(),
        requested_model: model,
        resolved_via: :explicit,
        reason: :explicit_model,
        candidates: [target]
      }

      route_decision(decision, nil, opts, System.monotonic_time(:microsecond))
    else
      _ -> {:error, :no_route}
    end
  end

  def route(model, opts) when is_binary(model) do
    if opts[:key_role] == "intelligence_check",
      do: {:error, :no_route},
      else: public_route(model, opts)
  end

  defp public_route(model, opts) do
    routing_started = System.monotonic_time(:microsecond)

    {decision, intent} =
      case {Keyword.get(opts, :intent), Registry.model_alias(model),
            registered_intent(model, opts)} do
        {%Intent{} = intent, _alias, _registered} ->
          {intent_decision(model, intent, opts), intent}

        {nil, {:ok, model_alias}, _registered} ->
          {alias_decision(model, model_alias), nil}

        {nil, :error, {:ok, intent}} ->
          {intent_decision(model, intent, opts), intent}

        {nil, :error, :error} ->
          {explicit_decision(model), nil}
      end

    with :ok <- ProfileAccess.authorize_pool(intent, opts[:virtual_key_id]) do
      route_decision(decision, intent, opts, routing_started)
    end
  end

  defp route_decision(decision, intent, opts, routing_started) do
    decision = apply_model_envelope(decision, intent, Keyword.get(opts, :allowed_models))
    decision = apply_policy(decision, Keyword.get(opts, :policy))
    decision = apply_deployment_constraints(decision, opts)
    decision = Eligibility.apply(decision, opts)
    decision = apply_account_policy(decision, Keyword.get(opts, :virtual_key_id))
    decision = apply_personal_pools(decision, Keyword.get(opts, :virtual_key_id))
    decision = apply_owner_reserves(decision, Keyword.get(opts, :virtual_key_id))
    {decision, reserves} = reserve_fallbacks(decision, intent)
    {decision, intent} = observe_only(decision, intent, Keyword.get(opts, :observe_only, false))
    decision = apply_measured_routing(decision, Keyword.get(opts, :routing_features, %{}))
    decision = capture_candidate_states(decision, opts, intent)
    decision = apply_strategy(decision, strategy_intent(intent), opts)
    decision = reinstate_floor(decision)
    decision = ReplicaPlacement.apply(decision, intent, Keyword.get(opts, :routing_features, %{}))
    decision = apply_cooldowns(decision)
    decision = observe_system_one(decision, intent, opts)
    candidates_before_pin = decision.candidates
    decision = pin_decision(decision, intent, opts)
    decision = ReplicaPlacement.record_pin(decision, candidates_before_pin)

    case decision.candidates do
      [] ->
        {:error, empty_reason(decision)}

      [first | _] ->
        decision = record_agreement(%{decision | selected: first}, first)
        decision = SystemOneObserver.finish(decision, intent)
        decision = restore_fallbacks(decision, reserves)
        duration = System.monotonic_time(:microsecond) - routing_started

        {:ok,
         %{decision | feature_values: Map.put(decision.feature_values, :routing_us, duration)}}
    end
  end

  # Reserves pass policy, deployment and qualification filters with the pool,
  # but cannot influence the strategy or acquire a session pin. Restore them
  # for quotes/admission, with the final (possibly reinstated) capability floor.
  defp reserve_fallbacks(decision, %{fallbacks: fallbacks}) when map_size(fallbacks) > 0 do
    {reserves, primary} = Enum.split_with(decision.candidates, &(&1 in Map.values(fallbacks)))
    features = Map.put(decision.feature_values, :conditional_fallbacks, fallbacks)
    {%{decision | candidates: primary, feature_values: features}, reserves}
  end

  defp reserve_fallbacks(decision, _intent), do: {decision, []}

  # ADR-0271: an observe-only key's routing is never enforced. A profile the
  # client named still routes to its own targets, in declared order, with its
  # pin and fallbacks; its strategy and replica placement run in shadow, and
  # measured routing takes the declared arm. The decision records it.
  defp observe_only(decision, intent, true) do
    decision = %{
      decision
      | constraints: Map.put(decision.constraints, :observe_only, true),
        feature_values: Map.put(decision.feature_values, :routing_arm, :declared)
    }

    {decision, shadowed(intent)}
  end

  defp observe_only(decision, intent, _observe_only), do: {decision, intent}

  defp shadowed(nil), do: nil

  defp shadowed(%Intent{} = intent) do
    placement = if intent.placement == :enforce, do: :shadow, else: intent.placement
    %{intent | mode: :shadow, placement: placement}
  end

  defp strategy_intent(nil), do: nil
  defp strategy_intent(%{fallbacks: fallbacks} = intent) when map_size(fallbacks) == 0, do: intent
  defp strategy_intent(intent), do: %{intent | targets: Fallback.primary_targets(intent)}

  defp restore_fallbacks(decision, reserves) do
    Enum.reduce(reserves, decision, fn target, decision ->
      reason =
        intent_exclusion(target, decision.constraints) ||
          if(Registry.cooled_down?(target.backend), do: :cooldown)

      if reason,
        do: %{decision | excluded: decision.excluded ++ [%{target: target, reason: reason}]},
        else: %{decision | candidates: decision.candidates ++ [target]}
    end)
  end

  # A cooldown never empties the candidate list (`apply_cooldowns/1` keeps a
  # fully cooled pool), so an empty list here means nothing serves the model
  # or a constraint excluded everything that does.
  defp empty_reason(decision) do
    qualification = decision.feature_values[:qualification]

    cond do
      qualification && qualification[:reason] ->
        {:qualification_required, qualification, decision.requested_model}

      Enum.any?(decision.excluded, &(&1.reason == :personal_pool_scope)) ->
        :profile_forbidden

      Enum.any?(decision.excluded, &(&1.reason == :cost_ceiling)) ->
        :cost_ceiling

      Enum.any?(decision.excluded, &(&1.reason == :model_envelope)) ->
        :model_forbidden

      decision.intent != nil ->
        :intent_constraints

      true ->
        :no_route
    end
  end

  # ADR-0269: the key's project lists the models it may name directly (an
  # explicit model or an alias). A profile keeps its own targets, so with an
  # intent, or with no list, this is one function-head match. With a list it
  # is one set lookup per candidate.
  defp apply_model_envelope(decision, nil, %MapSet{} = allowed) do
    {kept, dropped} =
      Enum.split_with(decision.candidates, &MapSet.member?(allowed, {&1.backend, &1.model}))

    %{
      decision
      | candidates: kept,
        excluded: decision.excluded ++ Enum.map(dropped, &%{target: &1, reason: :model_envelope})
    }
  end

  defp apply_model_envelope(decision, _intent, _allowed), do: decision

  defp alias_decision(model, %ModelAlias{} = model_alias) do
    {kept, excluded} =
      Enum.split_with(model_alias.targets, fn target ->
        residency_ok?(model_alias.residency, target)
      end)

    {resolvable, unresolvable} =
      Enum.split_with(kept, fn %{backend: id} -> match?({:ok, _}, Registry.backend(id)) end)

    %RoutingDecision{
      decision_id: Ecto.UUID.generate(),
      requested_model: model,
      resolved_via: :alias,
      reason: :declared_order,
      candidates: resolvable,
      excluded:
        Enum.map(excluded, &%{target: &1, reason: :residency_local_only}) ++
          Enum.map(unresolvable, &%{target: &1, reason: :unknown_backend})
    }
  end

  defp explicit_decision(model) do
    %RoutingDecision{
      decision_id: Ecto.UUID.generate(),
      requested_model: model,
      resolved_via: :explicit,
      reason: :explicit_model,
      candidates: explicit_candidates(model)
    }
  end

  @doc "Declared destinations of a plain or provider-qualified model, before any routing strategy runs."
  @spec explicit_candidates(model :: String.t()) :: [ModelAlias.target()]
  def explicit_candidates(model), do: explicit_candidates(model, provider_qualified_model(model))

  defp explicit_candidates(_requested_model, {:qualified, provider, model}) do
    for backend <- Registry.backends_serving(model),
        Backend.logical_provider(backend) == provider do
      %{backend: backend.id, model: model}
    end
  end

  defp explicit_candidates(model, :bare) do
    for backend <- Registry.backends_serving(model) do
      %{backend: backend.id, model: model}
    end
  end

  # Colons also occur inside ordinary model ids (Ollama tags and Bedrock
  # version suffixes), so a prefix becomes routing syntax only when this
  # installation has a registered adapter or catalogue identity by that name.
  # a client cannot grow the atom table with an arbitrary model string.
  defp provider_qualified_model(model) do
    case String.split(model, ":", parts: 2) do
      [prefix, model_id] when model_id != "" ->
        provider = String.to_existing_atom(prefix)

        if match?({:ok, _}, ReqLLM.provider(provider)) or LLMDB.Catalog.provider_exists?(provider),
          do: {:qualified, provider, model_id},
          else: :bare

      _unqualified ->
        :bare
    end
  rescue
    ArgumentError -> :bare
  end

  defp expand_pool_models(%Intent{subscription_pool: %{"model_selection" => "all"}} = intent),
    do: SubscriptionPool.expand(intent, Registry.backends())

  defp expand_pool_models(intent), do: intent

  defp intent_decision(model, %Intent{} = intent, opts) do
    intent = expand_pool_models(intent)

    constraints =
      Keyword.get(opts, :intent_constraints) ||
        %{
          capability: intent.capability,
          residency: intent.residency,
          slo_ms: Intent.slo_ms(intent),
          max_cost_per_mtok: intent.max_cost_per_mtok,
          required_capabilities: Keyword.get(opts, :required_capabilities, [])
        }

    constraints =
      Map.update(
        constraints,
        :required_capabilities,
        Keyword.get(opts, :required_capabilities, []),
        &Enum.uniq(&1 ++ Keyword.get(opts, :required_capabilities, []))
      )

    shared = if intent.subscription_pool, do: MapSet.new(SubscriptionPool.shared_targets(intent))

    {candidates, excluded} =
      Enum.reduce(intent.targets, {[], []}, fn target, {kept, excluded} ->
        reason =
          if is_nil(shared) or MapSet.member?(shared, target),
            do: intent_exclusion(target, constraints),
            else: :pool_model_not_shared

        case reason do
          nil -> {[target | kept], excluded}
          reason -> {kept, [%{target: target, reason: reason} | excluded]}
        end
      end)

    mapped_by = Keyword.get(opts, :mapped_by)

    %RoutingDecision{
      decision_id: Ecto.UUID.generate(),
      requested_model: model,
      resolved_via: if(mapped_by, do: :mapped_intent, else: :intent),
      intent: intent.name,
      constraints: constraints,
      feature_values: %{required_capabilities: constraints.required_capabilities},
      candidates: Enum.reverse(candidates),
      excluded: Enum.reverse(excluded),
      reason: :declared_order,
      fallback: if(mapped_by, do: %{mapping_id: mapped_by}, else: nil)
    }
  end

  @doc false
  @spec intent_exclusion(target :: ModelAlias.target(), constraints :: map()) ::
          atom() | {:capability_class, term()} | {:missing_capability, term()}
  def intent_exclusion(%{backend: backend_id} = target, constraints) do
    case Registry.backend(backend_id) do
      :error ->
        :unknown_backend

      {:ok, backend} ->
        cond do
          subscription_model_missing?(backend, target.model) ->
            :subscription_model_unavailable

          residency_excluded?(backend, constraints.residency) ->
            :residency_local_only

          # A floor, not an equality: the intent's class is the least capable
          # one the client accepts, so a two-tier pool on one intent is
          # routable and a strategy has something to rank between.
          not Capability.class_at_least?(backend_id, target.model, constraints.capability) ->
            {:capability_class, constraints.capability}

          missing = missing_intent_capability(backend_id, target.model, constraints) ->
            {:missing_capability, missing}

          cost_excluded?(backend_id, target.model, constraints.max_cost_per_mtok) ->
            :cost_ceiling

          true ->
            nil
        end
    end
  end

  defp residency_excluded?(backend, :local_only),
    do: not Backend.local?(backend)

  defp residency_excluded?(_, _), do: false

  defp subscription_model_missing?(%{subscription: nil}, _), do: false
  defp subscription_model_missing?(backend, model), do: not Backend.serves?(backend, model)

  defp cost_excluded?(_backend_id, _model, nil), do: false

  defp cost_excluded?(backend_id, model, ceiling) do
    case Registry.backend(backend_id) do
      {:ok, %{codex_account_id: id}} when is_binary(id) -> true
      {:ok, %{subscription: config}} when is_map(config) -> true
      _ -> catalog_cost_excluded?(backend_id, model, ceiling)
    end
  end

  defp catalog_cost_excluded?(backend_id, model, ceiling) do
    at = DateTime.utc_now()

    rates =
      for usage_type <- ["input", "output"] do
        case PricingTable.resolve(model, usage_type, at, backend_id) do
          {:ok, %{usd_per_million: rate}} -> rate
          :unpriced -> :unknown
        end
      end

    case rates do
      [%Decimal{} = input, %Decimal{} = output] ->
        Decimal.compare(Decimal.max(input, output), ceiling) == :gt

      _ ->
        # A hard economic ceiling cannot treat an unknown price as free.
        true
    end
  end

  defp missing_intent_capability(backend_id, model, constraints) do
    descriptor = Capability.describe(backend_id, model)

    Enum.find(constraints.required_capabilities, fn capability ->
      descriptor.provenance == :unknown or
        not MapSet.member?(descriptor.capabilities, capability)
    end)
  end

  defp residency_ok?(:local_only, %{backend: id}) do
    case Registry.backend(id) do
      {:ok, backend} -> Backend.local?(backend)
      :error -> true
    end
  end

  defp residency_ok?(_residency, _target), do: true

  defp apply_policy(decision, nil), do: decision

  defp apply_policy(decision, {policy_id, transform}) when is_function(transform, 1) do
    transform.(%{decision | policy_id: policy_id})
  end

  @doc "A deployment's lifecycle and declared context ceiling are hard dispatch constraints."
  @spec deployment_exclusion(map(), map(), map()) :: atom() | nil
  def deployment_exclusion(backend, target, request) do
    profile = Backend.model_profile(backend, target.model)
    context = Map.get(profile, :context_tokens, Map.get(profile, "context_tokens"))
    input = Map.get(request, :input_tokens)
    output = Map.get(request, :max_output_tokens, 0)

    cond do
      Map.get(backend, :lifecycle, :ready) != :ready -> :deployment_unavailable
      is_integer(context) and is_integer(input) and input + output > context -> :context_limit
      true -> nil
    end
  end

  # A Codex account's policy names the keys and models it serves. A target
  # it refuses this key is not a candidate, so no strategy ranks it ahead of
  # one that can serve. When every candidate is refused, they stay, and
  # dispatch's refusal names the cause to the client.
  defp apply_personal_pools(decision, key_id) do
    {kept, refused} =
      Enum.split_with(
        decision.candidates,
        &(ProfileAccess.authorize_target_id(&1, key_id) == :ok)
      )

    %{
      decision
      | candidates: kept,
        excluded:
          decision.excluded ++ Enum.map(refused, &%{target: &1, reason: :personal_pool_scope})
    }
  end

  defp apply_owner_reserves(decision, key_id) do
    {kept, refused} =
      Enum.split_with(decision.candidates, fn target ->
        SubscriptionPool.authorize_target(target, key_id) == :ok
      end)

    %{
      decision
      | candidates: kept,
        excluded:
          decision.excluded ++
            Enum.map(refused, &%{target: &1, reason: :subscription_owner_reserve})
    }
  end

  defp apply_account_policy(decision, nil), do: decision

  defp apply_account_policy(decision, key_id) do
    {kept, refused} =
      Enum.reduce(decision.candidates, {[], []}, fn target, {kept, refused} ->
        case account_refusal(target, key_id) do
          nil -> {[target | kept], refused}
          reason -> {kept, [%{target: target, reason: reason} | refused]}
        end
      end)

    if refused == [] or kept == [],
      do: decision,
      else: %{
        decision
        | candidates: Enum.reverse(kept),
          excluded: decision.excluded ++ Enum.reverse(refused)
      }
  end

  defp account_refusal(target, key_id) do
    case Registry.backend(target.backend) do
      {:ok, %{codex_account_id: id}} when is_binary(id) ->
        CodexAccounts.policy_refusal(id, key_id, target.model)

      _ ->
        nil
    end
  end

  defp apply_deployment_constraints(decision, opts) do
    request = Keyword.get(opts, :routing_features, %{})

    {kept, excluded} =
      Enum.reduce(decision.candidates, {[], []}, fn target, {kept, excluded} ->
        reason =
          case Registry.dispatch_backend(target.backend) do
            {:ok, backend} -> deployment_exclusion(backend, target, request)
            :error -> :unknown_backend
          end

        if is_nil(reason),
          do: {[target | kept], excluded},
          else: {kept, [%{target: target, reason: reason} | excluded]}
      end)

    %{
      decision
      | candidates: Enum.reverse(kept),
        excluded: decision.excluded ++ Enum.reverse(excluded)
    }
  end

  defp apply_measured_routing(%{intent: nil} = decision, _features), do: decision

  defp apply_measured_routing(%{feature_values: %{routing_arm: :declared}} = decision, _features),
    do: decision

  defp apply_measured_routing(%{candidates: []} = decision, _features), do: decision

  defp apply_measured_routing(decision, features) do
    case RoutingScorer.rank(decision.intent, decision.candidates, features) do
      {:ranked, ranked, replay} ->
        %{
          decision
          | candidates: ranked,
            feature_values: Map.merge(decision.feature_values, replay.feature_values),
            artifact_generation: replay.artifact_generation,
            threshold: replay.threshold,
            scores: replay.scores,
            fallback: replay.fallback,
            reason: :measured_routing
        }

      :fallback ->
        %{decision | feature_values: Map.merge(decision.feature_values, features)}
    end
  end

  # The fleet snapshot used to be taken in the plug, after routing had
  # finished. A strategy that ranks on in-flight depth or predicted wait
  # needs it *before* it orders, and recording one set of states while
  # ranking on another would make the replay a fiction. So it is taken here,
  # once, over the candidates that survived the filters — including any a
  # cooldown is about to drop, which is exactly the candidate an alternative
  # policy would have wanted to see.
  defp capture_candidate_states(decision, opts, intent) do
    features = Keyword.get(opts, :routing_features, %{})

    states =
      RoutingSnapshot.capture(
        decision.candidates,
        Keyword.get(opts, :required_capabilities, []),
        Keyword.get(opts, :slo_ms),
        input_tokens: Map.get(features, :input_tokens),
        placement: not is_nil(intent) and Map.get(intent, :placement, :off) != :off
      )

    %{decision | candidate_states: states}
  end

  defp observe_system_one(
         %{feature_values: %{qualification: %{subject: "local_model_trial"}}} = decision,
         _intent,
         _opts
       ),
       do: decision

  defp observe_system_one(decision, nil, _opts), do: decision

  defp observe_system_one(decision, intent, opts) do
    SystemOneObserver.apply(
      decision,
      strategy_context(decision, intent, opts)
    )
  rescue
    _ ->
      %{
        decision
        | feature_values: Map.put(decision.feature_values, :system_one_observer_error, "raised")
      }
  catch
    :exit, _ ->
      %{
        decision
        | feature_values: Map.put(decision.feature_values, :system_one_observer_error, "exit")
      }
  end

  defp apply_strategy(
         %{feature_values: %{qualification: %{subject: "local_model_trial"}}} = decision,
         _intent,
         _opts
       ),
       do: decision

  defp apply_strategy(decision, nil, _opts), do: decision
  defp apply_strategy(%{candidates: []} = decision, _intent, _opts), do: decision

  defp apply_strategy(decision, %Intent{strategy: {module, strategy_opts}} = intent, opts) do
    context = strategy_context(decision, intent, opts)

    case run_strategy(module, context, decision.candidates, strategy_opts) do
      {:ranked, ranked, replay} ->
        decision
        |> apply_ranking(intent, ranked)
        |> record_strategy(intent, module, ranked, replay)

      {:fallback, reason} ->
        record_strategy(decision, intent, module, decision.candidates, fallback_replay(reason))
    end
  end

  # A strategy is a boundary in the same sense as a transport or a parse: it
  # is configured code deciding an order, and a bug in it degrades to declared
  # order rather than 500ing a proxied request. Every non-conforming shape is
  # recorded as its own reason so the failure is visible in the decision
  # rather than only in a log line.
  defp run_strategy(module, context, candidates, strategy_opts) do
    case module.rank(context, candidates, strategy_opts) do
      {:ranked, ranked, replay} when is_list(ranked) and is_map(replay) ->
        if permutation?(ranked, candidates),
          do: {:ranked, ranked, replay},
          else: {:fallback, :not_a_permutation}

      # Declining is the contract, not a defect — but it is still recorded,
      # because "the strategy had nothing to say" and "the strategy agreed
      # with declared order" are different answers.
      :fallback ->
        {:fallback, :declined}

      _other ->
        {:fallback, :invalid_return}
    end
  rescue
    exception -> {:fallback, {:raised, exception.__struct__}}
  catch
    # A `rescue` catches only exceptions. `exit/1` and `throw/1` walk straight
    # past it and out of the router, which turns a strategy bug into a 500 on
    # a proxied request — the one thing ADR-0081 decision 2 says a strategy
    # can never do. A `GenServer.call` timeout inside a strategy is an exit,
    # so this is not a hypothetical shape.
    :exit, reason -> {:fallback, {:exited, reason}}
    :throw, value -> {:fallback, {:threw, value}}
  end

  # Order-insensitive and duplicate-sensitive: a ranking that repeated one
  # candidate and dropped another is a filter, not a reordering.
  defp permutation?(ranked, candidates),
    do: length(ranked) == length(candidates) and Enum.sort(ranked) == Enum.sort(candidates)

  # ADR-0081 decision 4: `reason: :strategy` on every decision the strategy
  # ranked, including one ranked back onto declared order — that turn was
  # decided as much as an escalated one, and recording `:declared_order` there
  # made a de-escalation read as an unaccounted target switch. A strategy that
  # declined or fell back never reaches here.
  defp apply_ranking(decision, %Intent{mode: :enforce}, ranked),
    do: %{decision | candidates: ranked, reason: :strategy}

  defp apply_ranking(decision, _intent, _ranked), do: decision

  defp record_strategy(decision, intent, module, ranked, replay) do
    strategy = %{
      module: inspect(module),
      mode: intent.mode,
      replay: replay,
      ranked: ranked,
      # Set once the dispatched head is known, at the end of route/2.
      agrees: false
    }

    %{decision | strategy: strategy}
  end

  defp fallback_replay(reason) do
    %{
      strategy: nil,
      version: nil,
      feature_values: %{},
      scores: [],
      verdict: nil,
      fallback: reason
    }
  end

  # ADR-0088: a tier must never be lowered by nobody. Under
  # `requested_tier: :hint` the floor never filters, so the whole pool reaches
  # the strategy — safe exactly as long as the strategy *decides*. When it
  # does not (a cold classifier cache, a failed judge, a non-conforming
  # return), declared order dispatches whatever heads the pool, which for a
  # frontier request is the efficient tier, chosen by nobody.
  #
  # A replay states this about itself: `fallback` is nil when the strategy
  # decided and a reason otherwise. So the floor is reinstated on exactly the
  # decisions nobody made.
  #
  # `reason` and the recorded `strategy` map stay untouched — a strategy that
  # ranked is still what ran. Only the *candidates* change, and
  # `constraints.floor_reinstated` says why. A `:floor` intent never reaches
  # here; its floor applied before the strategy ran.
  defp reinstate_floor(
         %{
           constraints: %{
             requested_tier: :hint,
             requested_class: requested,
             capability: declared,
             capability_source: source
           },
           strategy: %{replay: replay}
         } = decision
       )
       when is_map(replay) do
    case Map.get(replay, :fallback) do
      nil ->
        decision

      fallback ->
        apply_reinstated_floor(decision, capability_floor(declared, requested, source), fallback)
    end
  end

  defp reinstate_floor(decision), do: decision

  # ADR-0083 decision 1, deliberately the same shape as
  # `Ixway.Gateway.Intent.capability_floor/3`, which the `:floor` path applies
  # before the strategy runs: the requested model's class *raises* the floor
  # and never lowers it, and names itself as the source only where it did.
  #
  # Neither half changes the filter — every candidate already cleared the
  # intent's class — but taking the lower would claim a floor the client never
  # supplied. `Ixway.Gateway.Capability.class_order/0` is the authority on
  # which class outranks which, so this reads it rather than copying it.
  defp capability_floor(declared, requested, source) do
    order = Capability.class_order()

    if class_rank(order, requested) > class_rank(order, declared),
      do: {requested, :requested_model},
      else: {declared, source}
  end

  defp class_rank(order, class), do: Enum.find_index(order, &(&1 == class))

  defp apply_reinstated_floor(decision, {floor, source}, fallback) do
    {kept, dropped} =
      Enum.split_with(decision.candidates, fn %{backend: backend, model: model} ->
        Capability.class_at_least?(backend, model, floor)
      end)

    %{
      decision
      | candidates: kept,
        excluded:
          decision.excluded ++
            Enum.map(dropped, &%{target: &1, reason: {:capability_class, floor}}),
        constraints:
          Map.merge(decision.constraints, %{
            capability: floor,
            capability_source: source,
            floor_reinstated: floor_reason(fallback)
          })
    }
  end

  # The constraints map is serialized into the trace verbatim, and a replay's
  # `fallback` is the strategy's own term — `{:raised, Module}` and
  # `{:exited, reason}` are tuples, which Jason has no encoder for.
  defp floor_reason(fallback) when is_atom(fallback) or is_binary(fallback), do: fallback
  defp floor_reason(fallback), do: inspect(fallback)

  defp record_agreement(%{strategy: nil} = decision, _selected), do: decision

  defp record_agreement(%{strategy: strategy} = decision, selected) do
    agrees = match?([^selected | _rest], strategy.ranked)
    %{decision | strategy: %{strategy | agrees: agrees}}
  end

  # Everything here is on-path: values the router already resolved, ETS reads
  # it already makes, and the bytes the client just sent. Nothing reaches
  # Postgres or an Nx serving, and the two iron rules apply to a strategy
  # exactly as they apply to the router that calls it.
  defp strategy_context(decision, intent, opts) do
    %{
      requested_model: decision.requested_model,
      intent: intent,
      constraints: decision.constraints,
      dialect: Keyword.get(opts, :dialect),
      session_id: Keyword.get(opts, :session_id),
      # The authenticating key's `role`, or nil for an ordinary client key —
      # already on the ETS-warmed record the plug authenticated against, so
      # this costs nothing. A strategy that makes its own gateway call needs
      # it to refuse to rank that call (ADR-0089): the judge request is a
      # proxied request too, and classifying it recurses.
      key_role: Keyword.get(opts, :key_role),
      virtual_key_id: Keyword.get(opts, :virtual_key_id),
      request: Keyword.get(opts, :routing_features, %{}),
      parsed_body: Keyword.get(opts, :parsed_body),
      candidate_states: decision.candidate_states,
      # Bounded and content-free: the parsed `x-ixway-task` label and the
      # agent signal, never a raw header value (`TaskIntent.signals/4`).
      task_signals: Keyword.get(opts, :task_signals),
      # A preview or quote resolves without paid work: a strategy that can
      # call a judge while the client waits must not, here (ADR-0287).
      preview: Keyword.get(opts, :preview, false) == true,
      project_id: Keyword.get(opts, :project_id),
      # A thunk, not a map: two `PricingTable.resolve/4` lookups per candidate
      # on every intent-routed request is real hot-path work, and no shipped
      # strategy reads a price. The candidates are captured here, so the map a
      # strategy forces is the one it was ranking.
      prices: fn -> candidate_prices(decision.candidates) end
    }
  end

  defp candidate_prices(candidates) do
    at = DateTime.utc_now()
    Map.new(candidates, &{&1, target_price(&1, at)})
  end

  defp target_price(%{backend: backend_id, model: model}, at) do
    with {:ok, %{usd_per_million: input}} <- PricingTable.resolve(model, "input", at, backend_id),
         {:ok, %{usd_per_million: output}} <-
           PricingTable.resolve(model, "output", at, backend_id) do
      %{input_per_mtok: input, output_per_mtok: output}
    else
      :unpriced -> nil
    end
  end

  # A cooldown is a preference for a healthy sibling, not admission control
  # (ADR-0172). While another candidate can serve, a cooling backend is
  # excluded and the exclusion recorded. When *every* candidate is cooling —
  # the whole of a single-backend route after one pre-first-byte failure —
  # they are all kept, soonest to recover first, and the override is
  # recorded in `feature_values`. Refusing instead turned one upstream
  # hiccup into fifteen seconds of synthesized 503s for every request on the
  # route, while a probe would have relayed the upstream's own answer (or its
  # recovery) and re-armed the cooldown itself on failure.
  defp apply_cooldowns(decision) do
    {cooled, available} =
      Enum.split_with(decision.candidates, fn %{backend: id} -> Registry.cooled_down?(id) end)

    case available do
      [] when cooled != [] ->
        probes = Enum.sort_by(cooled, fn %{backend: id} -> Registry.cooldown_remaining_ms(id) end)

        %{
          decision
          | candidates: probes,
            feature_values:
              Map.put(
                decision.feature_values,
                :cooldown_overridden,
                Enum.map(probes, & &1.backend)
              )
        }

      _available ->
        %{
          decision
          | candidates: available,
            excluded: decision.excluded ++ Enum.map(cooled, &%{target: &1, reason: :cooldown})
        }
    end
  end

  defp pin_decision(decision, intent, opts) do
    if opts[:preview],
      do: preview_pin(decision, intent, opts[:session_id]),
      else: apply_intent_pin(decision, intent, opts[:session_id])
  end

  defp preview_pin(decision, %{pin: true} = intent, session) when not is_nil(session) do
    target =
      case IntentSessions.lookup(session, decision.intent, pin_scope(decision, intent)) do
        {:ok, target} -> target
        :none -> CodexAccounts.affinity(Fallback.primary_targets(intent), session)
      end

    if target in decision.candidates,
      do: %{decision | candidates: [target | List.delete(decision.candidates, target)]},
      else: decision
  end

  defp preview_pin(decision, _, _), do: decision

  defp apply_intent_pin(%{intent: nil} = decision, _intent, _session_id), do: decision
  defp apply_intent_pin(decision, _intent, nil), do: decision
  defp apply_intent_pin(%{candidates: []} = decision, _intent, _session_id), do: decision

  # A pin moves a session's first-chosen target to the head on every later
  # request, which is exactly what a per-turn strategy cannot see past. Both
  # are legitimate; which one wins is the operator's declaration, not ours.
  defp apply_intent_pin(decision, %Intent{pin: false}, _session_id), do: decision

  defp apply_intent_pin(decision, intent, session_id) do
    scope = pin_scope(decision, intent)

    {pin_status, pinned} =
      IntentSessions.resolve(session_id, decision.intent, scope, fn ->
        CodexAccounts.affinity(Fallback.primary_targets(intent), session_id) ||
          hd(decision.candidates)
      end)

    decision = %{
      decision
      | feature_values:
          Map.put(decision.feature_values, :intent_pin, pin_record(pin_status, pinned, scope))
    }

    if pinned in decision.candidates do
      reason = if pinned == hd(decision.candidates), do: decision.reason, else: :session_pin

      %{
        decision
        | candidates: [pinned | List.delete(decision.candidates, pinned)],
          reason: reason
      }
    else
      %{decision | reason: :pinned_target_unavailable, fallback: %{pinned_target: pinned}}
    end
  end

  defp pin_record(status, target, nil), do: %{status: status, target: target}
  defp pin_record(status, target, scope), do: %{status: status, target: target, scope: scope}

  # A strategy partitions the session pin only by deciding under enforcement
  # (`Ixway.Gateway.Routing.Strategy`, `pin_scope`). Shadow dispatches
  # declared order, so its pin must be the one declared order would take;
  # a fallback decided nothing, so it has no scope to claim. The mode is the
  # one the decision recorded, not the caller's intent: an observe-only key
  # shadows the strategy, and a quote commit is handed the unshadowed
  # intent. The label is bounded here as well as by the strategy: it becomes
  # part of an ETS key.
  @max_pin_scope 64

  defp pin_scope(%{strategy: %{mode: :enforce, replay: replay}}, _intent) when is_map(replay) do
    case replay do
      %{pin_scope: scope, fallback: nil}
      when is_binary(scope) and byte_size(scope) in 1..@max_pin_scope ->
        scope

      _unscoped ->
        nil
    end
  end

  defp pin_scope(_decision, _intent), do: nil
end
