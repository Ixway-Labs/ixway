defmodule IxwayWeb.Plugs.Gateway do
  @moduledoc """
  The proxy hot path. Mounted in the endpoint *before* `Plug.Parsers` so the
  raw body is ours: relay raw iodata, parse a copy.

  Never touches Postgres: auth, budget, and routing resolve from ETS;
  everything durable leaves through one `Ixway.Observe.emit/1` at the end.
  Paths are matched with `/v1` doubling normalized and query strings ignored
  for routing (but forwarded upstream — Claude Code posts
  `/v1/messages?beta=true`).
  """

  @behaviour Plug

  import Plug.Conn

  alias Ixway.Dialect.Gemini
  alias Ixway.Dialect.Responses
  alias Ixway.Economics.Quotes
  alias Ixway.Economics.Tariffs
  alias Ixway.Egress
  alias Ixway.Gateway.Admission
  alias Ixway.Gateway.Backend
  alias Ixway.Gateway.Budget
  alias Ixway.Gateway.CaptureContext
  alias Ixway.Gateway.ClaudeSubscriptionRelay
  alias Ixway.Gateway.InFlight
  alias Ixway.Gateway.Intent
  alias Ixway.Gateway.IntentResolution
  alias Ixway.Gateway.Key
  alias Ixway.Gateway.ModelAlias
  alias Ixway.Gateway.ModelCatalog
  alias Ixway.Gateway.Policy
  alias Ixway.Gateway.ProfileAccess
  alias Ixway.Gateway.Qualification.Contract
  alias Ixway.Gateway.Qualification.Eligibility
  alias Ixway.Gateway.RateLimit
  alias Ixway.Gateway.ReasoningDefaults
  alias Ixway.Gateway.Registry
  alias Ixway.Gateway.RequestBody
  alias Ixway.Gateway.RequestFacts
  alias Ixway.Gateway.Router
  alias Ixway.Gateway.Routing.TaskIntent
  alias Ixway.Gateway.Unreachable
  alias Ixway.Gateway.UsagePolicy
  alias Ixway.JSON.Object
  alias Ixway.ManagedAuthority.Requests
  alias Ixway.Operator.Settings
  alias Ixway.PromptCache
  alias Ixway.Routing.Intelligence.Config, as: SystemOneConfig
  alias Ixway.Security.ClaudeSubscriptionCredential
  alias Ixway.Shape
  alias IxwayWeb.EconomicsToken
  alias IxwayWeb.MachineApi
  alias IxwayWeb.Plugs.Gateway.Attempts
  alias IxwayWeb.Plugs.Gateway.Ingress
  alias IxwayWeb.Plugs.Gateway.Qualification
  alias IxwayWeb.Plugs.Gateway.Reservation
  alias IxwayWeb.Plugs.Gateway.Response
  alias IxwayWeb.Plugs.Gateway.StoredOwnership
  alias IxwayWeb.Plugs.Gateway.Upstream
  alias IxwayWeb.Plugs.SensitiveErrorBoundary

  # Default request body ceiling. Providers cap request sizes well below
  # this (Anthropic's Messages limit is 32MB); the old 100MB default let a
  # handful of authenticated clients hold gigabytes of buffered bodies.
  # Overridable via `config :ixway, Ixway.Gateway, max_body_bytes:` for
  # deployments fronting something unusual.

  @default_max_body_bytes 32 * 1_024 * 1_024

  @impl true
  def init(opts), do: opts

  @doc "Fingerprints all gateway stages used by a qualified request."
  @spec revision() :: String.t()
  defdelegate revision(), to: Qualification

  @doc "Scopes a subscription credential to a matching relay request."
  @spec with_subscription_credential(
          conn :: Plug.Conn.t(),
          credential :: map() | nil,
          run :: (-> result)
        ) :: result
        when result: term()
  defdelegate with_subscription_credential(conn, credential, run), to: Ingress

  @impl true
  def call(conn, opts) do
    SensitiveErrorBoundary.protect(conn, :gateway, fn -> dispatch(conn, opts) end)
  end

  defp dispatch(conn, _opts) do
    normalized = MachineApi.normalize_path(conn.request_path)

    case route_kind(conn.method, normalized) || gemini_route(conn, normalized) do
      nil ->
        claim_or_pass(conn)

      {:gemini, kind, gemini_route} ->
        conn
        |> Response.put_request_id()
        |> put_private(:ixway_route, kind)
        |> put_private(:ixway_gemini, gemini_route)
        |> handle(kind)
        |> halt()

      {:claude_subscription, :unmatched} ->
        claim_or_pass(conn)

      {:claude_subscription, kind} ->
        conn
        |> Response.put_request_id()
        |> put_private(:ixway_claude_subscription, true)
        |> handle({kind, :anthropic})
        |> halt()

      kind ->
        conn
        |> Response.put_request_id()
        |> put_private(:ixway_route, kind)
        |> handle(kind)
        |> halt()
    end
  end

  # ADR-0294. The Gemini API names its model and operation in the path
  # (`/v1beta/models/{model}:streamGenerateContent`), so its route carries
  # them beside the kind; everything after dispatch reads the route from
  # `conn.private.ixway_gemini`.
  defp gemini_route(conn, normalized) do
    case Gemini.route(conn.method, normalized, conn.request_path, conn.query_string) do
      nil -> nil
      {:models, model} -> {:gemini, {:gemini_models, model}, nil}
      {kind, route} -> {:gemini, {kind, :gemini}, route}
    end
  end

  # Never answer a machine client with HTML. A client configured
  # with `ANTHROPIC_BASE_URL` parses every response as JSON, so an unserved API
  # path falling through to Phoenix's error page surfaces as `Unrecognized
  # token '<'` — reported at the parse, with the real cause nowhere in it.
  # Everything outside the API surface still belongs to the router.
  defp claim_or_pass(conn) do
    cond do
      MachineApi.reserved_prefix?(conn.request_path) ->
        conn

      MachineApi.api_surface?(conn.request_path) ->
        conn
        |> Response.put_request_id()
        |> Response.error_reply(
          if(MachineApi.gemini?(conn.request_path), do: Gemini, else: Ixway.Dialect.Anthropic),
          :not_found_error,
          "no such endpoint on this gateway",
          nil
        )
        |> halt()

      true ->
        conn
    end
  end

  # Path ownership — what this gateway claims, the one prefix it yields to the
  # router, and the `/v1` normalization — lives in `IxwayWeb.MachineApi`, so
  # the endpoint can ask the same question *above* this plug: a failure in
  # `Plug.Static` or the code reloader answers a client that never reaches the
  # error surface below (ADR-0085, ADR-0117).

  defp route_kind("POST", "/messages"), do: {:chat, :anthropic}
  defp route_kind("POST", "/messages/count_tokens"), do: {:count_tokens, :anthropic}
  defp route_kind("POST", "/chat/completions"), do: {:chat, :openai_chat}
  # Passthrough-only: the body states `prompt`, a conversation the client
  # already rendered to a string, so translating it would apply a chat
  # template twice — `Upstream.egress_module/2` skips cross-dialect candidates. Its own
  # ingress label since ADR-0036, though the wire it answers on is still
  # OpenAI's, which is why `Ixway.Dialect.module!/1` maps both to one module.
  defp route_kind("POST", "/completions"), do: {:completions, :openai_completions}
  # Passthrough-only on the same terms (ADR-0293): `input` is text to embed,
  # not a conversation, and no other dialect has an embeddings wire to
  # translate it to. Its own label, so settlement never threads it.
  defp route_kind("POST", "/embeddings"), do: {:embeddings, :openai_embeddings}
  # The only wire Codex CLI speaks — it dropped Chat Completions entirely, so
  # this route is the whole of Codex support, not a convenience alias.
  defp route_kind("POST", "/responses"), do: {:chat, :responses}
  defp route_kind("GET", "/models"), do: :models

  defp route_kind(method, path), do: MachineApi.claude_subscription_route(method, path)

  defp request_kind(conn) do
    case route_kind(conn.method, MachineApi.normalize_path(conn.request_path)) do
      {kind, _dialect} ->
        kind

      _ ->
        case conn.private[:ixway_route] do
          {kind, :gemini} -> kind
          _ -> :unsupported
        end
    end
  end

  ## Model listing (discovery contract: no redirects, fast, both auth headers)

  defp handle(conn, :models) do
    case Ingress.authenticate(conn) do
      {:ok, key, _mode, token} ->
        list_models(conn, key, token)

      {:error, reason} ->
        Response.auth_refusal(conn, Ixway.Dialect.Anthropic, reason, nil)
    end
  end

  defp handle(conn, {:gemini_models, model}) do
    case Ingress.authenticate(conn) do
      {:ok, key, _mode, token} ->
        list_gemini_models(conn, key, token, model)

      {:error, reason} ->
        Response.auth_refusal(conn, Gemini, reason, nil)
    end
  end

  ## Chat + count_tokens

  # The shed valve wraps the whole chat path, so a refusal costs nothing but
  # the check — the body is never read. `after` releases the slot on every
  # exit the process survives; Admission's monitor releases it when the
  # handler is killed outright.
  #
  # A shed request emits no envelope: the valve exists to protect the
  # observation plane under overload, and one row per refusal would defeat it.
  # `[:ixway, :gateway, :shed]` is the record.
  defp handle(conn, {kind, dialect_id}) do
    case Admission.enter() do
      :ok ->
        try do
          handle_admitted(conn, kind, dialect_id)
        after
          Admission.leave()
        end

      {:shed, _reason} ->
        Response.error_reply(
          conn,
          Ixway.Dialect.module!(dialect_id),
          :overloaded_error,
          "gateway at capacity; retry shortly",
          nil
        )
    end
  end

  # Authentication and the body read answer on `conn` as it arrives here;
  # everything after the read answers on the conn the read returned, which is
  # why `handle_body/3` is a separate function rather than more clauses of one
  # `with`. A `with`'s `else` does not see the bindings its clauses made, so
  # a refusal placed there after `read_raw_body/1` went out on the *pre-read*
  # conn — one whose adapter still believed `content-length` bytes were
  # unread. Bandit then drained that body a second time off the socket before
  # reading the next keep-alive request: the drain ate the next request's
  # bytes, waited out the body-read timeout, and closed, which a proxy in
  # front reports as a bare 502, or as a bodiless 414/408/400 when the drain
  # consumed only part of the request and the rest was parsed as a request
  # line (ADR-0171). The 429 rate refusal was the most common trigger.
  defp handle_admitted(conn, kind, dialect_id) do
    dialect = Ixway.Dialect.module!(dialect_id)
    requested_at = DateTime.utc_now()
    request_id = conn.private.ixway_request_id

    case Ingress.authenticate(conn) do
      {:ok, key, auth_mode, token} ->
        admission = %{
          key: key,
          auth_mode: auth_mode,
          token: token,
          kind: kind,
          dialect_id: dialect_id,
          dialect: dialect,
          requested_at: requested_at,
          request_id: request_id
        }

        read_with_authority(conn, admission)

      {:error, reason} ->
        Response.auth_refusal(conn, dialect, reason, request_id)
    end
  end

  defp read_with_authority(conn, admission) do
    case Requests.run(admission.key, fn -> read_admitted(conn, admission) end) do
      {:ok, response} ->
        response

      {:error, reason} ->
        Response.auth_refusal(conn, admission.dialect, reason, admission.request_id)

      :error ->
        Response.auth_refusal(conn, admission.dialect, :invalid_key, admission.request_id)
    end
  end

  defp usage_dispatch(context, conn, dialect, request_id, dispatch) do
    case UsagePolicy.run(context, dispatch) do
      {:ok, response} ->
        response

      {:error, reason} ->
        conn
        |> put_resp_header("x-ixway-usage-reason", Atom.to_string(reason))
        |> put_resp_header("retry-after", "5")
        |> Response.error_reply(dialect, :rate_limit_error, usage_message(reason), request_id)
    end
  end

  defp usage_message(:allowance_exhausted),
    do:
      "The organization's included usage allowance is exhausted. Contact the owner or wait for renewal."

  defp usage_message(:user_limit_reached),
    do: "Your usage limit has been reached. Contact the organization owner."

  defp usage_message(:overage_limit_reached),
    do: "The organization's additional usage spending limit has been reached."

  defp usage_message(:seat_required), do: "A paid seat is required for this credential's owner."

  defp usage_message(:request_limit_required),
    do: "Set a supported output token limit for usage-controlled requests."

  defp usage_message(_), do: "Usage admission is temporarily unavailable. Retry shortly."

  defp read_admitted(conn, admission) do
    case RateLimit.check(admission.key) do
      :ok ->
        read_rate_admitted(conn, admission)

      {:error, {:rate_limited, key, dimension, retry_after}} ->
        Response.rate_refusal(conn, %{admission | key: key}, dimension, retry_after, nil)
    end
  end

  defp read_rate_admitted(conn, admission) do
    case read_raw_body(conn) do
      {:ok, conn, raw_body} ->
        handle_body(conn, admission, raw_body)

      {:error, conn, reason} ->
        body_refusal(conn, admission.dialect, reason, admission.request_id)
    end
  end

  # `conn` here has read the body. Every reply below, success or refusal,
  # must go out on it and never on an older conn.
  defp handle_body(conn, admission, raw_body) do
    SensitiveErrorBoundary.with_conn(conn, fn ->
      handle_current_body(conn, admission, raw_body)
    end)
  end

  defp handle_current_body(
         %Plug.Conn{private: %{ixway_claude_subscription: true}} = conn,
         admission,
         raw_body
       ) do
    %{key: key, kind: kind, dialect: dialect, request_id: request_id} = admission
    capture_key = ClaudeSubscriptionRelay.capture_key(key)

    with {:ok, parsed} <- Object.decode_unique(raw_body),
         {:ok, model} <- fetch_model(parsed),
         :ok <- admit_rate(key, parsed),
         :ok <- ClaudeSubscriptionRelay.authorize(key, model),
         :ok <- enforce_budget(key, model, 0),
         {:ok, request, decision} <-
           Ingress.subscription_request(conn, kind, model, raw_body, parsed["stream"] == true) do
      session = conn |> Ingress.resolve_session(parsed) |> ClaudeSubscriptionCredential.redact()
      conn = disclose_resolution(conn, session, decision)

      context =
        Map.merge(admission, %{
          key: capture_key,
          auth_mode: :claude_subscription_relay,
          conn: conn,
          raw_body: raw_body,
          model: model,
          session: session,
          capture: CaptureContext.build(conn, capture_key, session),
          decision: decision,
          input_tokens: Budget.estimate_input_tokens(raw_body),
          output_cap: Quotes.output_cap(parsed),
          stream: request.stream,
          shape: nil,
          inflight_at_dispatch: nil
        })

      usage_dispatch(context, conn, dialect, request_id, &relay_claude_subscription(&1, request))
    else
      {:error, {:rate_limited, current, dimension, retry_after, model}} ->
        Response.rate_refusal(conn, %{admission | key: current}, dimension, retry_after, model)

      {:error, {:budget_refused, refusal, model}} ->
        refusal = %{refusal | key: ClaudeSubscriptionRelay.capture_key(refusal.key)}
        Response.budget_refusal(conn, admission, refusal, model)

      {:error, reason} ->
        {type, message} = claude_relay_error(reason)
        Response.error_reply(conn, dialect, type, message, request_id)
    end
  end

  defp handle_current_body(conn, admission, raw_body) do
    %{
      key: key,
      auth_mode: auth_mode,
      token: token,
      kind: kind,
      dialect_id: dialect_id,
      dialect: dialect,
      requested_at: requested_at,
      request_id: request_id
    } = admission

    with {:ok, decoded, last_reading} <- decode_body(dialect_id, raw_body),
         {parsed, conn} = project_ingress(conn, dialect_id, decoded),
         {:ok, model} <- fetch_model(parsed),
         :ok <- admit_shape(kind, parsed),
         :ok <- admit_stored_reference(dialect_id, parsed),
         :ok <- admit_rate(key, parsed),
         session = Ingress.resolve_session(conn, parsed),
         capture = CaptureContext.build(conn, key, session),
         # Resolved once, so routing and shaping put a session on one arm of
         # both — and resolved on the assignment key, so a generated session
         # id is never re-sampled per request.
         policy =
           Policy.resolve(
             Ingress.first_header(conn, ["x-ixway-policy"]),
             Policy.assignment_key(session),
             Policy.authority(key)
           ),
         {:ok, plan} <-
           plan_request(
             conn
             |> put_private(:ixway_requested_at, requested_at)
             |> put_private(:ixway_intelligence_role, if(auth_mode == :internal, do: key.role)),
             key,
             parsed,
             raw_body,
             session,
             policy
           ),
         decision = plan.decision,
         slo_ms = plan.slo_ms,
         # Intent ids have no price. Bound the request against the most
         # expensive concrete candidate the decision may dispatch to.
         :ok <- admit_budget(key, decision, raw_body, parsed) do
      # Echo the resolved session id on whatever response follows.
      conn =
        conn
        |> disclose_resolution(session, decision)
        |> EconomicsToken.put_receipt(key.id, request_id)

      # Shaping, after the session (it needs the arm) and after the
      # budget check (the estimate prices the client's body — a conservative
      # bound that refuses a hair early and never late). Passthrough returns
      # the client's own binary; only the `:shape` arm reads the body, and
      # only for a dialect whose body can carry a `tool_result` at all.
      # `owner` is who may redeem a lossy marker minted here.
      #
      # First, though, a reasoning block an earlier translated turn minted
      # comes out: it carries ixway's marker where the provider's signature
      # would be, and relayed as-is the provider refuses the whole turn
      # (ADR-0197). Identity still hashes the client's `raw_body`.
      relay_body = Egress.TranslatedReasoning.scrub(raw_body, parsed, dialect_id)

      prompt_cache =
        place_prompt_cache(key, relay_body, kind, dialect_id, session, policy, decision)

      shape = shape_body(key, prompt_cache.body, kind, dialect_id, session, policy)

      stored = StoredOwnership.facts(dialect_id, parsed, last_reading)

      context = %{
        conn: conn,
        kind: kind,
        dialect: dialect,
        dialect_id: dialect_id,
        gemini: conn.private[:ixway_gemini],
        key: key,
        auth_mode: auth_mode,
        token: token,
        raw_body: raw_body,
        forwarded_body: shape.body,
        shape: shape,
        prompt_cache: prompt_cache,
        parsed: parsed,
        # What the attempt loop reads after planning, taken now so the parsed
        # body need not outlive it (`Upstream.release_parsed/1`).
        model: model,
        required_capabilities: plan.required_capabilities,
        request_facts: plan.request_facts,
        qualification_forwarded_digest: qualification_forwarded_digest(key, shape.body),
        output_cap: Quotes.output_cap(parsed),
        reasoning_facts: ReasoningDefaults.facts(parsed, dialect_id, kind),
        # Provider-stored context only a native Responses path can continue.
        stored_state?:
          dialect_id == :responses and Map.get(plan.request_facts, :stored_state, false),
        # Whose stored state it names, and whether its own reply is stored.
        stored: stored,
        stream: parsed["stream"] == true,
        decision: %{
          decision
          | feature_values:
              decision.feature_values
              |> StoredOwnership.put_store(dialect_id, stored)
              |> Map.put(:local_resource_usage, %{
                version: 1,
                complete: true,
                intervals: []
              })
        },
        session: session,
        capture: capture,
        requested_at: requested_at,
        request_id: request_id,
        input_tokens: Budget.estimate_input_tokens(raw_body),
        slo_ms: slo_ms,
        # Set per attempt in execute_attempt/6; nil until a backend is chosen,
        # which is the honest value for a request that never reached one.
        inflight_at_dispatch: nil
      }

      usage_dispatch(
        context,
        conn,
        dialect,
        request_id,
        &Attempts.dispatch(Upstream.release_parsed(&1))
      )
    else
      # A budget refusal is per key, like the rate refusal below, so it is
      # recorded the same way: the sender authenticated, so a flood of these
      # is one key's flood, which that key's rate limit bounds — unlike the
      # unauthenticated refusals above, which are counted and never recorded.
      # The reset instant rides a header in every dialect beside
      # `retry-after` (see `Response.budget_refusal/4`).
      {:error, {:budget_refused, refusal, model}} ->
        Response.budget_refusal(conn, admission, refusal, model)

      {:error, {:rate_limited, key, dimension, retry_after, model}} ->
        Response.rate_refusal(conn, %{admission | key: key}, dimension, retry_after, model)

      # "Nothing serves this model" and "nothing is configured at all" are
      # different fixes by different people: the first is the client's model
      # name, the second is the operator's first afternoon. The registry read
      # is an ETS read, and it happens only on this refusal.
      {:error, {:no_route, model}} ->
        Response.error_reply(
          conn,
          dialect,
          :not_found_error,
          Response.no_route_message(model),
          request_id
        )

      {:error, {:qualification_required, detail, model}} ->
        Response.count_refusal("qualification")

        conn
        |> Response.error_reply(
          dialect,
          :permission_error,
          "qualified local routing unavailable: #{detail.reason}",
          request_id
        )
        |> Response.observe_refusal(%{
          key: key,
          dialect_id: dialect_id,
          requested_at: requested_at,
          request_id: request_id,
          model: model,
          error: %{type: "qualification_required", detail: detail}
        })

      {:error, :cost_ceiling} ->
        Response.error_reply(
          conn,
          dialect,
          :permission_error,
          "no intent candidate satisfies the request cost ceiling",
          request_id
        )

      # ADR-0083's allowlist posture. The refusal names the model *and* the
      # setting that refused it, because the operator who set `known_only`
      # and the client who hit it are usually not the same person, and
      # discloses itself in the resolution header the way a key default does.
      {:error, {:unknown_model, unknown}} ->
        conn
        |> put_resp_header("x-ixway-resolution-reason", "unknown_model")
        |> Response.error_reply(
          dialect,
          :unknown_model,
          "no backend declares a capability class for model #{unknown}, and " <>
            "routing.unknown_model is set to known_only",
          request_id
        )

      # ADR-0269: the key's project does not list the model the request
      # named. Named in the refusal, because the client sending it and the
      # organization admin who set the list are rarely the same person.
      {:error, {:model_forbidden, model}} ->
        Response.count_refusal("model")

        Response.error_reply(
          conn,
          dialect,
          :permission_error,
          "this key's project does not allow model #{model}; " <>
            "GET /v1/models lists the models it may use",
          request_id
        )

      {:error, :profile_forbidden} ->
        Response.count_refusal("profile")

        Response.error_reply(
          conn,
          dialect,
          :permission_error,
          "this key does not allow the resolved routing profile",
          request_id
        )

      {:error, :intent_constraints} ->
        Response.error_reply(
          conn,
          dialect,
          :not_found_error,
          "no declared intent candidate satisfies the hard constraints",
          request_id
        )

      {:error, {:invalid_intent_header, header}} ->
        Response.error_reply(
          conn,
          dialect,
          :invalid_request_error,
          "invalid #{header} intent constraint",
          request_id
        )

      {:error, reason}
      when reason in [
             :invalid_quote,
             :stale_quote,
             :quote_scope_changed,
             :paid_preflight_not_supported,
             :bound_unavailable,
             :cost_cap_exceeded
           ] ->
        Response.json_resp(conn, 409, %{
          error: %{type: reason, message: "Obtain a new quote before dispatch"}
        })

      {:error, :no_model} ->
        Response.error_reply(
          conn,
          dialect,
          :invalid_request_error,
          "missing model field",
          request_id
        )

      {:error, :embeddings_stream} ->
        Response.error_reply(
          conn,
          dialect,
          :invalid_request_error,
          "/v1/embeddings does not stream; send the request without stream: true",
          request_id
        )

      {:error, :translated_reference} ->
        Response.error_reply(
          conn,
          dialect,
          :invalid_request_error,
          "previous_response_id or item_reference names a response Ixway translated from " <>
            "another provider's API (an id such as resp_ixway_…); no provider stored it, so it " <>
            "cannot be continued. Send the full history in input. An input item with an id and " <>
            "no type or role is read as an item_reference",
          request_id
        )

      {:error, :invalid_json} ->
        Response.error_reply(
          conn,
          dialect,
          :invalid_request_error,
          "request body is not valid JSON",
          request_id
        )
    end
  end

  defp relay_claude_subscription(context, request) do
    %{conn: conn, key: admitted, decision: %{selected: target}} = context

    with {:ok, %{id: id} = current, :ixway_header, _} when id == admitted.id <-
           Ingress.authenticate(conn),
         :ok <- ClaudeSubscriptionRelay.authorize(current, target.model),
         :ok <- Budget.check(current) do
      key = %{current | raw_capture: admitted.raw_capture and current.raw_capture}
      context = %{context | key: ClaudeSubscriptionRelay.capture_key(key)}
      context = %{context | inflight_at_dispatch: InFlight.depth(target.backend)}
      entry = Reservation.in_flight_entry(context, request.backend, target)
      lease = InFlight.checkout(target.backend, entry, target.model)

      response =
        try do
          Egress.Passthrough.execute_faithful(request, conn)
        after
          InFlight.checkin(lease)
        end

      relay_claude_response(context, target, response)
    else
      _ ->
        message = "Ixway authorization changed before the subscription request was sent"

        conn =
          Response.error_reply(
            conn,
            context.dialect,
            :permission_error,
            message,
            context.request_id
          )

        Response.settle_gateway_error(context, conn, 403, [], message)
    end
  end

  defp relay_claude_response(context, target, {:ok, conn, result}) do
    {outcome, error_status} =
      if result.http_status >= 300,
        do: {{:upstream_status, result.http_status}, result.http_status},
        else: {:relayed, nil}

    Response.settle(context, conn, result, [%{target: target, outcome: outcome}], error_status)
  end

  defp relay_claude_response(context, target, {:error, conn, {:pool_saturated, _} = outcome}) do
    attempts = [%{target: target, outcome: outcome}]
    {type, message} = Unreachable.error(attempts)
    conn = Response.error_reply(conn, context.dialect, type, message, context.request_id)
    Response.settle_gateway_error(context, conn, conn.status, attempts, message)
  end

  defp relay_claude_response(context, target, {:error, conn, _reason}) do
    message = "The connection to Anthropic failed before a response arrived"
    {_status, body} = context.dialect.error_body(:api_error, message, context.request_id)
    conn = Response.json_resp(conn, 502, body)
    attempts = [%{target: target, outcome: {:connect_error, :transport}}]
    Response.settle_gateway_error(context, conn, conn.status, attempts, message)
  end

  defp claude_relay_error(:relay_disabled),
    do: {:not_found_error, "Claude subscription relay is disabled"}

  defp claude_relay_error(:relay_model),
    do: {:not_found_error, "This model is not configured for the Claude subscription relay"}

  defp claude_relay_error(:relay_scope),
    do: {:permission_error, "This Ixway key cannot use the requested subscription relay model"}

  defp claude_relay_error(:relay_credential),
    do: {:authentication_error, "Claude Code must send its native subscription bearer"}

  defp claude_relay_error(:relay_query),
    do: {:invalid_request_error, "The subscription relay accepts only the beta=true query"}

  defp claude_relay_error(:invalid_json),
    do: {:invalid_request_error, "request body is not valid JSON"}

  defp claude_relay_error(:no_model), do: {:invalid_request_error, "missing model field"}

  # The Gemini wire states its model and stream flag in the path and its
  # turns under `contents`; the parsed copy every planner reads is projected
  # onto the canonical vocabulary once, here (ADR-0294). The client's bytes
  # are untouched: `raw_body` is what a Gemini-wire backend receives.
  defp project_ingress(conn, :gemini, %{} = decoded) do
    route =
      Map.merge(conn.private.ixway_gemini, %{
        cached_content: is_binary(decoded["cachedContent"] || decoded["cached_content"]),
        include_thoughts: Gemini.include_thoughts?(decoded)
      })

    {Gemini.project(decoded, route), put_private(conn, :ixway_gemini, route)}
  end

  defp project_ingress(conn, _dialect_id, decoded), do: {decoded, conn}

  # Both answer on the conn the read had advanced to when it gave up. An
  # oversize body leaves that conn's framing accurate — the adapter knows
  # how much is still unread, and Bandit drains it (bounded) before the next
  # request. A read that failed outright leaves the socket position unknown,
  # so that reply closes the connection rather than let a drain guess
  # (ADR-0165's rule, applied to the plug's own refusal).
  defp body_refusal(conn, dialect, reason, request_id) do
    SensitiveErrorBoundary.with_conn(conn, fn ->
      refuse_current_body(conn, dialect, reason, request_id)
    end)
  end

  defp refuse_current_body(conn, dialect, :body_too_large, request_id),
    do:
      Response.error_reply(
        conn,
        dialect,
        :request_too_large,
        "request body too large",
        request_id
      )

  defp refuse_current_body(conn, dialect, :body_read_failed, request_id) do
    conn
    |> put_resp_header("connection", "close")
    |> Response.error_reply(
      dialect,
      :invalid_request_error,
      "request body could not be read to completion",
      request_id
    )
  end

  defp qualification_forwarded_digest(%{status: "qualified"}, body),
    do: Contract.forwarded_digest(body)

  defp qualification_forwarded_digest(_key, _body), do: nil

  defp qualification_request(%{status: "qualified"} = key, conn, body, facts, bytes) do
    Eligibility.request(
      key,
      request_kind(conn),
      facts.dialect,
      body,
      facts,
      bytes,
      Qualification.environment(conn)
    )
  end

  defp qualification_request(_key, _conn, _body, _facts, _bytes), do: nil

  @doc false
  @spec preview_request(Plug.Conn.t(), map(), map()) :: {:ok, map()} | {:error, term()}
  def preview_request(conn, key, parsed) do
    session = Ingress.resolve_session(conn, parsed)

    policy =
      Policy.resolve(
        Ingress.first_header(conn, ["x-ixway-policy"]),
        Policy.assignment_key(session),
        Policy.authority(key)
      )

    plan_request(conn, key, parsed, Jason.encode!(parsed), session, policy, true)
  end

  defp plan_request(conn, key, parsed, raw_body, session, policy, preview \\ false) do
    model = parsed["model"]
    quoted = get_req_header(conn, "x-ixway-quote") != []

    with true <- valid_plan_body?(parsed),
         # One walk of the messages for every reader: the intent's
         # constraints, the router, and each candidate in the attempt loop.
         facts =
           RequestFacts.project(parsed,
             dialect: dialect_for(conn),
             input_bytes: byte_size(raw_body)
           ),
         required = facts.required_capabilities,
         {:ok, intent_request} <- resolve_intent_request(conn, model, key, required),
         :ok <- ProfileAccess.authorize(key, intent_request),
         slo_ms = resolve_slo(conn, model, intent_request),
         opts = [
           policy: Policy.transform(policy),
           session_id: Policy.assignment_key(session),
           key_role: key.role,
           intelligence_role: conn.private[:ixway_intelligence_role],
           virtual_key_id: key.id,
           project_id: key.project_id,
           allowed_models: key.allowed_models,
           required_capabilities: required,
           intent: intent_request.intent,
           intent_constraints: intent_request.constraints,
           mapped_by: intent_request.mapped_by,
           slo_ms: slo_ms,
           dialect: conn.private[:ixway_economics_dialect] || dialect_for(conn),
           parsed_body: parsed,
           observe_only: Key.observe_only?(key),
           qualification: qualification_request(key, conn, parsed, facts, byte_size(raw_body)),
           # Advisory and never refused: a task label only reorders a
           # TaskIntent profile's eligible targets, so a malformed or unknown
           # one is recorded by the strategy rather than answered with a 4xx.
           task_signals:
             TaskIntent.signals(
               Ingress.first_header(conn, ["x-ixway-task"]),
               session[:agent_id],
               session[:parent],
               key: key,
               request_id: conn.private[:ixway_request_id],
               requested_at: conn.private[:ixway_requested_at],
               agent_header: Ingress.agent_header(conn)
             ),
           routing_features: %{
             task_key: system_one_task_key(conn, key.id, Policy.assignment_key(session)),
             stream: parsed["stream"] == true,
             priority: Ingress.priority(conn),
             input_tokens: Budget.estimate_input_tokens(raw_body),
             max_output_tokens: Quotes.output_cap(parsed) || 0,
             tool_count: length(parsed["tools"] || []),
             message_count: message_count(parsed),
             input_bytes: byte_size(raw_body)
           }
         ],
         {:ok, decision} <- route_plan(model, opts, preview or quoted),
         decision = mark_default(decision, intent_request),
         {:ok, decision} <-
           EconomicsToken.apply_quote(conn, key, parsed, decision, preview),
         {:ok, decision} <-
           maybe_commit_quote_pin(
             decision,
             intent_request.intent,
             session,
             quoted and not preview
           ) do
      {:ok,
       %{
         decision: Tariffs.capture(decision, parsed, key),
         slo_ms: slo_ms,
         session: session,
         policy: policy,
         required_capabilities: required,
         request_facts: facts
       }}
    else
      {:error, reason}
      when quoted and reason in [:no_route, :cost_ceiling, :intent_constraints] ->
        {:error, :quote_scope_changed}

      # The refusal names the model, and the `with` in `handle_body/3` cannot
      # see it from its `else`, so it rides the error. Preview callers keep
      # the bare atom they match on.
      {:error, :no_route} when not preview ->
        {:error, {:no_route, model}}

      {:error, :model_forbidden} when not preview ->
        {:error, {:model_forbidden, model}}

      # A quote answers in the economics vocabulary, whose profile refusal
      # already reads "the model or routing profile it named".
      {:error, :model_forbidden} ->
        {:error, :profile_forbidden}

      false ->
        {:error, :no_model}

      error ->
        error
    end
  end

  defp valid_plan_body?(parsed),
    do:
      is_binary(parsed["model"]) and parsed["model"] != "" and is_list(parsed["tools"] || []) and
        is_list(parsed["messages"] || [])

  defp maybe_commit_quote_pin(decision, intent, session, true),
    do: Router.commit_quote_pin(decision, intent, Policy.assignment_key(session))

  defp maybe_commit_quote_pin(decision, _, _, false), do: {:ok, decision}

  defp route_plan(model, opts, true), do: Router.preview(model, opts)
  defp route_plan(model, opts, false), do: Router.route(model, opts)

  defp dialect_for(conn) do
    case conn.private[:ixway_route] do
      {_kind, dialect} -> dialect
      _ -> :openai_chat
    end
  end

  defp list_models(conn, key, token) do
    client_credential? = Upstream.client_auth_headers(conn, token) != []

    data =
      key
      |> ModelCatalog.entries_for_request(client_credential?)
      |> ProfileAccess.catalogue(key)

    body = %{
      "object" => "list",
      "data" => data,
      "ixway_client" => ProfileAccess.describe(key, data),
      "has_more" => false,
      # Codex CLI decodes a different envelope from this same path — a
      # top-level `models` list — and logs `failed to refresh available
      # models` at ERROR on every startup without one. Empty on purpose:
      # Codex's entry struct is undocumented and version-specific, and `data`
      # above already lists this gateway's models in the documented shape.
      "models" => []
    }

    conn
    |> put_resp_header("cache-control", "private, no-store")
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(body))
  end

  # `GET /v1beta/models[/{model}]` in the Gemini API's own shape (ADR-0294),
  # from the same catalogue `GET /v1/models` lists. Every entry is a chat
  # route the Gemini wire can address; a model the key cannot use is absent,
  # so naming one answers Google's 404.
  defp list_gemini_models(conn, key, token, model) do
    client_credential? = Upstream.client_auth_headers(conn, token) != []

    models =
      key
      |> ModelCatalog.entries_for_request(client_credential?)
      |> ProfileAccess.catalogue(key)
      |> Enum.map(&gemini_model/1)

    conn = put_resp_header(conn, "cache-control", "private, no-store")

    case model do
      nil ->
        Response.json_resp(conn, 200, %{"models" => models})

      id ->
        name = "models/" <> String.replace_prefix(id, "models/", "")

        case Enum.find(models, &(&1["name"] == name)) do
          nil ->
            {status, body} = Gemini.error_body(:not_found_error, "model #{id} is not served", nil)
            Response.json_resp(conn, status, body)

          entry ->
            Response.json_resp(conn, 200, entry)
        end
    end
  end

  defp gemini_model(entry) do
    %{
      "name" => "models/" <> entry["id"],
      "baseModelId" => entry["id"],
      "displayName" => entry["display_name"] || entry["id"],
      "supportedGenerationMethods" => ["generateContent", "streamGenerateContent", "countTokens"]
    }
    |> put_limit("inputTokenLimit", entry["max_input_tokens"])
    |> put_limit("outputTokenLimit", entry["max_tokens"])
  end

  defp put_limit(map, key, value) when is_integer(value), do: Map.put(map, key, value)
  defp put_limit(map, _key, _value), do: map

  # The alias declares the intent; a client may override it per request, which
  # is what makes one alias usable by both an interactive session and a batch
  # job without declaring two. An intent's constraints have already absorbed
  # the same header (`Intent.constraints/3`), so the two agree by construction.
  defp resolve_slo(_conn, _model, %{intent: %Intent{}, constraints: %{slo_ms: slo}}), do: slo

  defp resolve_slo(conn, model, intent_request) do
    case Ingress.first_header(conn, ["x-ixway-latency-slo-ms"]) do
      nil -> declared_slo(model, intent_request)
      value -> parse_slo(value) || declared_slo(model, intent_request)
    end
  end

  defp declared_slo(_model, %{constraints: %{slo_ms: slo_ms}}), do: slo_ms

  defp declared_slo(model, _intent_request) do
    case Registry.model_alias(model) do
      {:ok, model_alias} -> ModelAlias.slo_ms(model_alias)
      _other -> nil
    end
  end

  defp parse_slo(value) do
    case Integer.parse(value) do
      {ms, ""} when ms > 0 -> ms
      _other -> nil
    end
  end

  # A turn's length, for strategies that rank on how far a conversation has
  # run. Codex's `/v1/responses` body has no top-level `messages` — its turn
  # is `input` — so both are counted rather than reading the Responses
  # dialect as a one-message conversation forever (ADR-0025).
  defp system_one_task_key(conn, owner, session) do
    case Ingress.first_header(conn, ["x-ixway-task-id"]) do
      task when is_binary(task) and byte_size(task) in 1..128 and is_binary(session) ->
        SystemOneConfig.fingerprint({owner, session, task})

      _ ->
        nil
    end
  end

  defp message_count(%{"messages" => messages}) when is_list(messages), do: length(messages)
  defp message_count(%{"input" => input}) when is_list(input), do: length(input)
  defp message_count(_parsed), do: 0

  defp resolve_intent_request(conn, model, key, required) do
    case IntentResolution.resolve(model, key) do
      {:ok, %{intent: nil}} = direct -> direct
      {:ok, resolution} -> constrain_intent(conn, resolution, required)
      error -> error
    end
  end

  defp constrain_intent(conn, resolution, required) do
    headers =
      Map.new(
        [
          "x-ixway-capability",
          "x-ixway-residency",
          "x-ixway-latency-slo-ms",
          "x-ixway-max-cost-per-mtok",
          "x-ixway-required-capabilities"
        ],
        &{&1, Ingress.first_header(conn, [&1])}
      )

    with {:ok, overrides} <- Intent.parse_headers(headers) do
      constraints =
        Intent.constraints(resolution.intent, overrides, required, resolution[:requested_class])

      {:ok, Map.put(resolution, :constraints, constraints)}
    end
  end

  defp disclose_resolution(conn, session, decision) do
    selected = decision.selected

    conn
    |> put_resp_header("x-ixway-session-id", session.id)
    |> put_resp_header("x-ixway-resolved-model", selected.model)
    |> put_resp_header("x-ixway-resolved-backend", selected.backend)
    |> put_resp_header("x-ixway-policy", to_string(decision.policy_id))
    |> put_resp_header("x-ixway-resolution-reason", resolution_reason(decision))
    |> put_resp_header("x-ixway-decision-id", decision.decision_id)
  end

  # The levels a default can come from (ADR-0086 decision 1, ADR-0250
  # decision 4).
  @default_levels [
    :key_default_intent,
    :principal_default_intent,
    :unit_default_intent,
    :project_default_intent
  ]

  # `reason` carries why the candidates are in the order they are; a default
  # is why the request became an intent at all, and the only signal a client
  # gets that the model it named was reinterpreted. It is disclosed only where
  # it would otherwise read as plain declared order — a pin or a measured
  # reorder is the more specific answer and keeps the header. The level is
  # disclosed with it, exactly as the key level's already was.
  defp resolution_reason(%{resolved_via: via, reason: :declared_order})
       when via in @default_levels,
       do: to_string(via)

  defp resolution_reason(decision), do: to_string(decision.reason)

  defp mark_default(decision, %{via: via} = intent_request) when via in @default_levels do
    %{
      decision
      | resolved_via: via,
        constraints: put_policy(decision.constraints, intent_request[:policy])
    }
  end

  # `resolved_via` is already `:explicit` here — the default declined to
  # apply, so `Router.route/2` took the explicit path — and the marker is what
  # separates "this key had no default" from "it had one and ixway did not
  # know the model". Settlement and `mix ixway.audit` read it, and the policy
  # rides along so the audit can name the level that declined.
  defp mark_default(decision, %{via: :unknown_model_fail_open} = intent_request) do
    constraints =
      decision.constraints
      |> Map.put(:unknown_model, :fail_open)
      |> put_policy(intent_request[:policy])

    %{decision | constraints: constraints}
  end

  defp mark_default(decision, _intent_request), do: decision

  # Ids and a path, never a display name: a routing decision is not a place to
  # store a person's name (ADR-0086 decision 5). The key level records no
  # `policy` key at all — the credential is already `key_id` on the row.
  defp put_policy(constraints, nil), do: constraints

  defp put_policy(constraints, policy) do
    recorded =
      policy
      |> Map.take([
        :level,
        :principal_id,
        :unit_id,
        :unit_path,
        :project_id,
        :override,
        :displaced
      ])
      |> drop_plain_override()

    Map.put(constraints, :policy, recorded)
  end

  # ADR-0090 decision 4 records `override: true` and, where there was one,
  # what it displaced. An *ordinary* default records neither key: the entry
  # carries `override: false` so the plug can read the flag, but writing that
  # onto every policy-routed decision would change ADR-0086's recorded shape
  # for every deployment that set no override.
  defp drop_plain_override(%{override: true} = recorded), do: recorded
  defp drop_plain_override(recorded), do: Map.drop(recorded, [:override, :displaced])

  ## Body reading

  # Every return carries the most advanced conn the read produced, because
  # the reply has to go out on it (see `handle_admitted/3`): an error tuple
  # without the conn is how a refusal ends up draining a consumed body.
  defp read_raw_body(conn, acc \\ [], size \\ 0) do
    SensitiveErrorBoundary.with_conn(conn, fn -> read_body_chunk(conn, acc, size) end)
  end

  defp read_body_chunk(conn, acc, size) do
    max_body_bytes = max_body_bytes()

    case read_body(conn, length: 8_000_000, read_length: 1_000_000) do
      {:ok, chunk, conn} ->
        cond do
          size + byte_size(chunk) > max_body_bytes -> {:error, conn, :body_too_large}
          # A body that arrived in one read is already the binary: flattening
          # `[[], chunk]` copied all of it for nothing.
          acc == [] -> {:ok, conn, chunk}
          true -> {:ok, conn, IO.iodata_to_binary([acc, chunk])}
        end

      {:more, chunk, conn} ->
        if size + byte_size(chunk) > max_body_bytes do
          {:error, conn, :body_too_large}
        else
          read_raw_body(conn, [acc, chunk], size + byte_size(chunk))
        end

      {:error, _reason} ->
        # A read failure is a truncated upload or a socket timeout, not a
        # syntax error. Reporting it as "not valid JSON" sent people looking at
        # their payload for a fault that was in the connection. The conn is
        # the last one that read successfully; its framing is no longer
        # trustworthy, and `body_refusal/4` closes the connection for it.
        {:error, conn, :body_read_failed}
    end
  end

  defp max_body_bytes do
    Settings.value!("gateway.max_body_bytes") || @default_max_body_bytes
  end

  # A Responses body can name provider-stored state, so it is read the way
  # any provider might read it.
  defp decode_body(:responses, raw_body), do: RequestBody.decode_readings(raw_body)

  defp decode_body(_dialect_id, raw_body) do
    with {:ok, parsed} <- RequestBody.decode(raw_body), do: {:ok, parsed, nil}
  end

  defp fetch_model(%{"model" => model}) when is_binary(model) and model != "", do: {:ok, model}
  defp fetch_model(_parsed), do: {:error, :no_model}

  # The two per-key admissions, each widened on refusal only by the model
  # the client asked for, so the recorded refusal names it. The success path
  # is the call it always was.
  defp admit_rate(key, parsed) do
    case RateLimit.check_and_admit(key) do
      :ok ->
        :ok

      {:error, {:rate_limited, key, dimension, retry_after}} ->
        {:error, {:rate_limited, key, dimension, retry_after, parsed["model"]}}
    end
  end

  # Embeddings answer one JSON body (ADR-0293). A `stream: true` would be
  # relayed and settled as SSE that never arrives, so it is refused here.
  defp admit_shape(:embeddings, %{"stream" => true}), do: {:error, :embeddings_stream}
  defp admit_shape(_kind, _parsed), do: :ok

  # A Responses id Ixway minted on a translated route (`resp_ixway_…`, and the
  # `msg_ixway_` / `fc_ixway_` / `rs_ixway_` items in it) names nothing any
  # provider stored. Sent on, it would 400 at a native backend with a
  # provider message naming an id the client never got from that provider,
  # or be dropped silently by a translated one.
  defp admit_stored_reference(:responses, %{} = parsed) do
    if translated_id?(parsed["previous_response_id"]) or
         translated_item_reference?(parsed["input"]),
       do: {:error, :translated_reference},
       else: :ok
  end

  defp admit_stored_reference(_dialect_id, _parsed), do: :ok

  defp translated_item_reference?(input) when is_list(input),
    do: Enum.any?(input, &(Responses.item_reference?(&1) and translated_id?(&1["id"])))

  defp translated_item_reference?(_input), do: false

  @translated_id_prefixes ~w(resp_ixway_ msg_ixway_ fc_ixway_ rs_ixway_)

  defp translated_id?(id) when is_binary(id),
    do: String.starts_with?(id, @translated_id_prefixes)

  defp translated_id?(_id), do: false

  defp admit_budget(key, decision, raw_body, parsed) do
    estimate = Budget.estimate_decision_micro(decision, raw_body, Quotes.output_cap(parsed))
    enforce_budget(key, parsed["model"], estimate)
  end

  defp enforce_budget(key, model, estimate) do
    case Budget.enforce(key, estimate) do
      :ok ->
        :ok

      {:error, {:budget_exhausted, refusal}} ->
        {:error, {:budget_refused, refusal, model}}
    end
  end

  # ADR-0271: an observe-only key's body goes upstream as the client sent it,
  # less only the reasoning-marker scrub. Both records name the passthrough
  # arm, and the prompt-cache one says why.
  defp place_prompt_cache(key, body, kind, dialect_id, session, policy, decision) do
    if Key.observe_only?(key),
      do: %PromptCache.Result{
        arm: :passthrough,
        outcome: :passthrough,
        reason: :observe_only,
        body: body
      },
      else:
        PromptCache.apply(
          body,
          kind,
          dialect_id,
          session,
          policy,
          prompt_cache_opts(decision, dialect_id, key.id)
        )
  end

  defp shape_body(key, body, kind, dialect_id, session, policy) do
    if Key.observe_only?(key),
      do: %Shape.Result{arm: :passthrough, outcome: :passthrough, body: body},
      else: Shape.apply(body, kind, dialect_id, session, policy, owner: key.id)
  end

  defp prompt_cache_opts(%{candidates: [%{backend: backend_id, model: model}]}, dialect, key_id)
       when dialect in [:responses, :openai_chat] do
    native_openai =
      case Registry.dispatch_backend(backend_id) do
        {:ok,
         %Backend{provider: :openai, dialect: ^dialect, subscription: nil, codex_account_id: nil}} ->
          true

        _ ->
          false
      end

    [native_openai: native_openai, virtual_key_id: key_id, model: model]
  end

  defp prompt_cache_opts(_decision, _dialect, key_id), do: [virtual_key_id: key_id]
end
