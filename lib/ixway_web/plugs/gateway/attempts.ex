defmodule IxwayWeb.Plugs.Gateway.Attempts do
  @moduledoc """
  Runs the ordered candidate loop after economic admission.

  Each attempt returns its latest connection before the next candidate
  can run. Failover ends when provider content reaches the client. The
  loop owns fallback activation, bounded waits and the final outcome.
  """

  import Plug.Conn

  alias Ixway.Egress
  alias Ixway.Egress.ProviderFailure
  alias Ixway.Gateway.Backend
  alias Ixway.Gateway.Capability
  alias Ixway.Gateway.CodexAccounts
  alias Ixway.Gateway.EconomicAdmission
  alias Ixway.Gateway.EnginePressure
  alias Ixway.Gateway.Fallback
  alias Ixway.Gateway.InternalAuth
  alias Ixway.Gateway.LatencyFeatures
  alias Ixway.Gateway.Refusal
  alias Ixway.Gateway.Registry
  alias Ixway.Gateway.Router
  alias Ixway.Gateway.Saturation
  alias Ixway.Gateway.Unreachable
  alias IxwayWeb.Plugs.Gateway.Cache
  alias IxwayWeb.Plugs.Gateway.Ingress
  alias IxwayWeb.Plugs.Gateway.Qualification
  alias IxwayWeb.Plugs.Gateway.Reservation
  alias IxwayWeb.Plugs.Gateway.Response
  alias IxwayWeb.Plugs.Gateway.StoredOwnership
  alias IxwayWeb.Plugs.Gateway.Upstream

  @failover_statuses [429, 500, 502, 503, 504, 529]
  @cooldown_ms 15_000

  # A pooled account refusing is availability, not capacity: see
  # `account_failure/5`. The wait is spent only when no other candidate can
  # serve and the cause is one that lifts on its own; a request that
  # declared a latency SLO never waits past it.
  @account_reasons [:codex_account_unavailable, :subscription_unavailable]
  @account_recheck_wait_ms 10_000
  @account_recheck_poll_ms 250

  @doc "Applies economic admission and runs candidates until a response or terminal refusal."
  @spec dispatch(context :: map()) :: Plug.Conn.t()
  def dispatch(context) do
    features = %{
      priority: Ingress.priority(context.conn),
      inflight:
        context.decision.candidate_states
        |> Enum.map(&(&1["inflight"] || 0))
        |> Enum.max(fn -> 0 end),
      input_tokens: context.input_tokens,
      slo_ms: context.slo_ms
    }

    case EconomicAdmission.decide(features) do
      {:admit, admission} ->
        context = put_economic_admission(context, admission)
        dispatch_candidates(context)

      {:queue, queue_ms, admission} ->
        context =
          context
          |> put_economic_admission(admission)
          |> Map.put(:dispatch_wait_ms, min(queue_ms, 60_000))

        dispatch_candidates(context)

      {:refuse, admission} ->
        context = put_economic_admission(context, admission)
        message = "request refused by the accepted economic-admission policy"

        conn =
          Response.error_reply(
            context.conn,
            context.dialect,
            :permission_error,
            message,
            context.request_id
          )

        Response.settle_gateway_error(context, conn, 403, [], message)
    end
  end

  defp put_economic_admission(context, admission) do
    %{context | decision: %{context.decision | economic_admission: admission}}
  end

  ## Candidate attempt loop — failover is pre-first-byte only.

  defp dispatch_candidates(context) do
    {candidates, skipped_rev} =
      stored_state_candidates(context, Fallback.primary_candidates(context.decision))

    # Held aside, not recorded as attempts: a request its first native
    # candidate serves is not a failover. They join the trace only when no
    # candidate served, where `Unreachable` names the limit from them.
    context = Map.put(context, :stored_state_skipped, Enum.reverse(skipped_rev))

    case admit_stored(context, candidates) do
      :ok -> attempt_candidates(context, candidates, [], nil)
      {:refused, conn} -> conn
    end
  end

  # Before any candidate, so failover, fallback and retries are all behind it.
  # With no candidate that could continue stored state the ordinary answer
  # stands, whoever owns the id: a different one would say the id exists.
  defp admit_stored(_context, []), do: :ok
  defp admit_stored(context, _candidates), do: StoredOwnership.admit(context)

  # A request continuing provider-stored context is served only by a native
  # Responses path. The candidates that cannot serve it are passed over before
  # the loop starts, so diversion, the dispatch wait and the capacity checks
  # never count one of them as somewhere else to go: a busy native backend
  # queues as it would with no fallback, rather than being diverted to a
  # candidate that is then skipped. `Upstream.prepare/4` holds the same
  # line for a target that enters later (a fallback activation).
  defp stored_state_candidates(context, candidates) do
    if Upstream.stored_state?(context) do
      {kept, skipped_rev} = Enum.reduce(candidates, {[], []}, &keep_stored_state(context, &1, &2))
      {Enum.reverse(kept), skipped_rev}
    else
      {candidates, []}
    end
  end

  defp keep_stored_state(context, target, {kept, skipped_rev}) do
    case Upstream.stored_state_skip(context, target) do
      nil -> {[target | kept], skipped_rev}
      reason -> {kept, [%{target: target, outcome: {:skipped, reason}} | skipped_rev]}
    end
  end

  defp attempt_candidates(context, [], attempts_rev, last_error) do
    deferred = Map.get(context, :deferred_locals, [])

    if deferred != [] and not Map.get(context, :local_reconsidered, false) do
      features = Map.put(context.decision.feature_values, :local_reconsideration, deferred)

      context =
        context
        |> Map.put(:deferred_locals, [])
        |> Map.put(:local_reconsidered, true)
        |> Map.put(:decision, %{context.decision | feature_values: features})

      attempt_candidates(context, deferred, attempts_rev, last_error)
    else
      finish_candidates(context, attempts_rev, last_error)
    end
  end

  defp attempt_candidates(context, [target | rest], attempts_rev, last_error) do
    case Registry.dispatch_backend(target.backend) do
      {:ok, backend} ->
        attempt_candidate(context, backend, target, rest, attempts_rev, last_error)

      :error ->
        attempt_candidates(
          context,
          rest,
          [%{target: target, outcome: {:skipped, :deployment_removed}} | attempts_rev],
          last_error
        )
    end
  end

  defp finish_candidates(context, attempts_rev, last_error) do
    attempts = Map.get(context, :stored_state_skipped, []) ++ Enum.reverse(attempts_rev)

    # Everything failed before a byte was relayed. Relay the last buffered
    # upstream error byte-exact when we have one; otherwise synthesize.
    case last_error do
      %Egress.Result{} = result ->
        conn = Response.relay_buffered(context.conn, result)
        Response.settle(context, conn, result, attempts, upstream_error_status(result))

      nil ->
        # No attempt ever reached the wire.
        {kind, message} = Unreachable.error(attempts)
        {status, body} = context.dialect.error_body(kind, message, context.request_id)
        conn = Response.json_resp(context.conn, status, body)
        Response.settle_gateway_error(context, conn, status, attempts, message)
    end
  end

  defp attempt_candidate(context, backend, target, rest, attempts_rev, last_error) do
    # Once per candidate, both of them. `Saturation.check/2` *mutates* the
    # hysteresis latch, so asking twice advances the state machine twice for
    # one routing decision, and the two answers can disagree across a
    # concurrent completion.
    missing = missing_capability(backend, target, context)

    # The model's own cap first (ADR-0272): a model at its cap is diverted
    # exactly as a backend at `max_parallel` is.
    saturation =
      case Saturation.check_model(backend, target.model) do
        :available ->
          Saturation.check(
            backend,
            context.slo_ms,
            LatencyFeatures.capture(backend.id, context.input_tokens)
          )

        model_saturated ->
          model_saturated
      end

    {engine_verdict, engine_fact} = engine_pressure(context, backend)
    context = record_engine_pressure(context, target, engine_fact)
    diversion = diversion_preference(context, rest, saturation, engine_verdict, engine_fact)

    case candidate_outcome(context, backend, target, missing, diversion) do
      :execute ->
        execute_attempt(context, backend, target, rest, attempts_rev, last_error)

      {:skip, outcome} ->
        attempt_candidates(
          context,
          rest,
          [%{target: target, outcome: outcome} | attempts_rev],
          last_error
        )

      {:defer, outcome} ->
        attempt_candidates(
          defer_local(context, backend, target),
          rest,
          [%{target: target, outcome: outcome} | attempts_rev],
          last_error
        )
    end
  end

  defp candidate_outcome(context, backend, target, missing, diversion) do
    cond do
      reconsidered_cooldown?(context, backend) ->
        {:skip, {:skipped, :cooldown}}

      deployment_unavailable?(context, backend, target) ->
        {:skip, {:skipped, :deployment_unavailable}}

      # Skipped whether or not an alternative exists: unlike saturation, where
      # queueing beats failing, sending a tool-calling request to a model that
      # rejects the field just fails slower and with a worse message.
      missing != nil ->
        {:skip, {:incapable, missing}}

      # Diversion is a routing preference, not admission control, so a
      # saturated backend is skipped only when there is somewhere else to go.
      # With no alternative, queueing locally beats failing the request.
      diversion != nil ->
        {:defer, diversion}

      context.kind == :count_tokens and not count_tokens_supported?(context, backend) ->
        # Absent beats wrong: local backends
        # without a count endpoint 404 and the client estimates locally.
        {:skip, :no_count_tokens_support}

      true ->
        :execute
    end
  end

  # Every Gemini-wire backend answers `:countTokens`; the flag is for the
  # Anthropic-shaped endpoints a local server may not have.
  defp count_tokens_supported?(%{dialect_id: :gemini}, backend), do: Backend.gemini_wire?(backend)
  defp count_tokens_supported?(_context, backend), do: backend.supports_count_tokens

  defp reconsidered_cooldown?(context, backend),
    do: Map.get(context, :local_reconsidered, false) and Registry.cooled_down?(backend.id)

  defp deployment_unavailable?(context, backend, target) do
    Router.deployment_exclusion(backend, target, %{
      input_tokens: context.input_tokens,
      max_output_tokens: context.output_cap || 0
    }) != nil
  end

  defp diversion_preference(context, rest, saturation, engine_verdict, engine_fact) do
    if rest != [] and not Map.get(context, :local_reconsidered, false),
      do: preference_outcome(saturation, engine_verdict, engine_fact),
      else: nil
  end

  defp preference_outcome(:available, :available, _engine_fact), do: nil

  defp preference_outcome(:available, :engine_pressure, engine_fact),
    do: {:engine_pressure, engine_fact}

  defp preference_outcome(saturation, _engine_verdict, _engine_fact),
    do: divert_outcome(saturation)

  defp defer_local(context, backend, target) do
    placement = Map.get(context.decision.feature_values, :replica_placement, %{})

    if placement["mode"] == "enforce" and placement["local_first"] == true and
         Backend.local?(backend),
       do: Map.update(context, :deferred_locals, [target], &Enum.uniq(&1 ++ [target])),
       else: context
  end

  defp deferred_local?(context),
    do:
      Map.get(context, :deferred_locals, []) != [] and
        not Map.get(context, :local_reconsidered, false)

  defp engine_pressure(context, backend) do
    placement = Map.get(context.decision.feature_values, :replica_placement, %{})

    if placement["mode"] == "enforce" and placement["local_first"] == true and
         Backend.local?(backend),
       do: EnginePressure.check(backend),
       else: {:available, nil}
  end

  defp record_engine_pressure(context, _target, nil), do: context

  defp record_engine_pressure(context, target, fact) do
    evidence = Map.put(fact, "target", target)

    features =
      Map.update(
        context.decision.feature_values,
        :engine_pressure_checks,
        [evidence],
        &(&1 ++ [evidence])
      )

    %{context | decision: %{context.decision | feature_values: features}}
  end

  defp missing_capability(backend, target, context) do
    Enum.find(
      context.required_capabilities,
      &(not Capability.supports?(backend.id, target.model, &1))
    )
  end

  # Takes the already-computed verdict rather than re-asking. There is
  # deliberately no `:available` clause: the caller's guard excludes it, and
  # the compiler now enforces that rather than a comment asking for it.
  defp divert_outcome({:saturated, depth, limit}), do: {:diverted, depth, limit}
  defp divert_outcome({:slo_breach, predicted, slo}), do: {:diverted_slo, predicted, slo}
  defp divert_outcome({:model_saturated, depth, limit}), do: {:diverted_model, depth, limit}

  # A capability miss is not a health failure: cooling the backend down for
  # one would take a healthy backend out of rotation for every other request
  # too. Only genuine transport/connect failures earn a cooldown.
  defp attempt_failure(_backend, reason)
       when reason in [
              :count_tokens_unsupported,
              :access_programs_require_responses,
              :stored_state_requires_responses
            ],
       do: {:skipped, reason}

  defp attempt_failure(_backend, {:unsupported_translation, _ingress, _egress} = reason),
    do: {:skipped, reason}

  # Our own egress pool being full says nothing about the backend's health —
  # it was never reached. Cooling it here converted saturation at ~51
  # concurrent streams into repeating 15s windows of non-retryable 404s for
  # a backend still serving 50 streams fine.
  defp attempt_failure(_backend, {:pool_saturated, _exception}),
    do: {:pool_saturated, :checkout_timeout}

  defp attempt_failure(_backend, {:provider_overloaded, :server_is_overloaded}),
    do: {:capacity, :provider_overloaded}

  # A credential the request never carried is the operator's problem, not the
  # backend's. `build_request/3` already reports an operator-configured secret
  # that would not resolve this way; a `:client_passthrough` backend can only
  # discover it has nothing to pass through once the egress module asks for a
  # credential, so the same outcome has to be reachable from here or the
  # answer degrades into the exhaustion branch.
  defp attempt_failure(_backend, {:missing_credential, _backend_id, _source} = reason),
    do: {:skipped, reason}

  # A provider build failure is decided before a socket is opened —
  # unresolvable model, rejected provider options, a credential ReqLLM would
  # not accept — so like :pool_saturated above it says nothing about the
  # backend's health and must not cool it. It is also never a capacity
  # problem, so it gets its own answer in `Ixway.Gateway.Unreachable` rather
  # falling into the exhaustion branch.
  defp attempt_failure(_backend, {:http_streaming_failed, {:provider_build_failed, _} = reason}),
    do: {:build_error, reason}

  defp attempt_failure(_backend, {:provider_build_failed, _} = reason),
    do: {:build_error, reason}

  defp attempt_failure(backend, reason) do
    Registry.cooldown(backend.id, @cooldown_ms)
    {:connect_error, reason}
  end

  defp execute_attempt(context, backend, target, rest, attempts_rev, last_error) do
    case Upstream.egress_module(context, backend) do
      {:ok, egress_module} ->
        execute_attempt(context, backend, target, rest, attempts_rev, last_error, egress_module)

      {:skip, reason} ->
        attempt_candidates(
          context,
          rest,
          [%{target: target, outcome: {:skipped, reason}} | attempts_rev],
          last_error
        )
    end
  end

  defp execute_attempt(
         context,
         backend,
         target,
         rest,
         attempts_rev,
         last_error,
         egress_module
       ) do
    case Qualification.check_attempt(context, backend, target) do
      :ok ->
        execute_current_attempt(
          context,
          backend,
          target,
          rest,
          attempts_rev,
          last_error,
          egress_module
        )

      {:error, reason} ->
        capacity_failure(context, target, rest, attempts_rev, last_error, reason)
    end
  end

  defp execute_current_attempt(
         context,
         backend,
         target,
         rest,
         attempts_rev,
         last_error,
         egress_module
       ) do
    {context, cached} = Cache.lookup(context, backend, target)

    if cached do
      if Reservation.replay_authorized?(context, backend, target) do
        Cache.serve(context, target, cached, attempts_rev)
      else
        capacity_failure(context, target, rest, attempts_rev, last_error, :authorization_changed)
      end
    else
      execute_uncached_attempt(
        context,
        backend,
        target,
        rest,
        attempts_rev,
        last_error,
        egress_module
      )
    end
  end

  defp execute_uncached_attempt(
         context,
         backend,
         target,
         rest,
         attempts_rev,
         last_error,
         egress_module
       ) do
    case Upstream.prepare(context, backend, target, egress_module) do
      {:ok, context, egress_request} ->
        # The lease spans the upstream call and nothing else. Holding it across
        # the failover recursion below would count a finished request against
        # backend A while backend B is being tried.
        # The identity a page needs to paint this request while it is still
        # running. Built here because this is the moment the request becomes
        # real to the fleet, and released — announced closed — whether it
        # settles or the client vanishes mid-relay.
        {context, outcome} =
          Reservation.execute(context, backend, target, rest, egress_request, egress_module)

        handle_attempt_outcome(outcome, context, backend, target, rest, attempts_rev, last_error)

      {:error, reason} when reason in [:codex_account_unavailable, :subscription_unavailable] ->
        capacity_failure(context, target, rest, attempts_rev, last_error, reason)

      {:error, reason} ->
        attempt_candidates(
          context,
          rest,
          [%{target: target, outcome: {:skipped, reason}} | attempts_rev],
          last_error
        )
    end
  end

  defp handle_attempt_outcome(outcome, context, backend, target, rest, attempts_rev, last_error) do
    case outcome do
      {:auth_error, reason} ->
        attempt_candidates(
          context,
          rest,
          [%{target: target, outcome: {:skipped, reason}} | attempts_rev],
          last_error
        )

      {:capacity_error, reason} ->
        capacity_failure(context, target, rest, attempts_rev, last_error, reason)

      {:ok, conn, result} ->
        Cache.store(context, backend, target, result)
        attempts = Enum.reverse([%{target: target, outcome: :relayed} | attempts_rev])
        Response.settle(context, conn, result, attempts, nil)

      {:upstream_error, conn, result} ->
        handle_upstream_error(context, conn, result, target, rest, attempts_rev, last_error)

      {:error, conn, reason} ->
        handle_failed_egress(
          context,
          conn,
          reason,
          backend,
          target,
          rest,
          attempts_rev,
          last_error
        )
    end
  end

  defp handle_failed_egress(
         context,
         conn,
         {:provider_rejected, :cyber_policy},
         _backend,
         target,
         rest,
         attempts_rev,
         _last_error
       ) do
    attempts_rev = [
      %{target: target, outcome: {:provider_rejected, :cyber_policy}} | attempts_rev
    ]

    {context, next, activated?} = activate_fallback(context, :safety, rest, attempts_rev)
    message = "upstream provider refused this request under its cybersecurity policy"

    if activated? do
      {status, body} = context.dialect.error_body(:permission_error, message, context.request_id)

      refusal = %Egress.Result{
        http_status: status,
        headers: [{"content-type", "application/json"}],
        body: Jason.encode!(body),
        origin: :gateway
      }

      attempt_candidates(%{context | conn: conn}, next, attempts_rev, refusal)
    else
      conn =
        Response.error_reply(
          conn,
          context.dialect,
          :permission_error,
          message,
          context.request_id
        )

      Response.settle_gateway_error(context, conn, 403, Enum.reverse(attempts_rev), message)
    end
  end

  # A stopping node's drain reached its deadline before this attempt produced
  # content (ADR-0196). Another candidate would be dispatched from a node that
  # is about to stop, so the client is told to retry — a node that is not
  # stopping will take it — and the refusal is settled like any other.
  defp handle_failed_egress(
         context,
         conn,
         reason,
         _backend,
         target,
         _rest,
         attempts_rev,
         _last_error
       )
       when reason in [
              :gateway_draining,
              :authority_revoked,
              :request_deadline,
              :authority_unavailable
            ] do
    {type, message} = Egress.StreamEnd.cancellation_error(reason)
    conn = Response.error_reply(conn, context.dialect, type, message, context.request_id)
    {status, _body} = context.dialect.error_body(type, message, nil)
    attempts = Enum.reverse([%{target: target, outcome: reason} | attempts_rev])
    Response.settle_gateway_error(context, conn, status, attempts, message)
  end

  defp handle_failed_egress(
         context,
         conn,
         reason,
         backend,
         target,
         rest,
         attempts_rev,
         last_error
       ) do
    outcome = attempt_failure(backend, reason)
    attempts_rev = [%{target: target, outcome: outcome} | attempts_rev]

    trigger =
      if match?({:connect_error, _}, outcome) or match?({:capacity, _}, outcome), do: :capacity

    {context, rest, _activated?} = activate_fallback(context, trigger, rest, attempts_rev)

    attempt_candidates(
      %{context | conn: conn},
      rest,
      attempts_rev,
      last_error
    )
  end

  defp capacity_failure(context, target, _rest, attempts_rev, _last_error, :stale_quote) do
    conn =
      Response.json_resp(context.conn, 409, %{
        error: %{type: :stale_quote, message: "Obtain a new quote before dispatch"}
      })

    attempts = Enum.reverse([%{target: target, outcome: {:skipped, :stale_quote}} | attempts_rev])

    Response.settle_gateway_error(
      context,
      conn,
      409,
      attempts,
      "quote expired or changed before dispatch"
    )
  end

  defp capacity_failure(
         context,
         target,
         _rest,
         attempts_rev,
         _last_error,
         {:physical_resource, reason}
       ) do
    {status, retry?} = if reason == :physical_resource_busy, do: {429, true}, else: {503, false}
    conn = if retry?, do: put_resp_header(context.conn, "retry-after", "1"), else: context.conn

    conn =
      Response.json_resp(conn, status, %{
        error: %{
          type: "physical_resource_unavailable",
          reason: reason,
          message: "The declared physical resource cannot admit this request"
        }
      })

    physical =
      Map.get(context.decision.feature_values, :physical_resource, %{})
      |> Map.put(:reason, reason)

    context =
      put_in(
        context.decision.feature_values,
        Map.put(context.decision.feature_values, :physical_resource, physical)
      )

    attempts = Enum.reverse([%{target: target, outcome: {:capacity, reason}} | attempts_rev])

    Response.settle_gateway_error(
      context,
      conn,
      status,
      attempts,
      "physical resource refusal: #{reason}"
    )
  end

  defp capacity_failure(
         context,
         target,
         rest,
         attempts_rev,
         last_error,
         {:qualification_changed, reason}
       ) do
    context =
      put_in(
        context.decision.feature_values,
        Map.put(context.decision.feature_values, :qualification_recheck, %{
          state: :unknown,
          reason: reason
        })
      )

    capacity_failure(context, target, rest, attempts_rev, last_error, :qualification_changed)
  end

  defp capacity_failure(context, target, _rest, attempts_rev, _last_error, :qualification_changed) do
    conn =
      Response.json_resp(context.conn, 403, %{
        error: %{
          type: "qualification_required",
          message: "Local qualification or its serving authority changed before fulfillment"
        }
      })

    attempts =
      Enum.reverse([
        %{target: target, outcome: {:skipped, :qualification_changed}} | attempts_rev
      ])

    Response.settle_gateway_error(context, conn, 403, attempts, "local qualification changed")
  end

  defp capacity_failure(context, target, _rest, attempts_rev, _last_error, :authorization_changed) do
    message = "authorization or budget changed while waiting for capacity"

    conn =
      Response.error_reply(
        context.conn,
        context.dialect,
        :permission_error,
        message,
        context.request_id
      )

    attempts =
      Enum.reverse([
        %{target: target, outcome: {:skipped, :authorization_changed}} | attempts_rev
      ])

    Response.settle_gateway_error(context, conn, 403, attempts, message)
  end

  defp capacity_failure(context, target, rest, attempts_rev, last_error, reason) do
    trigger =
      if reason in ([:capacity, :queue_full, :queue_timeout] ++ @account_reasons), do: :capacity

    attempts = [%{target: target, outcome: {:capacity, reason}} | attempts_rev]
    {context, rest, _activated?} = activate_fallback(context, trigger, rest, attempts)
    finish_capacity_failure(context, target, rest, attempts_rev, last_error, reason)
  end

  defp finish_capacity_failure(context, target, [], attempts_rev, last_error, reason) do
    cond do
      deferred_local?(context) or reason == :request_deadline ->
        attempt_candidates(
          context,
          [],
          [%{target: target, outcome: {:capacity, reason}} | attempts_rev],
          last_error
        )

      reason in @account_reasons ->
        account_failure(context, target, attempts_rev, last_error, reason)

      true ->
        message = capacity_message(context, target, reason)

        conn =
          context.conn
          |> put_resp_header("retry-after", "1")
          |> dispatch_rejection_receipt(attempts_rev)
          |> Response.json_resp(429, %{
            type: "error",
            error: %{type: "rate_limit_error", message: message}
          })

        attempts = Enum.reverse([%{target: target, outcome: {:capacity, reason}} | attempts_rev])
        Response.settle_gateway_error(context, conn, 429, attempts, message)
    end
  end

  defp finish_capacity_failure(context, target, rest, attempts_rev, last_error, reason) do
    context =
      if reason in [:capacity, :queue_full, :queue_timeout] and
           not Map.get(context, :local_reconsidered, false) do
        case Registry.dispatch_backend(target.backend) do
          {:ok, backend} -> defer_local(context, backend, target)
          :error -> context
        end
      else
        context
      end

    attempt_candidates(
      context,
      rest,
      [%{target: target, outcome: {:capacity, reason}} | attempts_rev],
      last_error
    )
  end

  # The last candidate is a pooled account that cannot serve right now
  # (ADR-0172). Two of its refusals are not alike. An account between
  # checks — being re-verified after a policy edit or an upstream refusal,
  # renewing its sign-in, a quota window just reset — comes back on its own
  # within seconds, and refusing a request that arrives in that window at
  # once with `retry-after: 1` lands a client's retry in the same window
  # and loses the turn. Those causes are waited out, bounded, before this
  # request gives up. An account that is paused, revoked, out of policy for
  # this key or model, or out of quota needs an operator or a reset, so the
  # refusal is immediate and its `retry-after` says how long that is likely
  # to take. Either way the status is the dialect's overloaded answer, not
  # a 429: the client did nothing to be throttled for, and it should retry
  # on the hint rather than back off as for a rate limit.
  defp account_failure(context, target, attempts_rev, last_error, reason) do
    cause = account_cause(context, target, reason)
    budget = account_wait_budget_ms(context)
    started = System.monotonic_time(:millisecond)

    if transient_account_cause?(cause) and budget > 0 and
         await_account(target, context, started + budget) do
      waited = System.monotonic_time(:millisecond) - started
      features = Map.put(context.decision.feature_values, :account_wait_ms, waited)

      context =
        context
        |> Map.put(:account_waited, true)
        |> Map.put(:decision, %{context.decision | feature_values: features})

      attempt_candidates(
        context,
        [target],
        [%{target: target, outcome: {:capacity, reason}} | attempts_rev],
        last_error
      )
    else
      message = capacity_message(context, target, reason)

      conn = dispatch_rejection_receipt(context.conn, attempts_rev)
      attempts = [%{target: target, outcome: {:capacity, reason}} | attempts_rev]
      {conn, message} = account_error_reply(conn, context, cause, attempts, message)

      attempts = Enum.reverse(attempts)
      Response.settle_gateway_error(context, conn, conn.status, attempts, message)
    end
  end

  defp account_error_reply(conn, context, cause, attempts, message) do
    {details, retry_after} = account_error_details(context, cause, attempts)
    {details, retry_after} = maybe_signal_banked_reset(context, attempts, details, retry_after)
    message = Map.get(details, "message", message)
    {status, body} = context.dialect.error_body(:overloaded_error, message, context.request_id)

    conn =
      conn
      |> put_resp_header("retry-after", Integer.to_string(retry_after))
      |> Response.json_resp(status, Map.update!(body, "error", &Map.merge(&1, details)))

    {conn, message}
  end

  defp account_error_details(context, cause, attempts) do
    if pool_exhaustion_cause?(cause) do
      earlier = Enum.map(attempts, &prior_account_cause(context, &1))
      exhaustion_details(cause, earlier)
    else
      {%{}, account_retry_after(cause)}
    end
  end

  defp maybe_signal_banked_reset(
         %{key: %{status: "active"}} = context,
         attempts,
         %{"code" => "codex_quota_exhausted"} = details,
         retry_after
       ) do
    if Ingress.priority(context.conn) != :batch and
         context.conn.state in [:unset, :set] and
         Enum.any?(Enum.reverse(attempts), &signal_reset_for_target(context, &1)) do
      {Map.merge(details, %{"banked_reset" => "checking", "retryable" => true}), 5}
    else
      {details, retry_after}
    end
  end

  defp maybe_signal_banked_reset(_context, _attempts, details, retry_after),
    do: {details, retry_after}

  defp signal_reset_for_target(context, %{target: target, outcome: {:capacity, reason}}) do
    with {:quota_exhausted, _, _, _} <- account_cause(context, target, reason),
         {:ok, %{codex_account_id: id}} when is_binary(id) <-
           Registry.dispatch_backend(target.backend) do
      CodexAccounts.signal_reset(id, %{
        "key_id" => context.key.id,
        "key_version" => context.key.credential_version,
        "intent" => context.decision.intent,
        "backend" => target.backend,
        "model" => target.model
      })
    else
      _ -> false
    end
  end

  defp signal_reset_for_target(_context, _attempt), do: false

  defp prior_account_cause(context, %{target: target, outcome: {:capacity, reason}}),
    do: account_cause(context, target, reason)

  defp prior_account_cause(_context, _attempt), do: :unknown

  # A policy-excluded account contributes no recovery time. Temporary and
  # upstream failures still leave capacity uncertain, even if another target
  # has exhausted its quota.
  defp pool_exhaustion_cause?({:quota_exhausted, _, _, _}), do: true
  defp pool_exhaustion_cause?({:state, state}), do: state in ~w(paused revoked reauth_required)
  defp pool_exhaustion_cause?(cause), do: cause in [:key_not_allowed, :model_not_allowed]

  defp exhaustion_details(fallback, causes) do
    exhausted =
      for {:quota_exhausted, _, reset_at, _} = cause <- causes, do: {reset_at, cause}

    with true <- Enum.all?(causes, &pool_exhaustion_cause?/1),
         {reset_at, {:quota_exhausted, _, _, credit_state} = cause} <-
           Enum.min_by(exhausted, &elem(&1, 0), fn -> nil end) do
      details = %{
        "code" => "codex_quota_exhausted",
        "message" =>
          "No pooled Codex account could take this request: " <> Refusal.codex_cause(cause),
        "reset_at" => reset_at,
        "credit_state" => credit_state,
        "retryable" => false
      }

      details =
        if credit_state in ["unauthorized", "eligibility_unknown"] do
          Map.merge(details, %{"credit_state" => "available", "credit_admission" => credit_state})
        else
          details
        end

      {details, seconds_until(reset_at)}
    else
      _ ->
        retry_after = if Enum.any?(causes, &transient_account_cause?/1), do: 5
        {%{}, retry_after || account_retry_after(fallback)}
    end
  end

  # Why the account refused, from the same ETS snapshot `authorize/4` read.
  # `:recovered` is an account that became available between the attempt
  # and this diagnosis — a transient by definition.
  defp account_cause(context, target, :codex_account_unavailable) do
    with {:ok, %{codex_account_id: id}} when is_binary(id) <-
           Registry.dispatch_backend(target.backend),
         {:error, cause} <-
           CodexAccounts.diagnose(
             id,
             context.key.id,
             target.model,
             Ingress.priority(context.conn),
             Upstream.codex_credit_allowed?(context)
           ) do
      cause
    else
      {:ok, _account} -> :recovered
      _ -> :unknown
    end
  end

  defp account_cause(_context, _target, _reason), do: :subscription

  defp transient_account_cause?({:state, "pending"}), do: true
  defp transient_account_cause?({:window_reset, _reset_at}), do: true
  defp transient_account_cause?({:blocked, _status}), do: true

  defp transient_account_cause?(cause)
       when cause in [
              :status_unknown,
              :token_expiring,
              :quota_stale,
              :quota_unreported,
              :recovered
            ],
       do: true

  defp transient_account_cause?(_cause), do: false

  # Bounded by the request's own latency budget when it declared one, and
  # spent at most once per request: a second refusal after a wait is final.
  defp account_wait_budget_ms(context) do
    cond do
      Map.get(context, :account_waited, false) ->
        0

      is_integer(context.slo_ms) ->
        elapsed = DateTime.diff(DateTime.utc_now(), context.requested_at, :millisecond)
        min(@account_recheck_wait_ms, max(context.slo_ms - elapsed, 0))

      true ->
        @account_recheck_wait_ms
    end
  end

  defp await_account(target, context, deadline) do
    now = System.monotonic_time(:millisecond)

    cond do
      Reservation.dispatch_alternative?(target, context) ->
        true

      now >= deadline ->
        false

      true ->
        Process.sleep(min(@account_recheck_poll_ms, deadline - now))
        await_account(target, context, deadline)
    end
  end

  # Seconds until the cause is likely to have lifted: a check is seconds
  # away, a quota window has a known reset, an operator takes longer.
  defp account_retry_after({:reserved, _used, reset_at}), do: seconds_until(reset_at)
  defp account_retry_after({:state, state}) when state != "pending", do: 60

  defp account_retry_after(cause)
       when cause in [:key_not_allowed, :model_not_allowed, :quota_denied],
       do: 60

  defp account_retry_after(_transient), do: 5

  defp seconds_until(reset_at) when is_integer(reset_at),
    do: (reset_at - System.system_time(:second)) |> max(1) |> min(3600)

  defp seconds_until(_reset_at), do: 5

  # The recorded attempt keeps the machine reason; the client gets a sentence.
  # A pooled Codex account refuses for one of several reasons an operator
  # fixes differently (a paused account, an expired sign-in, a model outside
  # the account's policy, a spent quota window), so its cause is diagnosed
  # here — on the refusal path only, from the same ETS snapshot authorization
  # read — rather than collapsed into "unavailable".
  defp capacity_message(context, target, :codex_account_unavailable) do
    cause =
      case account_cause(context, target, :codex_account_unavailable) do
        cause when cause in [:recovered, :unknown] ->
          "it was unavailable when this request reached it"

        cause ->
          Refusal.codex_cause(cause)
      end

    "No pooled Codex account could take this request: #{cause}. " <>
      "Retry shortly, or ask your ixway operator to check the account."
  end

  defp capacity_message(_context, _target, reason),
    do: "dispatch capacity unavailable: #{capacity_reason(reason)}"

  defp capacity_reason(:subscription_unavailable),
    do:
      "the subscription backend is paused, out of quota, or its quota has not been read recently"

  defp capacity_reason(:capacity), do: "every dispatch slot for this backend is busy"
  defp capacity_reason(:queue_full), do: "the dispatch queue for this backend is full"
  defp capacity_reason(:queue_timeout), do: "no dispatch slot freed up in time"

  defp capacity_reason(:deployment_changed),
    do: "the deployment was drained or changed before dispatch"

  defp capacity_reason(_reason), do: "no dispatch slot is available for this backend"

  defp dispatch_rejection_receipt(conn, attempts) do
    safe = Enum.all?(attempts, &match?(%{outcome: {:capacity, _}}, &1))

    case get_req_header(conn, "x-ixway-batch-attempt") do
      [nonce] when byte_size(nonce) <= 128 ->
        if safe,
          do:
            put_resp_header(
              conn,
              "x-ixway-dispatch-rejected",
              InternalAuth.dispatch_receipt(nonce)
            ),
          else: conn

      _ ->
        conn
    end
  end

  defp handle_upstream_error(context, conn, result, target, rest, attempts_rev, _last_error) do
    {trigger, outcome} = upstream_failure(result)
    attempts_rev = [%{target: target, outcome: outcome} | attempts_rev]
    {context, rest, activated?} = activate_fallback(context, trigger, rest, attempts_rev)

    cond do
      activated? ->
        context = record_refusal_usage(context, target, result)

        if trigger == :capacity and result.http_status != 404,
          do: Registry.cooldown(target.backend, @cooldown_ms)

        attempt_candidates(%{context | conn: conn}, rest, attempts_rev, result)

      retryable_upstream?(context, result) and fallback_available?(context, rest) ->
        Registry.cooldown(target.backend, @cooldown_ms)
        attempt_candidates(%{context | conn: conn}, rest, attempts_rev, result)

      # A 404 means this backend cannot serve the model we routed to it — the
      # routing table was wrong, not the backend unhealthy. A local-first alias
      # whose local model is simply not pulled would otherwise fail closed with
      # a working fallback declared right behind it, which is the exact case
      # the alias exists to survive. No cooldown: a missing model says nothing
      # about the models this backend does serve. With no candidate left the
      # 404 still relays byte-exact below, so a model that exists nowhere
      # surfaces honestly, and every attempt stays in the recorded trace so a
      # permanently broken target cannot hide behind its fallback.
      result.http_status == 404 and fallback_available?(context, rest) ->
        attempt_candidates(%{context | conn: conn}, rest, attempts_rev, result)

      true ->
        conn = Response.relay_buffered(conn, result)
        attempts = Enum.reverse(attempts_rev)

        Response.settle(
          %{context | conn: conn},
          conn,
          result,
          attempts,
          upstream_error_status(result)
        )
    end
  end

  defp upstream_failure(result) do
    trigger = ProviderFailure.trigger(result) || if(saturated?(result), do: :capacity)

    outcome =
      cond do
        trigger == :safety -> {:provider_refusal, result.http_status}
        saturated?(result) -> {:saturated, result.http_status}
        true -> {:upstream_status, result.http_status}
      end

    {trigger, outcome}
  end

  defp record_refusal_usage(context, target, %{http_status: 200} = result) do
    entry = %{target: target, usage: Response.source_usage(context, result)}

    features =
      Map.update(context.decision.feature_values, :refusal_attempts, [entry], &(&1 ++ [entry]))

    %{context | decision: %{context.decision | feature_values: features}}
  end

  defp record_refusal_usage(context, _target, _result), do: context

  defp activate_fallback(context, trigger, rest, attempts) do
    case Fallback.target(context.decision, trigger, attempts) do
      nil ->
        {context, rest, false}

      # A fallback that cannot serve stored state is not activated: moving the
      # request there would only skip it (`stored_state_candidates/2`).
      target ->
        if Upstream.stored_state?(context) and Upstream.stored_state_skip(context, target) != nil,
          do: {context, rest, false},
          else: put_fallback(context, trigger, rest, attempts, target)
    end
  end

  defp put_fallback(context, trigger, rest, attempts, target) do
    activation = %{trigger: trigger, from: hd(attempts).target, target: target}

    features =
      Map.update(
        context.decision.feature_values,
        :fallback_activations,
        [activation],
        &(&1 ++ [activation])
      )

    context = %{context | decision: %{context.decision | feature_values: features}}
    {context, [target | List.delete(rest, target)], true}
  end

  defp retryable_upstream?(context, result),
    do:
      result.http_status in @failover_statuses or saturated?(result) or
        codex_auth_failure?(context, result)

  defp fallback_available?(context, rest), do: rest != [] or deferred_local?(context)

  defp upstream_error_status(%Egress.Result{http_status: status}), do: status

  defp codex_auth_failure?(context, result),
    do:
      result.http_status in [401, 403] and
        not is_nil(context.decision.feature_values[:codex_cost_basis])

  # Ollama has no metrics endpoint at all, so its queue-overflow error string
  # is the only saturation signal it emits (`OLLAMA_MAX_QUEUE`, default 512).
  # Classifying it distinctly is what makes it a diversion trigger rather
  # than an indistinguishable 5xx.
  @ollama_saturation "server busy, please try again"

  defp saturated?(%Egress.Result{body: body}) when is_binary(body) do
    String.contains?(body, @ollama_saturation)
  end

  defp saturated?(_result), do: false
end
