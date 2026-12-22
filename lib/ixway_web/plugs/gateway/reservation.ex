defmodule IxwayWeb.Plugs.Gateway.Reservation do
  @moduledoc """
  Owns one dispatch reservation, including queueing and reauthorization.

  The dispatch slot and in-flight entry end with this attempt. Physical
  work has a separate lifetime when the engine's completion is uncertain.
  """

  alias Ixway.Economics.Quotes
  alias Ixway.Egress
  alias Ixway.Gateway.Backend
  alias Ixway.Gateway.Budget
  alias Ixway.Gateway.Capability
  alias Ixway.Gateway.Dispatch
  alias Ixway.Gateway.InFlight
  alias Ixway.Gateway.Intent
  alias Ixway.Gateway.PassthroughBasis
  alias Ixway.Gateway.ProfileAccess
  alias Ixway.Gateway.Qualification.Contract
  alias Ixway.Gateway.Qualification.Work
  alias Ixway.Gateway.Registry
  alias Ixway.Gateway.Router
  alias Ixway.Gateway.RoutingDecision
  alias Ixway.Gateway.Subscription
  alias Ixway.Gateway.SubscriptionPool
  alias Ixway.Intelligence.Connections
  alias Ixway.Pricing.Basis
  alias IxwayWeb.Plugs.Gateway.Ingress
  alias IxwayWeb.Plugs.Gateway.Qualification
  alias IxwayWeb.Plugs.Gateway.Response
  alias IxwayWeb.Plugs.Gateway.Upstream

  @registered_intent_origins ~w(intent mapped_intent key_default_intent principal_default_intent unit_default_intent project_default_intent)a

  @doc "Rechecks the key, pool, deployment, quote and physical authority before serving a cache hit."
  @spec replay_authorized?(
          context :: map(),
          backend :: Backend.t(),
          target :: RoutingDecision.target()
        ) :: boolean()
  def replay_authorized?(context, backend, target) do
    still_authorized?(context) and personal_pool_access?(context, target) and
      deployment_current?(backend, target, context) and
      Quotes.current?(context.decision, context.key) and
      Qualification.check_attempt(context, backend, target) == :ok
  end

  @doc "Builds the request and key identity exposed to the in-flight monitor."
  @spec in_flight_entry(
          context :: map(),
          backend :: Backend.t(),
          target :: RoutingDecision.target()
        ) :: map()
  def in_flight_entry(context, backend, target) do
    %{
      request_id: context.request_id,
      # `Ingress.resolve_session/2` always returns a map and always sets `:id` — it
      # generates one when the client asserts nothing — so this is never nil
      # and a guard pretending otherwise is dead code that hides the invariant.
      session_id: context.session.id,
      requested_model: context.model,
      resolved_model: target.model,
      backend_id: backend.id,
      # Lets a viewer's live page show only the requests on its own keys.
      virtual_key_id: context.key && context.key.id,
      stream: context.stream,
      input_tokens: context.input_tokens,
      max_output_tokens: context.output_cap,
      started_at: context.requested_at
    }
  end

  @doc "Acquires and releases one dispatch slot and returns the updated context with the egress outcome."
  @spec execute(
          context :: map(),
          backend :: Backend.t(),
          target :: RoutingDecision.target(),
          rest :: [RoutingDecision.target()],
          request :: Egress.Request.t(),
          egress :: module()
        ) :: {map(), tuple()}
  def execute(context, backend, target, rest, egress_request, egress_module) do
    priority = Ingress.priority(context.conn)
    # Try alternative targets before waiting. Only the final eligible target
    # may consume the bounded queue deadline; retries cannot multiply it.
    wait = dispatch_wait(context, rest)

    capacity_key = Backend.capacity_key(backend)

    case Dispatch.acquire(capacity_key, priority, wait) do
      {:ok, capacity_lease, queued_ms} ->
        # Observe dispatch, not entry into a potentially long wait queue.
        previous_depth = context.inflight_at_dispatch
        context = %{context | inflight_at_dispatch: InFlight.depth(backend.id)}

        lease =
          InFlight.checkout(backend.id, in_flight_entry(context, backend, target), target.model)

        features =
          context.decision.feature_values
          |> Map.drop([
            :subscription_cost_basis,
            :subscription_backend,
            :subscription_quota_observed_at,
            :subscription_quota_source,
            :codex_account_id,
            :codex_account_revision,
            :codex_quota_checked_at,
            :codex_cost_basis
            | PassthroughBasis.keys()
          ])
          |> Map.put(:dispatch_queue_ms, queued_ms)
          |> Map.put(:dispatch_reservation, %{
            capacity_key: capacity_key,
            configured: not is_nil(Dispatch.policy(capacity_key)),
            state: Dispatch.snapshot(capacity_key)
          })

        context = %{context | decision: %{context.decision | feature_values: features}}

        resource_facts =
          if Backend.local?(backend),
            do: %{
              cost_model: dispatch_resource_cost_model(backend),
              # Permits do not prove exclusive physical allocation throughout
              # the interval: direct clients and policy edits can cause overlap.
              # Resource-window estimates remain available in Fleet.
              ledger_basis_complete: false
            }

        {outcome, account_evidence} =
          try do
            execute_reserved(
              context,
              backend,
              target,
              egress_request,
              egress_module,
              priority,
              queued_ms
            )
          after
            InFlight.checkin(lease)
            Dispatch.release(capacity_lease)
          end

        context = %{
          context
          | decision: %{
              context.decision
              | feature_values: Map.merge(context.decision.feature_values, account_evidence)
            }
        }

        context = restore_unattempted_depth(context, previous_depth, outcome)
        context = record_codex_credit_attempt(context, target, outcome, account_evidence)
        {record_local_resource_attempt(context, backend, resource_facts, outcome), outcome}

      {:error, reason} ->
        {context, {:capacity_error, reason}}
    end
  end

  defp record_codex_credit_attempt(context, target, outcome, %{
         codex_cost_basis: :codex_purchased_credits
       }) do
    usage =
      case outcome do
        {kind, _, %Egress.Result{} = result} when kind in [:ok, :upstream_error] ->
          Response.source_usage(context, result)

        _ ->
          nil
      end

    entry = %{target: target, usage: usage}

    update_in(context.decision.feature_values, fn features ->
      Map.update(features, :codex_credit_attempts, [entry], &(&1 ++ [entry]))
    end)
  end

  defp record_codex_credit_attempt(context, _target, _outcome, _evidence), do: context

  # A reserved attempt can still be refused before opening an upstream socket.
  # Keep the last actual dispatch's depth, or nil if none reached a backend.
  defp restore_unattempted_depth(context, previous_depth, {kind, _})
       when kind in [:auth_error, :capacity_error],
       do: %{context | inflight_at_dispatch: previous_depth}

  defp restore_unattempted_depth(context, _previous_depth, _outcome), do: context

  defp execute_reserved(context, backend, target, request, module, priority, queued_ms) do
    cond do
      not personal_pool_access?(context, target) ->
        {{:capacity_error, :authorization_changed}, %{}}

      Qualification.recheck(context, backend, target) != :ok ->
        {{:capacity_error, :qualification_changed}, %{}}

      not deployment_current?(backend, target, context) ->
        {{:capacity_error, :deployment_changed}, %{}}

      not Quotes.current?(context.decision, context.key) ->
        {{:capacity_error, :stale_quote}, %{}}

      reconsideration_deadline_elapsed?(context) ->
        {{:capacity_error, :request_deadline}, %{}}

      dispatch_authorized?(context, queued_ms) ->
        execute_with_physical_resource(context, backend, target, request, module, priority)

      true ->
        {{:capacity_error, :authorization_changed}, %{}}
    end
  end

  defp execute_with_physical_resource(context, backend, target, request, module, priority) do
    case Work.acquire(backend, context) do
      {:ok, lease} ->
        try do
          {outcome, evidence} =
            Upstream.execute(context, backend, target, request, module, priority)

          physical = Work.finish(lease, outcome, context.stream, context.dialect_id)

          evidence =
            if physical, do: Map.put(evidence, :physical_resource, physical), else: evidence

          {outcome, qualification_treatment_evidence(evidence, context)}
        rescue
          error ->
            Work.finish(lease, {:error, :caller_failure}, context.stream, context.dialect_id)
            reraise error, __STACKTRACE__
        catch
          kind, reason ->
            Work.finish(lease, {:error, :caller_failure}, context.stream, context.dialect_id)
            :erlang.raise(kind, reason, __STACKTRACE__)
        end

      {:error, reason} ->
        physical = %{
          resource_key: Backend.capacity_key(backend),
          reason: reason,
          engine_release: :not_dispatched,
          custody: :unavailable
        }

        {{:capacity_error, {:physical_resource, reason}}, %{physical_resource: physical}}
    end
  end

  defp qualification_treatment_evidence(evidence, %{key: %{status: "qualified"}} = context) do
    if is_binary(context.qualification_forwarded_digest),
      do:
        Map.put(evidence, :qualification_treatment, %{
          request_digest: Contract.request_digest(context.parsed),
          forwarded_digest: context.qualification_forwarded_digest
        }),
      else: evidence
  end

  defp qualification_treatment_evidence(evidence, _context), do: evidence

  # Deferred local replay follows a completed cloud round trip even when its
  # permit is immediately available. Authority can have changed during that wait.
  defp dispatch_authorized?(context, 0),
    do: not Map.get(context, :local_reconsidered, false) or still_authorized?(context)

  defp dispatch_authorized?(context, _queued_ms), do: still_authorized?(context)

  defp deployment_current?(selected, target, context) do
    case Registry.dispatch_backend(selected.id) do
      {:ok, current} ->
        request = %{
          input_tokens: context.input_tokens,
          max_output_tokens: context.output_cap || 0
        }

        Router.deployment_exclusion(current, target, request) == nil and
          Enum.all?(
            context.required_capabilities,
            &Capability.supports?(current.id, target.model, &1)
          ) and
          current_class_ok?(context, target) and
          current_route_ok?(context, current, target) and
          Upstream.deployment_identity(current) == Upstream.deployment_identity(selected) and
          Map.get(current, :forwarding) == Map.get(selected, :forwarding)

      :error ->
        false
    end
  end

  defp current_route_ok?(
         %{
           decision: %{requested_model: "ixway-intelligence/" <> _ = selector},
           auth_mode: :internal,
           key: key
         },
         backend,
         target
       ) do
    Connections.target(selector, key.role) == {:ok, target} and
      Backend.serves?(backend, target.model)
  end

  defp current_route_ok?(%{decision: %{resolved_via: :explicit}}, backend, target),
    do: Backend.serves?(backend, target.model)

  defp current_route_ok?(%{decision: %{resolved_via: :alias} = decision}, backend, target) do
    case Registry.model_alias(decision.requested_model) do
      {:ok, model_alias} ->
        target in model_alias.targets and
          (model_alias.residency != :local_only or Backend.local?(backend))

      :error ->
        false
    end
  end

  defp current_route_ok?(
         %{decision: %{resolved_via: origin} = decision} = context,
         _backend,
         target
       )
       when origin in @registered_intent_origins do
    case Registry.intent(decision.intent) do
      {:ok, intent} ->
        constraints =
          Intent.constraints(intent, decision.constraints, context.required_capabilities)

        target in intent.targets and Router.intent_exclusion(target, constraints) == nil

      :error ->
        false
    end
  end

  defp current_route_ok?(_context, _backend, _target), do: true

  # Physical work belongs to the deployment and host budget used by EACH
  # attempt. A later fallback or topology edit cannot rewrite that evidence.
  defp record_local_resource_attempt(context, _backend, _resource_facts, {:capacity_error, _}),
    do: context

  defp record_local_resource_attempt(context, _backend, _resource_facts, {:auth_error, _}),
    do: context

  defp record_local_resource_attempt(context, backend, resource_facts, outcome) do
    if Backend.local?(backend) do
      usage = context.decision.feature_values.local_resource_usage
      interval = local_resource_interval(backend, resource_facts, outcome)

      usage =
        if length(usage.intervals) < 16,
          do: %{usage | intervals: usage.intervals ++ [interval]},
          else: %{usage | complete: false}

      features = Map.put(context.decision.feature_values, :local_resource_usage, usage)
      %{context | decision: %{context.decision | feature_values: features}}
    else
      context
    end
  end

  defp local_resource_interval(backend, resource_facts, outcome) do
    {started_at, completed_at} =
      case outcome do
        {kind, _, %Egress.Result{} = result} when kind in [:ok, :upstream_error] ->
          {iso_time(result.upstream_started_at), iso_time(result.completed_at)}

        _ ->
          {nil, nil}
      end

    %{
      backend_id: backend.id,
      resource_key: Backend.capacity_key(backend),
      cost_model: resource_facts.cost_model,
      local_token_default: is_nil(resource_facts.cost_model) and Basis.local_tokens?(backend),
      ledger_basis_complete: resource_facts.ledger_basis_complete,
      upstream_started_at: started_at,
      completed_at: completed_at
    }
  end

  defp dispatch_resource_cost_model(%{cost_model: model}) when is_map(model), do: model

  defp dispatch_resource_cost_model(backend),
    do: Registry.resource_cost_model(Backend.capacity_key(backend))

  defp iso_time(%DateTime{} = time), do: DateTime.to_iso8601(time)
  defp iso_time(_), do: nil

  defp current_class_ok?(context, target) do
    case Map.get(context.decision.constraints, :capability) do
      class when class in [:light, :standard, :frontier] ->
        Capability.class_at_least?(target.backend, target.model, class)

      _ ->
        true
    end
  end

  defp dispatch_wait(context, [_ | _] = rest) do
    if Enum.any?(rest, &dispatch_alternative?(&1, context)),
      do: 0,
      else: dispatch_wait(context, [])
  end

  defp dispatch_wait(context, []) do
    hint = Map.get(context, :dispatch_wait_ms)

    if is_integer(context.slo_ms) do
      remaining =
        max(
          context.slo_ms - DateTime.diff(DateTime.utc_now(), context.requested_at, :millisecond),
          0
        )

      min(hint || remaining, remaining)
    else
      hint
    end
  end

  defp reconsideration_deadline_elapsed?(context) do
    Map.get(context, :local_reconsidered, false) and is_integer(context.slo_ms) and
      DateTime.diff(DateTime.utc_now(), context.requested_at, :millisecond) >= context.slo_ms
  end

  @doc "Checks whether a target remains eligible for a bounded retry after an account refusal."
  @spec dispatch_alternative?(target :: RoutingDecision.target(), context :: map()) :: boolean()
  def dispatch_alternative?(target, context) do
    priority = Ingress.priority(context.conn)

    personal_pool_access?(context, target) and dispatch_alternative?(target, context, priority)
  end

  defp dispatch_alternative?(target, context, priority) do
    case Registry.dispatch_backend(target.backend) do
      {:ok, %{subscription: config} = backend} when is_map(config) ->
        SubscriptionPool.authorize(backend, context.key.id) == :ok and
          Backend.serves?(backend, target.model) and
          match?({:ok, _}, Subscription.authorize(backend, priority))

      {:ok, %{codex_account_id: id}} when is_binary(id) ->
        SubscriptionPool.authorize_target(target, context.key.id) == :ok and
          match?({:ok, _, _}, Upstream.authorize_codex(id, context, target, priority))

      {:ok, _} ->
        true

      _ ->
        false
    end
  end

  defp personal_pool_access?(context, target) do
    ProfileAccess.authorize_pool(context.decision.intent, context.key.id) == :ok and
      ProfileAccess.authorize_target_id(target, context.key.id) == :ok and
      SubscriptionPool.authorize_model(context.decision.intent, target) == :ok
  end

  defp still_authorized?(context) do
    case Ingress.authenticate(context.conn) do
      {:ok, key, _mode, _token} ->
        key.id == context.key.id and
          ProfileAccess.authorize(key, %{
            intent: context.decision.intent && %{name: context.decision.intent}
          }) == :ok and
          Budget.check(
            key,
            Budget.estimate_decision_micro(
              context.decision,
              context.raw_body,
              context.output_cap
            )
          ) == :ok

      _ ->
        false
    end
  end
end
