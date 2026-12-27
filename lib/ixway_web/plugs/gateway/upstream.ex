defmodule IxwayWeb.Plugs.Gateway.Upstream do
  @moduledoc """
  Chooses the wire path, prepares a single upstream request and supplies
  the credentials current at dispatch. Matching dialects retain the
  forwarded bytes unless an explicit model or reasoning change applies.
  """

  import Plug.Conn

  alias Ixway.Dialect.Gemini
  alias Ixway.Dialect.Json
  alias Ixway.Egress
  alias Ixway.Gateway.Backend
  alias Ixway.Gateway.CodexAccounts
  alias Ixway.Gateway.Fallback
  alias Ixway.Gateway.Forwarding
  alias Ixway.Gateway.Key
  alias Ixway.Gateway.Keys
  alias Ixway.Gateway.PassthroughBasis
  alias Ixway.Gateway.Policy
  alias Ixway.Gateway.Qualification.Work
  alias Ixway.Gateway.ReasoningDefaults
  alias Ixway.Gateway.Registry
  alias Ixway.Gateway.RoutingDecision
  alias Ixway.Gateway.Subscription
  alias Ixway.Gateway.SubscriptionPool
  alias Ixway.Gateway.SubscriptionQuota
  alias Ixway.PromptCache
  alias Ixway.Security.Bearer
  alias Ixway.SemanticCache
  alias IxwayWeb.Plugs.Gateway.Ingress
  alias IxwayWeb.Plugs.Gateway.Qualification
  alias IxwayWeb.Plugs.Gateway.StoredOwnership

  @deployment_identity_fields ~w(base_url auth dialect provider transport_provider engine
    resource_group resource_authority replica_group deployment_revision model_profiles location models served_models
    credentials provider_options upstream_path api_prefix receive_timeout_ms supports_count_tokens
    codex_account_id subscription)a

  # Request headers never forwarded upstream. accept-encoding is *replaced*
  # (identity) rather than forwarded — the documented capture carve-out.
  # Credential headers are handled by backend auth mode.
  @provider_credential_headers ~w(authorization x-api-key x-goog-api-key api-key xi-api-key)
  @strip_request_headers ~w(host content-length accept-encoding connection keep-alive te trailer
                            transfer-encoding upgrade proxy-authorization cookie set-cookie
                            x-ixway-key x-ixway-quote x-ixway-receipt-token x-ixway-max-cost-usd)
  # Headers a proxy in front of ixway stamps on the hop *into* it: the
  # client's address and country, the edge's ray and loop counter, an
  # internal pod name, and Cloudflare Access's identity assertion. Relayed,
  # they hand every end user's IP to the provider, and `cdn-loop` tells a
  # Cloudflare-fronted provider the request already crossed Cloudflare. Named
  # one by one rather than by `cf-` prefix, because `cf-aig-*` is what a
  # client sends *to* a Cloudflare-hosted upstream (ADR-0177). The
  # `x-forwarded-` family is stripped by prefix below.
  @strip_proxy_headers ~w(forwarded via x-real-ip true-client-ip x-client-ip x-cluster-client-ip
                          cdn-loop cf-connecting-ip cf-connecting-ipv6 cf-pseudo-ipv4 cf-ray
                          cf-visitor cf-worker cf-ew-via cf-warp-tag-id cf-ipcountry cf-ipcity
                          cf-ipcontinent cf-iplatitude cf-iplongitude cf-postal-code cf-metro-code
                          cf-region cf-region-code cf-timezone cf-access-jwt-assertion
                          cf-access-authenticated-user-email cf-access-client-id
                          cf-access-client-secret)

  # A stream's request process lives for the stream, minutes of it, and keeps
  # whatever it references. The parsed body costs more than the raw one — a
  # string with an escape is copied out of it — and planning leaves garbage a
  # quiet relay may never collect: measured at 3.5–4.8 MB resident for a
  # 1.25 MB body. Every reader after planning takes what it needs from the
  # context's precomputed fields, except
  # translation egress (ReqLLM re-encodes from the parsed structure) and the
  # semantic cache (it keys on it). So the map is kept only when one of those
  # can run, and otherwise released and collected before the attempt loop —
  # a collection over a small live set, since the plan's garbage goes with it.
  @doc "Releases the decoded request when no remaining attempt or cache lookup needs it."
  @spec release_parsed(context :: map()) :: map()
  def release_parsed(context) do
    if keeps_parsed?(context) do
      context
    else
      context = %{context | parsed: nil}
      :erlang.garbage_collect()
      context
    end
  end

  defp keeps_parsed?(context) do
    Map.get(context.key, :status) == "qualified" or
      (not context.stream and SemanticCache.enabled?()) or
      Enum.any?(
        context.decision.candidates ++ Map.get(context, :deferred_locals, []),
        &translates?(context, &1)
      )
  end

  defp translates?(context, target) do
    case Registry.dispatch_backend(target.backend) do
      {:ok, backend} ->
        Work.protected?(backend) or egress_module(context, backend) == {:ok, Egress.ReqLLM}

      :error ->
        false
    end
  end

  # The parsed body, decoded again if `release_parsed/1` let it go. Only a
  # model splice that could not find its key (the fidelity-losing fallback)
  # or a semantic cache switched on mid-request can get here without it.
  @doc "Reads the original decoded body, reconstructing it only if it was released."
  @spec parsed!(context :: map()) :: map()
  def parsed!(%{parsed: %{} = parsed}), do: parsed
  def parsed!(%{raw_body: raw_body}), do: Jason.decode!(raw_body)

  # The reason a target cannot serve stored state, or nil. A target whose
  # backend is gone or whose route skips it anyway is left to the loop, which
  # records that reason instead.
  @doc "Reports why a candidate cannot continue provider-stored state, if applicable."
  @spec stored_state_skip(context :: map(), target :: RoutingDecision.target()) :: atom() | nil
  def stored_state_skip(context, target) do
    with {:ok, backend} <- Registry.dispatch_backend(target.backend),
         :ok <- codex_request_supported(backend, context),
         {:ok, module} <- egress_module(context, backend),
         :ok <- stored_state_supported(context, backend, target, module) do
      nil
    else
      {:error, reason} -> reason
      _other -> nil
    end
  end

  # Legacy completions bodies are pre-templated prompts: translation would
  # apply a chat template on top of one, so cross-dialect candidates are
  # skipped rather than handed to ReqLLM — visible per attempt, and
  # `Ixway.Gateway.Unreachable` names the reason when nothing else served.
  #
  # Matched by `kind` rather than by dialect label: ADR-0036 split completions
  # off `openai_chat` as an *ingress* label only, and no backend declares it.
  # Matching on the label would refuse every candidate and 404 traffic that
  # has always been served.
  @doc "Chooses passthrough or translation, skipping candidates unable to preserve the request kind."
  @spec egress_module(context :: map(), backend :: Backend.t()) ::
          {:ok, module()} | {:skip, atom()}
  def egress_module(%{kind: :completions}, %Backend{dialect: :openai_chat}),
    do: {:ok, Egress.Passthrough}

  def egress_module(%{kind: :completions}, _backend),
    do: {:skip, :completions_passthrough_only}

  # ADR-0293. A backend's `upstream_path` overrides its chat path, so it says
  # nothing about where that server answers embeddings: such a backend is
  # skipped rather than sent an embeddings body at a chat endpoint.
  def egress_module(%{kind: :embeddings}, %Backend{dialect: :openai_chat, upstream_path: nil}),
    do: {:ok, Egress.Passthrough}

  def egress_module(%{kind: :embeddings}, _backend),
    do: {:skip, :embeddings_passthrough_only}

  # ADR-0294. A Gemini-wire backend (provider-native Google AI Studio)
  # takes the client's bytes. Anything else translates, except what cannot:
  # a token count and a JSON-array stream have no translated form, and a
  # `cachedContent` reference names a prompt that lives on Google's side.
  def egress_module(%{dialect_id: :gemini} = context, backend) do
    cond do
      Backend.gemini_wire?(backend) ->
        {:ok, Egress.Passthrough}

      context.kind == :count_tokens ->
        {:skip, :gemini_passthrough_only}

      context.gemini.method == :stream and not context.gemini.sse ->
        {:skip, :gemini_passthrough_only}

      context.gemini.cached_content ->
        {:skip, :gemini_passthrough_only}

      true ->
        {:ok, Egress.ReqLLM}
    end
  end

  def egress_module(%{dialect_id: dialect_id}, %Backend{dialect: dialect_id}),
    do: {:ok, Egress.Passthrough}

  def egress_module(_context, _backend), do: {:ok, Egress.ReqLLM}

  # `trace_context` lives in the backend's forwarding policy now; it stays a
  # top-level identity field so an existing semantic-cache identity is
  # unchanged. Pinned headers reach identity as forwarded protocol headers.
  @doc "Projects the deployment settings used for both cache identity and post-wait comparison."
  @spec deployment_identity(backend :: Backend.t()) :: map()
  def deployment_identity(backend) do
    backend
    |> Map.take(@deployment_identity_fields)
    |> Map.put(:trace_context, Backend.trace_context(backend))
  end

  ## Upstream request construction

  @doc "Builds the wire request and records the reasoning treatment chosen for this attempt."
  @spec prepare(
          context :: map(),
          backend :: Backend.t(),
          target :: RoutingDecision.target(),
          egress :: module()
        ) :: {:ok, map(), Egress.Request.t()} | {:error, term()}
  def prepare(context, %Backend{} = backend, target, egress_module) do
    url = request_url(context, backend, target.model)

    # The shaped body when the session is on that arm, else the client's own
    # binary. The model splice rides on top of it — a top-level key, outside
    # any span shaping touches. A Gemini body names no model: a reroute
    # changes its URL instead.
    body =
      if target.model == context.decision.requested_model or context.dialect_id == :gemini do
        context.forwarded_body
      else
        rewrite_model(context, target.model)
      end

    # Only translation re-encodes from the parsed structure; a passthrough
    # attempt relays bytes and carries none.
    parsed_body = if(egress_module == Egress.ReqLLM, do: translated_body(context, backend))

    {body, parsed_body, reasoning} =
      reasoning_default(context, backend, target, egress_module, body, parsed_body)

    with :ok <- SubscriptionPool.authorize_current(backend, context.key.id),
         :ok <- subscription_model_supported(backend, target.model),
         {:ok, _} <-
           Subscription.authorize(
             backend,
             Ingress.priority(context.conn)
           ),
         :ok <- codex_request_supported(backend, context),
         :ok <- stored_state_supported(context, backend, target, egress_module),
         :ok <- StoredOwnership.check_attempt(context, target),
         {:ok, auth_headers} <-
           scoped_backend_auth_headers(backend, context, target) do
      headers = forward_headers(context.conn, backend, context.key) ++ auth_headers

      request = %Egress.Request{
        method: "POST",
        url: url,
        headers: headers,
        body: body,
        backend: backend,
        parsed_body: parsed_body,
        reasoning_default: reasoning,
        ingress_dialect: context.dialect_id,
        stored_state: stored_state?(context),
        target_model: target.model,
        kind: context.kind,
        stream: context.stream,
        safety_fallback:
          Fallback.inspect_refusal?(
            context.decision,
            context.key,
            target,
            Map.get(context, :usage_permit)
          )
      }

      request = apply_backend_receive_timeout(request, backend)
      {:ok, record_reasoning_default(context, request.reasoning_default), request}
    end
  end

  # A model's reasoning default (ADR-0272), decided per attempt because the
  # model is known only now, and applied to this attempt's body alone — never
  # to `raw_body` or `forwarded_body`. This is the one call that applies it.
  # An observe-only key's body goes upstream as the client sent it (ADR-0271):
  # the default is decided, so the record says what was withheld, and not
  # applied. A qualification key's body is the one its trial measured.
  defp reasoning_default(context, backend, target, egress_module, body, parsed_body) do
    setting = Backend.model_setting(backend, target.model)
    wire = reasoning_wire(context, backend, egress_module)

    cond do
      Map.get(context.key, :status) == "qualified" ->
        {body, parsed_body, :none}

      Key.observe_only?(context.key) ->
        decision =
          case ReasoningDefaults.decide(context.reasoning_facts, setting, wire) do
            {:apply, _default} -> {:skip, "observe_only"}
            other -> other
          end

        {body, parsed_body, decision}

      true ->
        ReasoningDefaults.apply(context.reasoning_facts, setting, wire, body, parsed_body)
    end
  end

  defp reasoning_wire(context, backend, Egress.ReqLLM) do
    provider =
      case Backend.req_llm_provider(backend) do
        {:ok, provider} -> provider
        _ -> nil
      end

    {:translated, context.dialect_id, provider}
  end

  defp reasoning_wire(context, _backend, _passthrough), do: {:passthrough, context.dialect_id}

  # The last attempt's decision is the one the request was served with.
  defp record_reasoning_default(context, decision) do
    features =
      case ReasoningDefaults.record(decision) do
        nil -> Map.delete(context.decision.feature_values, :reasoning_default)
        record -> Map.put(context.decision.feature_values, :reasoning_default, record)
      end

    %{context | decision: %{context.decision | feature_values: features}}
  end

  defp translated_body(context, backend) do
    parsed = parsed!(context)

    with {:ok, :openai_codex} <- Backend.req_llm_provider(backend),
         false <- Key.observe_only?(context.key),
         false <- Map.has_key?(parsed, "prompt_cache_key"),
         session_id when is_binary(session_id) <- Policy.assignment_key(context.session) do
      Map.put(parsed, "prompt_cache_key", PromptCache.session_key(context.key.id, session_id))
    else
      _ -> parsed
    end
  end

  defp subscription_model_supported(%{subscription: nil}, _model), do: :ok

  defp subscription_model_supported(backend, model) do
    if Backend.serves?(backend, model), do: :ok, else: {:error, :subscription_model_unavailable}
  end

  defp scoped_backend_auth_headers(%{codex_account_id: nil}, _context, _target),
    do: {:ok, []}

  defp scoped_backend_auth_headers(backend, context, target) do
    priority = Ingress.priority(context.conn)

    case authorize_codex(backend.codex_account_id, context, target, priority) do
      {:ok, headers, _evidence} -> {:ok, headers}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Checks the current account policy and credit permission for the target."
  @spec authorize_codex(
          id :: String.t(),
          context :: map(),
          target :: RoutingDecision.target(),
          priority :: atom()
        ) :: {:ok, list(), map()} | {:error, atom()}
  def authorize_codex(id, context, target, priority),
    do:
      CodexAccounts.authorize(
        id,
        context.key.id,
        target.model,
        priority,
        codex_credit_allowed?(context)
      )

  @doc "Tests for an active, unbudgeted key without a usage permit or quote."
  @spec codex_credit_allowed?(context :: map()) :: boolean()
  def codex_credit_allowed?(%{key: %{status: "active", budget_usd: nil}} = context) do
    is_nil(Map.get(context, :usage_permit)) and
      is_nil(context.decision.feature_values[:quote])
  end

  def codex_credit_allowed?(_context), do: false

  defp recheck_codex_credit_key(context, %{codex_cost_basis: :codex_purchased_credits}) do
    id = context.key.id

    case Ingress.authenticate(context.conn) do
      {:ok, %{id: ^id, status: "active", budget_usd: nil}, _, _} -> :ok
      _ -> {:error, :authorization_changed}
    end
  end

  defp recheck_codex_credit_key(_context, _evidence), do: :ok

  defp codex_request_supported(%{codex_account_id: nil}, _context), do: :ok
  # A skip, not a refusal: another candidate in the same route may hold the
  # state (`Ixway.Gateway.Unreachable` answers when none does).
  defp codex_request_supported(_backend, context) do
    if stored_state?(context), do: {:error, :codex_requires_full_history}, else: :ok
  end

  @doc "Checks whether this request needs a provider-native state reference."
  @spec stored_state?(context :: map()) :: boolean()
  def stored_state?(context), do: Map.get(context, :stored_state?, false)

  # Decided before dispatch, so a translated candidate never queues for a slot
  # it would not use. Passthrough reaches a Responses backend as-is.
  defp stored_state_supported(context, backend, target, Egress.ReqLLM) do
    if stored_state?(context) and
         not Egress.ReqLLM.native_responses_target?(backend, target.model),
       do: {:error, :stored_state_requires_responses},
       else: :ok
  end

  defp stored_state_supported(_context, _backend, _target, _egress_module), do: :ok

  # A Gemini-wire backend is addressed per request: version, model and
  # operation are all in the path (ADR-0294).
  defp request_url(%{dialect_id: :gemini, gemini: route} = context, %Backend{} = backend, model)
       when is_map(route) do
    if Backend.gemini_wire?(backend) do
      Gemini.api_root(backend.base_url) <>
        Gemini.upstream_path(route, model) <> forwarded_query(context, backend)
    else
      request_url(%{context | dialect_id: nil}, backend, model)
    end
  end

  defp request_url(_context, %Backend{base_url: nil}, _model), do: nil

  defp request_url(context, %Backend{} = backend, _model) do
    path = Backend.upstream_path(backend, context.dialect.upstream_path(context.kind))
    String.trim_trailing(backend.base_url, "/") <> path <> forwarded_query(context, backend)
  end

  defp forwarded_query(context, backend) do
    case context.conn |> client_query() |> Forwarding.query(backend.forwarding) do
      "" -> ""
      forwarded -> "?" <> forwarded
    end
  end

  # `key` is a credential on the Gemini wire, and on a Gemini route an Ixway
  # one: it is never relayed (ADR-0294).
  defp client_query(%Plug.Conn{private: %{ixway_gemini: %{}}} = conn),
    do: Gemini.forwardable_query(conn.query_string)

  defp client_query(conn), do: conn.query_string

  # Per-backend idle guard: a cloud API silent for ten minutes is
  # dead, a slow local model is healthy — one global timeout cannot say both.
  # The 600s default stays solely in the Egress.Request struct; a backend
  # that declares nothing inherits it untouched.
  defp apply_backend_receive_timeout(request, %Backend{receive_timeout_ms: nil}), do: request

  defp apply_backend_receive_timeout(request, %Backend{receive_timeout_ms: ms}),
    do: %{request | receive_timeout: ms}

  # Iodata sharing the forwarded body, not a copy of it: the relay holds the
  # upstream request for the stream's life, and a rerouted multi-megabyte
  # body used to be kept twice to change one short string.
  defp rewrite_model(context, new_model) do
    case Json.splice_top_level_string(context.forwarded_body, "model", new_model) do
      {:ok, spliced} ->
        spliced

      :error ->
        # Fallback rewrite loses byte fidelity; observable, never silent.
        :telemetry.execute([:ixway, :gateway, :body_rewrite_fallback], %{count: 1}, %{})
        Jason.encode!(Map.put(parsed!(context), "model", new_model))
    end
  end

  # Client-passthrough (OAuth) mode: the caller's own credentials are the upstream
  # credentials and go up verbatim — except the ixway virtual key itself,
  # which must never reach a third-party provider. Credential headers are
  # stripped by forward_headers/2 in every mode, so this is the single place
  # they are (re-)added; adding them in both places sent each one twice, and
  # a duplicated Authorization header is a 401 on any upstream that joins
  # duplicates (forward the credential verbatim, not twice).
  defp backend_auth_headers(
         %Backend{auth: :client_passthrough},
         conn,
         ixway_token,
         _model
       ),
       do: {:ok, client_auth_headers(conn, ixway_token)}

  defp backend_auth_headers(backend, _conn, _ixway_token, model) do
    case Backend.resolve_auth(backend, model) do
      {:headers, headers} -> {:ok, headers}
      :provider -> {:ok, []}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Returns provider credentials after filtering out all recognized Ixway keys."
  @spec client_auth_headers(conn :: Plug.Conn.t(), ixway_token :: String.t() | nil) :: [
          {String.t(), String.t()}
        ]
  def client_auth_headers(conn, ixway_token) do
    for name <- @provider_credential_headers,
        value <- get_req_header(conn, name),
        not gateway_credential?(value, ixway_token) do
      {name, value}
    end
  end

  # Any ixway virtual key is a gateway credential, not just the one that
  # authenticated this request. A client presenting `x-ixway-key: A` while also
  # sending `x-api-key: B`, where B is a *different* ixway key, used to forward
  # B to the provider — leaking one tenant's gateway credential to a third
  # party. Contrived, but the check costs one ETS lookup on a path that already
  # did the same lookup to authenticate.
  # The auth scheme is case-insensitive (RFC 7235 section 2.1), so `bearer K`
  # is as much a gateway credential as `Bearer K`.
  defp gateway_credential?(value, ixway_token) do
    case Bearer.token(value) do
      {:ok, token} -> ixway_key?(token, ixway_token)
      :error -> ixway_key?(value, ixway_token)
    end
  end

  defp ixway_key?(token, ixway_token) do
    token == ixway_token or match?({:ok, _key}, Keys.authenticate(token))
  end

  @doc "Builds the credential-free protocol headers used on the wire and in cache identity."
  @spec forward_headers(conn :: Plug.Conn.t(), backend :: Backend.t(), key :: Key.t()) :: [
          {String.t(), String.t()}
        ]
  def forward_headers(conn, _backend, %{status: "qualified"}),
    do: Qualification.protocol_headers(conn)

  def forward_headers(conn, %{resource_authority: :qualified_v1}, _key),
    do: Qualification.protocol_headers(conn)

  def forward_headers(conn, backend, _key), do: forward_headers(conn, backend)

  defp forward_headers(conn, %Backend{} = backend) do
    # Credential headers are always stripped here; backend_auth_headers/4 is
    # the one authority on what credential goes upstream.
    strip =
      @strip_request_headers ++
        @strip_proxy_headers ++
        @provider_credential_headers ++ trace_headers_to_strip(Backend.trace_context(backend))

    forwarded =
      for {name, value} <- conn.req_headers,
          lower = String.downcase(name),
          lower not in strip,
          not String.starts_with?(lower, "x-ixway-"),
          not String.starts_with?(lower, "x-forwarded-") do
        {lower, value}
      end

    Forwarding.headers(forwarded, backend.forwarding) ++ [{"accept-encoding", "identity"}]
  end

  defp trace_headers_to_strip(:preserve), do: []
  defp trace_headers_to_strip(:strip), do: ["traceparent", "tracestate"]

  @doc "Refreshes account authority and credentials after waiting, then returns the outcome and billing evidence."
  @spec execute(
          context :: map(),
          backend :: Backend.t(),
          target :: RoutingDecision.target(),
          request :: Egress.Request.t(),
          egress :: module(),
          priority :: atom()
        ) :: {tuple(), map()}
  def execute(
        context,
        %{subscription: config} = backend,
        target,
        request,
        module,
        priority
      )
      when is_map(config) do
    # Recheck quota, pause and credential identity after any capacity wait.
    identity = Subscription.identity(backend)

    with {:ok, current} <- Registry.dispatch_backend(backend.id),
         true <- Subscription.identity(current) == identity,
         :ok <- SubscriptionPool.authorize(current, context.key.id),
         {:ok, evidence} <- Subscription.authorize(current, priority),
         {:ok, headers} <-
           backend_auth_headers(current, context.conn, context.token, target.model) do
      request = %{
        request
        | headers:
            Enum.reject(request.headers, fn {name, _} ->
              name in @provider_credential_headers
            end) ++ headers
      }

      result = module.execute(request, context.conn)

      case result do
        {kind, _, response} when kind in [:ok, :upstream_error] ->
          SubscriptionQuota.block(backend.id, identity, response.http_status)

        _ ->
          :ok
      end

      {result, evidence}
    else
      _ -> {{:capacity_error, :subscription_unavailable}, %{}}
    end
  end

  def execute(
        context,
        %{codex_account_id: nil} = backend,
        target,
        request,
        module,
        _priority
      ) do
    # Resolve credentials after queueing, including environment-backed secrets.
    case backend_auth_headers(backend, context.conn, context.token, target.model) do
      {:ok, headers} ->
        request = %{request | headers: request.headers ++ headers}
        {module.execute(request, context.conn), PassthroughBasis.evidence(backend, headers)}

      {:error, reason} ->
        {{:auth_error, reason}, %{}}
    end
  end

  def execute(context, backend, target, request, module, priority) do
    # Re-resolve AFTER the capacity wait: a token, policy or quota may have changed.
    with :ok <- SubscriptionPool.authorize_current(backend, context.key.id),
         result <-
           authorize_codex(backend.codex_account_id, context, target, priority),
         {:ok, headers, evidence} <- result,
         :ok <- recheck_codex_credit_key(context, evidence) do
      request = %{
        request
        | headers:
            Enum.reject(request.headers, fn {name, _} ->
              name in ["authorization", "chatgpt-account-id"]
            end) ++ headers
      }

      result = module.execute(request, context.conn)

      case result do
        {kind, _, response} when kind in [:ok, :upstream_error] ->
          CodexAccounts.block(
            backend.codex_account_id,
            evidence.codex_account_revision,
            response.http_status
          )

        _ ->
          :ok
      end

      {result, evidence}
    else
      {:error, reason} ->
        {{:capacity_error, reason}, %{}}
    end
  end
end
