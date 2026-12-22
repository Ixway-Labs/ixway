defmodule Ixway.Egress.ReqLLM do
  @moduledoc """
  Provider-native cross-dialect egress via ReqLLM (docs/architecture.md#transport-and-dialects).
  Backends may declare a registered ReqLLM provider or a catalogue identity. A
  backend with no `dialect` always uses this path; a backend that also declares
  a raw dialect retains Ixway's byte-faithful Finch fast path whenever the
  client already speaks it and comes here only for translation.

  The ingress body is parsed into Ixway's normalized chat struct, projected
  onto a ReqLLM context, executed through the backend's provider, and the
  response re-encoded in the *ingress* dialect. The stream encoder comes from
  `Ixway.Egress.StreamEncoder.for_dialect/1` (Anthropic SSE grammar, OpenAI
  chunks, or the Responses event tree), non-stream bodies from the matching
  `*_json` builder, and errors through `Ixway.Egress.ErrorMap` per ingress.
  This module implements chat generation; ReqLLM providers' unrelated image,
  audio, embedding, and rerank operations are outside the gateway contract.

  Responses targeting Codex or a provider-native OpenAI Responses surface
  already speak the upstream protocol. `Ixway.Egress.NativeResponses` and
  `Ixway.Egress.CodexResponses` retain native items in both client modes after
  model and credential preparation (ADR-0224, ADR-0226).

  ## Wrapper rules (all load-bearing)

  - The credential selected by Ixway's weighted shard logic is always passed
    explicitly. `auth: :none` sends a dummy key so ReqLLM cannot borrow a host
    credential; only `auth: :provider` grants its native ADC, SigV4, OAuth,
    or provider-environment chain (`load_dotenv: false` remains set).
  - `provider` is the logical routing/pricing identity. An explicit
    `transport_provider` may select a verified compatible encoder without
    changing that identity. Legacy dialect-only backends infer only their
    compatible Anthropic, OpenAI Chat, or OpenAI Codex transport; a wire shape
    does not claim logical provider or pricing identity.
  - An explicit backend `base_url` rides on the ReqLLM model unchanged, except
    an OpenAI Chat or (non-Codex) Responses backend names the server root and
    appends its API prefix (`/v1` unless `api_prefix` says otherwise).
    With none, the native provider owns its default endpoint. OpenAI Chat
    backends pin the Chat Completions surface so model heuristics cannot move
    them to Responses.
  - `provider_options` carry provider-specific settings and resolve explicit
    environment references immediately before dispatch. Missing references
    fail before a socket is opened.
  - `receive_timeout` is threaded from the egress request.
  - ReqLLM retries are disabled. Ixway's pre-first-byte candidate loop is the
    only retry/failover authority, avoiding multiplicative retries beneath a
    rate-limited shared pool.

  ## Translation scope

  Text, `system`, and the function tool round trip translate: definitions,
  assistant `tool_use` calls, and `tool_result` messages survive. Hosted and
  provider-defined tools with implicit schemas are dropped as `:tool_definition`
  losses. Unsupported content blocks also produce a
  `[:ixway, :egress, :translation_loss]` telemetry event (measurement
  `%{count: 1}`, metadata `%{dropped: kind}`) rather than crashing —
  translation loss is a first-class observable outcome. Thinking blocks
  are always dropped: signatures cannot survive translation. Response-side
  tool calls are encoded (`tool_use` blocks with `input_json_delta` streaming)
  since that costs nothing to keep correct.

  Response-side reasoning is relayed in the client's own reasoning container
  when `Ixway.Egress.TranslatedReasoning.visible?/2` says the client asked to
  see it, and is a `:reasoning` loss when it did not (ADR-0197). A container
  that carries a provider credential carries ixway's marker instead, which the
  passthrough relay strips if the client replays it to a native backend.

  ### `system[]` flattening, and why the fidelity rule does not bind here

  The byte-fidelity rule says never flatten `system[]` to a string.
  `project_system/1` does exactly that, deliberately: the rule exists because
  Anthropic strips a Claude Code attribution block from `system[0]`
  *positionally*, so merging drops whatever was merged with it. This path targets an OpenAI-shaped
  upstream, which has one system message and performs no positional stripping,
  so the harm the rule names cannot occur — and there is no array on the wire
  to preserve even in principle.

  What is genuinely lost is `cache_control` breakpoint placement, which is
  emitted as a `:cache_control` translation loss. The rule remains absolute on
  the passthrough path, where the body is relayed byte-verbatim and never
  reconstructed.

  ## Usage accounting

  Provider usage is normalized to the same Anthropic-shaped intermediate
  before it reaches either the client or settlement. OpenAI-family and Google
  input counts include cached tokens; Anthropic's native shape excludes them.
  ReqLLM preserves Anthropic's explicit `cache_read_input_tokens` /
  `cache_creation_input_tokens` keys even when that wire is reached through
  Bedrock, Vertex, or Azure, so those keys are the semantic discriminator and
  no cloud-provider allowlist is needed. Other cache detail shapes, including
  DeepSeek's `prompt_cache_hit_tokens`, are recognized before ReqLLM's generic
  `cached_tokens` fallback. Bedrock Converse reports uncached input and two
  separate cache meters. Its optional `cacheDetails` rows identify the write
  duration. Legacy responses with only a positive combined cache count stay
  UNPRICED.

  When the upstream never reported usage, none is invented (UNPRICED
  is first-class, never a silent $0): the normalized usage rides on the
  `Result.usage` field for settlement (`nil` when unknown), the streamed
  `message_delta` omits its `usage` object, and the non-stream body carries
  null token counts. ReqLLM itself fabricates an all-zero usage map for
  bodies without one, so an all-zero map is treated as unknown — absent
  beats wrong. The shared billing adapter also preserves completeness, mixed
  cache durations and other reported billing meters. Some pinned provider
  decoders still pad absent fields before normalization; ambiguous translated
  zero counts stay incomplete until raw presence survives those decoders.

  `count_tokens` requests are refused up front (`:count_tokens_unsupported`):
  translating one would run a full generation — burning real tokens — to
  answer a counting question, and the gateway's candidate loop handles the
  error like any other pre-first-byte failure.

  Failover contract: on an upstream error detected before anything reached
  the client, the conn is untouched and the translated error returns as
  `{:upstream_error, conn, result}`; after the first relayed byte, errors
  travel in-band as an `event: error` frame with no `message_stop`.

  ## Keepalives (ADR-0175)

  The response is `:pending` until the first frame worth relaying, and a
  reasoning delta the client does not see is not one. So a model that thinks
  for two minutes sent the client nothing for two minutes, and an edge in
  front of ixway closed it. With `gateway.stream_keepalive_ms` on, events
  are read through an `Ixway.Egress.Pump` and each interval of silence
  writes an SSE comment (`Ixway.Egress.Keepalive`). The first one commits
  the 200 without content (`:committed`): an upstream error after that still
  returns for failover, carrying the committed conn, and the gateway writes
  it in-band; `message_start` waits for the first real frame as before.

  ## Relay granularity

  An encoder returns a *list* of frames per upstream event; the relay writes
  them as one `Plug.Conn.chunk/2` iodata call rather than one syscall per
  frame — the wire bytes are identical, iodata joins on the socket. The
  observation copy's cap and the `[byte_offset, ms]` timing entries account
  at the same granularity: one entry per write (per event), not per frame,
  and the cap admits or truncates whole events. Timings are only collected
  while the global raw-capture switch is on — their sole runtime consumer is
  the `raw_captures` insert — with the switch read once per request.
  """

  @behaviour Ixway.Egress

  alias Ixway.Chat
  alias Ixway.Dialect

  alias Ixway.Egress.{
    BillingUsage,
    CodexPrefix,
    CodexResponses,
    ErrorMap,
    Keepalive,
    NativeResponses,
    ProviderFailure,
    Pump,
    Request,
    RequestControls,
    Result,
    StreamEncoder,
    StreamEnd,
    TranslatedReasoning
  }

  alias Ixway.Egress.ReqLLM.{Projection, Response}
  alias Ixway.Gateway.Backend
  alias Ixway.Metrics
  alias Ixway.Operator.Settings

  @impl true
  def execute(request, conn)

  def execute(%Request{} = request, conn) do
    case Backend.req_llm_provider(request.backend) do
      {:ok, _provider} ->
        translate_or_skip(request, conn)

      {:error, _reason} ->
        {:error, conn,
         {:unsupported_translation, request.ingress_dialect, request.backend.dialect}}
    end
  end

  defp translate_or_skip(request, conn) do
    if count_tokens_request?(request) do
      # Translating count_tokens would execute a full chat completion to
      # answer a counting question — burning real tokens. Absent beats
      # wrong: fail the attempt so the candidate loop moves on.
      {:error, conn, :count_tokens_unsupported}
    else
      translate(request, conn)
    end
  end

  # Guarded like `Egress.Passthrough.stream/3`: ReqLLM streams over Finch,
  # which *raises* on pool checkout timeout and exits on some transport
  # failures. Unhandled, that escapes the plug entirely, bypassing failover,
  # the cooldown, the error envelope and the settlement record. Projection can
  # raise too — `ReqLLM.Tool.new!/1` validates a client-supplied tool name.
  #
  # The window is pre-first-byte, since mid-stream failures arrive as `:error`
  # events, so returning a failover-able error is correct rather than hopeful.
  defp translate(%Request{} = request, conn) do
    dialect = Ixway.Dialect.module!(request.ingress_dialect)

    with {:ok, chat} <- dialect.parse_request(request.parsed_body || %{}),
         {:ok, auth_opts} <- resolve_auth_options(request),
         {:ok, provider_options} <- Backend.resolve_provider_options(request.backend),
         {:ok, model} <- build_model(request) do
      provider_options = codex_cache_options(provider_options, chat, request)

      execute_chat(request, conn, model, chat, auth_opts, provider_options)
    else
      {:error, reason} -> {:error, conn, reason}
    end
  rescue
    exception -> {:error, conn, Ixway.Egress.classify_transport_error(exception)}
  catch
    :exit, reason -> {:error, conn, Ixway.Egress.classify_transport_error({:exit, reason})}
  end

  # Codex's transport stores nothing (`store: false` is forced), so a
  # continuation of provider-stored context has nothing to continue there.
  defp execute_chat(
         %Request{ingress_dialect: :responses, stored_state: true},
         conn,
         %{provider: :openai_codex},
         _chat,
         _auth_opts,
         _provider_options
       ),
       do: {:error, conn, :stored_state_requires_responses}

  defp execute_chat(
         %Request{ingress_dialect: :responses} = request,
         conn,
         %{provider: :openai_codex} = model,
         _chat,
         auth_opts,
         provider_options
       ) do
    opts = request_options(auth_opts, provider_options, request)
    CodexResponses.execute(request, conn, model, opts)
  end

  defp execute_chat(request, conn, model, chat, auth_opts, provider_options) do
    if native_responses?(request, model) do
      NativeResponses.execute(
        request,
        conn,
        model,
        request_options(auth_opts, provider_options, request)
      )
    else
      execute_translated(request, conn, model, chat, auth_opts, provider_options)
    end
  end

  defp native_responses?(%Request{ingress_dialect: :responses}, %{provider: :openai} = model) do
    match?({:ok, :openai_responses, _, _}, ReqLLM.RequestPlan.openai_surface(model))
  end

  defp native_responses?(_request, _model), do: false

  @doc """
  Whether a Responses request routed to `backend` as `target_model` would take
  the native Responses relay, where provider-stored context survives. The
  gateway asks before dispatch, so a candidate that would translate is passed
  over without taking a dispatch slot; `execute/2` holds the same line.
  """
  @spec native_responses_target?(backend :: Backend.t(), target_model :: String.t()) ::
          boolean()
  def native_responses_target?(%Backend{} = backend, target_model) do
    request = %Request{
      method: "POST",
      url: nil,
      headers: [],
      body: "",
      backend: backend,
      ingress_dialect: :responses,
      target_model: target_model
    }

    case build_model(request) do
      {:ok, model} -> native_responses?(request, model)
      _error -> false
    end
  rescue
    # Unresolvable is not native; the plug asks this outside `translate/2`'s
    # guard, so a raise must not escape failover and settlement.
    _exception -> false
  end

  # Only the native Responses paths can carry the provider's access selection.
  # Key presence matters: even an explicit Standard selection or a value the
  # provider would reject must not become an implicit program choice.
  defp execute_translated(
         %Request{ingress_dialect: :responses, parsed_body: %{"access_programs" => _}},
         conn,
         _model,
         _chat,
         _auth_opts,
         _provider_options
       ),
       do: {:error, conn, :access_programs_require_responses}

  # Context a provider stored (`previous_response_id`, `conversation`,
  # `item_reference`) exists only where it was stored. Translated, the request
  # would reach this backend as its new turn alone and the reply would read as
  # a success, so the candidate is skipped like a missing capability.
  defp execute_translated(
         %Request{ingress_dialect: :responses, stored_state: true},
         conn,
         _model,
         _chat,
         _auth_opts,
         _provider_options
       ),
       do: {:error, conn, :stored_state_requires_responses}

  defp execute_translated(request, conn, model, chat, auth_opts, provider_options) do
    context = build_context(chat)

    opts =
      build_opts(chat, auth_opts, provider_options, request, model)
      |> CodexPrefix.options(request, model.provider)

    semantics = usage_semantics(request.backend, request.target_model, chat, provider_options)

    if request.stream,
      do: stream(request, conn, model, context, opts, semantics),
      else: generate(request, conn, model, context, opts, semantics)
  end

  # The gateway builds the upstream URL from the *ingress* dialect's path
  # (`Ixway.Dialect.Anthropic.upstream_path(:count_tokens)`), so the URL is
  # the one reliable kind marker on the egress request.
  defp count_tokens_request?(%Request{kind: :count_tokens}), do: true

  defp count_tokens_request?(%Request{url: url}) when is_binary(url) do
    case URI.parse(url) do
      %URI{path: path} when is_binary(path) ->
        String.ends_with?(path, "/messages/count_tokens")

      _uri ->
        false
    end
  end

  defp count_tokens_request?(%Request{}), do: false

  ## Request projection

  defp resolve_auth_options(%Request{backend: backend} = request) do
    case header_credential(request.headers) do
      {kind, credential} when is_binary(credential) ->
        explicit_auth_options(backend, kind, credential)

      nil ->
        resolve_backend_auth_options(backend)
    end
  end

  defp resolve_backend_auth_options(backend) do
    case Backend.resolve_auth(backend) do
      # :none yields no headers → dummy key; never ReqLLM's env fallback.
      {:headers, headers} -> resolve_header_auth_options(backend, headers)
      # The caller's own credential *is* the upstream one, and we reach here
      # only after finding none on the request. Named as a missing credential
      # so `Ixway.Gateway.Unreachable` answers configuration rather than
      # capacity; a dummy key would surface it as an opaque provider build
      # failure and cool a healthy backend. `auth: :none` keeps the dummy key,
      # because it declares no credential is wanted, not that one was lost.
      :client -> {:error, {:missing_credential, Backend.id(backend), :client_passthrough}}
      # Explicit operator grant to ReqLLM's native credential chain (ADC,
      # SigV4, OAuth files, or application/system provider keys).
      :provider -> {:ok, []}
      {:error, reason} -> {:error, reason}
    end
  end

  defp resolve_header_auth_options(backend, headers) do
    case header_credential(headers) do
      {kind, credential} -> explicit_auth_options(backend, kind, credential)
      nil -> {:ok, credential_options(backend, :api_key, "unused")}
    end
  end

  # Native adapters can treat an empty explicit token as permission to use
  # their ambient credential chain. A supplied blank credential is missing,
  # whereas auth:none deliberately receives the nonempty sentinel above.
  defp explicit_auth_options(backend, kind, credential) do
    if is_binary(credential) and String.trim(credential) != "" do
      {:ok, credential_options(backend, kind, credential)}
    else
      {:error, {:missing_credential, Backend.id(backend), :blank_credential}}
    end
  end

  defp header_credential(headers) do
    Enum.find_value(headers, fn {name, value} ->
      case {String.downcase(name), value} do
        {"authorization", "Bearer " <> token} ->
          {:bearer, token}

        {name, token} when name in ["x-api-key", "x-goog-api-key", "api-key", "xi-api-key"] ->
          {:api_key, token}

        _other ->
          nil
      end
    end)
  end

  # Most OpenAI-compatible providers call their Bearer secret an API key and
  # ReqLLM correctly formats it from `:api_key`. Anthropic and OpenAI Codex
  # are different: a Bearer credential is specifically OAuth and selecting
  # API-key mode would rewrite it to the wrong header. Dialect-matched calls
  # never enter here; this preserves their cross-dialect subscription path.
  # The pinned Ollama adapter deliberately omits authentication for local
  # servers. Explicit Cloud credentials must survive on both streaming and
  # non-streaming requests through its custom HTTP headers seam.
  @doc false
  @spec credential_options(map(), :bearer | :api_key, String.t()) :: keyword()
  def credential_options(backend, :bearer, credential) do
    case Backend.req_llm_provider(backend) do
      {:ok, :ollama} ->
        ollama_credential_options("authorization", "Bearer " <> credential, credential)

      {:ok, provider} when provider in [:anthropic, :openai_codex] ->
        [auth_mode: :oauth, access_token: credential]

      {:ok, :google_vertex} ->
        [access_token: credential]

      {:ok, :azure} ->
        [api_key: "Bearer " <> credential]

      _provider ->
        [api_key: credential]
    end
  end

  def credential_options(backend, :api_key, credential) do
    case Backend.req_llm_provider(backend) do
      {:ok, :ollama} -> ollama_credential_options("x-api-key", credential, credential)
      # These native adapters do not consume :api_key. Passing only the dummy
      # key for auth:none would instead select their host ADC/OAuth chain.
      {:ok, :google_vertex} -> [access_token: credential]
      {:ok, :openai_codex} -> [auth_mode: :oauth, access_token: credential]
      _provider -> [api_key: credential]
    end
  end

  defp ollama_credential_options(header, value, credential),
    do: [api_key: credential, req_http_options: [headers: [{header, value}]]]

  defp build_model(%Request{backend: backend, target_model: target_model})
       when is_binary(target_model) do
    with {:ok, provider} <- Backend.req_llm_provider(backend) do
      id = provider_model_id(backend, target_model)

      if match?({:ok, _}, ReqLLM.provider(provider)) do
        %{provider: provider, model: id}
        |> maybe_put_model_base_url(backend, provider)
        |> maybe_pin_wire_protocol(backend, provider)
        |> ReqLLM.model()
      else
        LLMDB.model(provider, id)
      end
    end
  end

  defp build_model(%Request{}), do: {:error, :no_target_model}

  defp provider_model_id(backend, target_model) do
    case Backend.logical_provider(backend) do
      nil ->
        target_model

      provider ->
        prefix = Atom.to_string(provider)

        case String.split(target_model, ":", parts: 2) do
          [^prefix, model_id] when model_id != "" -> model_id
          _unqualified -> target_model
        end
    end
  end

  defp maybe_put_model_base_url(attrs, %Backend{base_url: nil}, _provider), do: attrs

  # Raw OpenAI paths append `<prefix>/<operation>` to the server root, while
  # ReqLLM's OpenAI-shaped encoders take the API base and append only the
  # operation. Both read the backend's one API prefix (`/v1` by default), so
  # a provider whose compatible API is elsewhere is reached the same way on
  # either path. Codex's encoder owns its own `/codex/responses` layout, and
  # Anthropic's appends `/v1/messages` to the base its SDK takes.
  defp maybe_put_model_base_url(attrs, %Backend{dialect: :openai_chat} = backend, _provider),
    do: Map.put(attrs, :base_url, Backend.api_base_url(backend))

  defp maybe_put_model_base_url(attrs, %Backend{dialect: :responses} = backend, provider)
       when provider != :openai_codex,
       do: Map.put(attrs, :base_url, Backend.api_base_url(backend))

  defp maybe_put_model_base_url(attrs, %Backend{} = backend, _provider) do
    Map.put(attrs, :base_url, String.trim_trailing(backend.base_url, "/"))
  end

  defp maybe_pin_wire_protocol(attrs, %Backend{dialect: :openai_chat}, _provider),
    do: Map.put(attrs, :extra, %{"wire" => %{"protocol" => "openai_chat"}})

  # A Responses endpoint reached through the OpenAI encoder stays on the
  # Responses surface whatever the model id suggests.
  defp maybe_pin_wire_protocol(attrs, %Backend{dialect: :responses}, :openai),
    do: Map.put(attrs, :extra, %{"wire" => %{"protocol" => "openai_responses"}})

  defp maybe_pin_wire_protocol(attrs, %Backend{transport_provider: :openai}, :openai),
    do: Map.put(attrs, :extra, %{"wire" => %{"protocol" => "openai_chat"}})

  defp maybe_pin_wire_protocol(attrs, _backend, _provider), do: attrs

  @doc "Builds the ordered ReqLLM context with tool calls linked to their results."
  @spec build_context(chat :: Chat.Request.t()) :: ReqLLM.Context.t()
  defdelegate build_context(chat), to: Projection

  @doc "Projects tool definitions for the selected provider, recording unsupported shapes."
  @spec project_tools(tools :: [map()] | nil, provider :: atom() | nil) :: [ReqLLM.Tool.t()]
  defdelegate project_tools(tools, provider \\ nil), to: Projection

  @doc "Normalizes reported token counts according to the upstream cache accounting convention."
  @spec normalize_usage(usage :: map() | nil, semantics :: Response.semantics()) :: map() | nil
  defdelegate normalize_usage(usage, semantics \\ :wire_shape), to: Response

  defp build_opts(
         %Chat.Request{} = chat,
         auth_opts,
         provider_options,
         %Request{} = request,
         model
       ) do
    base = request_options(auth_opts, provider_options, request)
    {:ok, provider} = Backend.req_llm_provider(request.backend)
    tools = project_tools(chat.tools, provider)

    base
    |> put_output_limit(chat.max_tokens, request)
    |> put_present(:temperature, to_float(chat.temperature))
    |> put_present(:top_p, to_float(chat.top_p))
    |> put_present(:stop_sequences, chat.stop_sequences)
    |> put_present(:tools, tools)
    |> put_present(:tool_choice, Projection.tool_choice(chat.tool_choice, tools))
    |> put_present(:reasoning_effort, reasoning_effort(chat.thinking))
    |> RequestControls.apply(chat, provider, model)
    |> put_default_thinking(request.reasoning_default, provider)
  end

  # A model's thinking default (ADR-0272). Decided in the plug only for an
  # Anthropic provider, whose ReqLLM encoder takes the block as written; an
  # effort default arrives in the parsed body and is projected above.
  defp put_default_thinking(opts, {:apply, %{thinking: %{} = thinking}}, :anthropic) do
    thinking =
      case thinking do
        %{"type" => "enabled", "budget_tokens" => budget} ->
          %{type: "enabled", budget_tokens: budget}

        %{"type" => type} ->
          %{type: type}
      end

    Keyword.update(
      opts,
      :provider_options,
      [thinking: thinking],
      &Keyword.put(&1, :thinking, thinking)
    )
  end

  defp put_default_thinking(opts, _decision, _provider), do: opts

  defp codex_cache_options(provider_options, chat, request) do
    if Backend.req_llm_provider(request.backend) == {:ok, :openai_codex} do
      case chat.ext["prompt_cache_key"] do
        key when is_binary(key) and byte_size(key) > 0 ->
          Keyword.put(provider_options, :prompt_cache_key, key)

        _ ->
          provider_options
      end
    else
      provider_options
    end
  end

  defp request_options(auth_opts, provider_options, request) do
    # The gateway's candidate loop is the single retry authority. ReqLLM's
    # internal retries would stack beneath failover and hold the shared pool
    # exactly when a provider is rate-limiting or unavailable.
    base = auth_opts ++ [receive_timeout: request.receive_timeout, max_retries: 0]
    base = catalog_endpoint(base, request.backend)

    if provider_options == [],
      do: base,
      else: Keyword.put(base, :provider_options, provider_options)
  end

  defp catalog_endpoint(opts, %Backend{
         dialect: nil,
         transport_provider: nil,
         provider: provider,
         base_url: url
       })
       when is_atom(provider) and not is_nil(provider) do
    case ReqLLM.provider(provider) do
      {:ok, _module} -> opts
      {:error, _} -> Keyword.put(opts, :base_url, url || Backend.default_base_url(provider))
    end
  end

  defp catalog_endpoint(opts, _backend), do: opts

  # ReqLLM 1.24's OpenAI Chat encoder knows GPT-5 but not the newer GPT-6
  # family when choosing the token-limit parameter. LLMDB's reasoning
  # capability makes this work for later catalogued reasoning models too.
  defp put_output_limit(opts, limit, %Request{backend: backend, target_model: model}) do
    key =
      if Backend.req_llm_provider(backend) == {:ok, :openai} and
           backend.dialect == :openai_chat and openai_reasoning_model?(model),
         do: :max_completion_tokens,
         else: :max_tokens

    put_present(opts, key, limit)
  end

  defp openai_reasoning_model?(model) do
    case LLMDB.model(:openai, model) do
      {:ok, %{capabilities: %{reasoning: %{enabled: true}}}} -> true
      _ -> false
    end
  end

  @bedrock_native_families ~w(anthropic openai meta)
  @bedrock_region_prefixes ~w(us eu ap apac ca au jp us-gov global)

  # Bedrock's Converse usage has Anthropic-like cache semantics regardless of
  # the model family: inputTokens excludes cache reads and writes. ReqLLM owns
  # endpoint selection, so mirror its runtime formatter decision here solely to
  # interpret the canonical usage map it returns. This never selects a route.
  defp usage_semantics(backend, target_model, chat, provider_options) do
    case Backend.req_llm_provider(backend) do
      {:ok, :amazon_bedrock} ->
        if Keyword.get(provider_options, :endpoint, :runtime) == :runtime and
             bedrock_converse?(target_model, chat, provider_options),
           do: :bedrock_converse,
           else: :wire_shape

      _provider ->
        if Backend.logical_provider(backend) == :openai, do: :openai, else: :wire_shape
    end
  end

  defp bedrock_converse?(model, chat, provider_options) do
    case Keyword.get(provider_options, :use_converse) do
      true ->
        true

      false ->
        false

      nil ->
        tools? = chat.tools not in [nil, []]
        tool_search? = is_map(Keyword.get(provider_options, :tool_search))
        fallback_family? = bedrock_family(model) not in @bedrock_native_families

        fallback_family? or (tools? and not tool_search?)
    end
  end

  defp bedrock_family(model) do
    parts = String.split(model, ".", parts: 3)

    case parts do
      [region, family | _rest] when region in @bedrock_region_prefixes -> family
      [family | _rest] -> family
    end
  end

  # A local thinking model reasons *by default*, so dropping the client's
  # "disabled" is not a neutral omission but the opposite of what was asked,
  # and the tokens it spends are billed and then discarded here.
  #
  # `enabled` is deliberately not mapped: Anthropic's budget-token semantics
  # have no faithful rung on the effort ladder, and inventing one would assert
  # a budget the client never named. It stays a recorded translation loss.
  defp reasoning_effort(%{"type" => "disabled"}), do: :none
  defp reasoning_effort(_thinking), do: nil

  defp put_present(opts, _key, nil), do: opts
  defp put_present(opts, _key, []), do: opts
  defp put_present(opts, key, value), do: [{key, value} | opts]

  # `"temperature": 0` is valid JSON on both wires, but ReqLLM's option
  # schema wants floats — handed the integer, the request dies in validation
  # before it ever dials, and the failure reads as the *backend's* ("all
  # candidate backends failed", 529). Wire numbers are ours to coerce.
  defp to_float(value) when is_integer(value), do: value * 1.0
  defp to_float(value), do: value

  ## Non-stream path

  defp generate(request, conn, model, context, opts, usage_semantics) do
    started_at = DateTime.utc_now()
    started_mono = System.monotonic_time(:millisecond)

    case generate_cuttable(model, context, opts) do
      {:cut, reason} ->
        count_cut(:pending, reason)
        {:error, conn, StreamEnd.cancellation_reason(reason)}

      {:ok, response} ->
        raw_usage =
          response
          |> ReqLLM.Response.usage()
          |> BillingUsage.prepare(usage_semantics, response.provider_meta)

        usage = normalize_usage(raw_usage, usage_semantics)
        body = request |> Response.response_body(response, usage) |> Jason.encode!()

        completed_at = DateTime.utc_now()

        result = %Result{
          http_status: 200,
          headers: [{"content-type", "application/json; charset=utf-8"}],
          body: body,
          # Ixway encoded these bytes; the model they name is the client's
          # own string (`echo_model/1`), never the provider's answer.
          origin: :translated,
          chunk_timings:
            if(collect_timings?(),
              do: [[0, System.monotonic_time(:millisecond) - started_mono]],
              else: []
            ),
          upstream_started_at: started_at,
          first_byte_at: completed_at,
          completed_at: completed_at,
          usage:
            BillingUsage.settlement(
              raw_usage,
              Response.settlement_usage(usage, usage_semantics)
            )
        }

        if request.safety_fallback and ReqLLM.Response.finish_reason(response) == :content_filter do
          {:upstream_error, conn, %{result | error: :safety_refusal}}
        else
          conn =
            conn
            |> Plug.Conn.put_resp_content_type("application/json")
            |> Plug.Conn.send_resp(200, body)

          {:ok, conn, %{result | relayed: true}}
        end

      {:error, reason} ->
        translate_error(reason, conn, started_at, request.ingress_dialect)
    end
  end

  # The blocking call runs in a pump so a stopping node's drain can abandon it
  # and answer a retryable refusal (ADR-0196) — nothing has reached the client
  # yet, so there is nothing to end in-band.
  defp generate_cuttable(model, context, opts) do
    case Pump.run(fn -> ReqLLM.generate_text(model, context, opts) end) do
      {:ok, result} -> result
      {:cut, reason} -> {:cut, reason}
    end
  end

  # An upstream HTTP error before anything reached the client: conn untouched,
  # translated envelope buffered for the caller. Anything else (connect and
  # transport failures) stays a plain error so the router can fail over.
  defp translate_error(reason, conn, started_at, ingress_dialect) do
    case unwrap_api_error(reason) do
      {:ok, %ReqLLM.Error.API.Request{status: status, response_body: body} = error} ->
        {mapped_status, body_map} = map_error(ingress_dialect, status, body)
        result = error_result(mapped_status, body_map, started_at, error.headers)

        result =
          if status in [400, 403] and ProviderFailure.safety_refusal?(body),
            do: %{result | error: :safety_refusal},
            else: result

        {:upstream_error, conn, result}

      :not_http ->
        {:error, conn, Ixway.Egress.classify_transport_error(reason)}
    end
  end

  # Which envelope the *client* gets. Handing it the other dialect's envelope
  # is the same defect class as handing it HTML: it parses as garbage and the
  # real cause vanishes.
  #
  # Dispatched on the ingress dialect, and exhaustively rather than through a
  # catch-all — `:responses` can be served by either other dialect, so a
  # catch-all would quietly hand Codex an Anthropic envelope. Both ErrorMap
  # functions are named for an upstream but extract the message
  # dialect-agnostically; what differs is the envelope each *produces*.
  defp map_error(:anthropic, status, body), do: ErrorMap.map_openai_error(status, body)

  defp map_error(ingress, status, body) when ingress in [:openai_chat, :responses],
    do: ErrorMap.map_anthropic_error(status, body)

  # Google's envelope around the upstream's own message (ADR-0294); the
  # status passes through as for OpenAI, 529 included.
  defp map_error(:gemini, status, body) do
    {status, %{"error" => %{"message" => message}}} = ErrorMap.map_anthropic_error(status, body)
    {status, Dialect.Gemini.error_envelope(status, message)}
  end

  # ReqLLM wraps HTTP failures (streaming ones in particular — API.Stream,
  # nil-status API.Request) in outer error structs with the status-bearing
  # error down the :cause chain — the same shape its Streaming.Failure
  # unwraps.
  defp unwrap_api_error(%ReqLLM.Error.API.Request{status: status} = error)
       when is_integer(status),
       do: {:ok, error}

  defp unwrap_api_error(%{__exception__: true, cause: cause}) when not is_nil(cause),
    do: unwrap_api_error(cause)

  defp unwrap_api_error({wrapper, reason})
       when wrapper in [:error, :exit, :throw, :shutdown, :http_task_failed],
       do: unwrap_api_error(reason)

  defp unwrap_api_error(_reason), do: :not_http

  defp error_result(status, body_map, started_at, upstream_headers) do
    %Result{
      http_status: status,
      headers: [
        {"content-type", "application/json; charset=utf-8"}
        | retry_after_headers(upstream_headers)
      ],
      body: Jason.encode!(body_map),
      chunk_timings: [],
      upstream_started_at: started_at,
      completed_at: DateTime.utc_now(),
      origin: :translated
    }
  end

  # ReqLLM 1.29 retains HTTP error headers. Carry only Retry-After into the
  # normal gateway cooldown/relay path; arbitrary provider headers may carry
  # credentials or describe the untranslated body.
  defp retry_after_headers(headers) when is_map(headers) or is_list(headers) do
    for {name, values} <- headers,
        String.downcase(to_string(name)) == "retry-after",
        value <- List.wrap(values),
        is_binary(value),
        do: {"retry-after", value}
  end

  defp retry_after_headers(_headers), do: []

  ## Streaming path

  defp stream(request, conn, model, context, opts, usage_semantics) do
    started_at = DateTime.utc_now()

    case ReqLLM.stream_text(model, context, opts) do
      {:ok, stream_response} ->
        stream_response = %{
          stream_response
          | stream: BillingUsage.track_stream(stream_response.stream, usage_semantics)
        }

        encoder_mod = StreamEncoder.for_dialect(request.ingress_dialect)

        state = %{
          conn: conn,
          encoder_mod: encoder_mod,
          ingress_dialect: request.ingress_dialect,
          encoder:
            encoder_mod.new(
              Response.message_id(request.ingress_dialect),
              Response.echo_model(request)
            ),
          # An earlier attempt's keepalive may already have sent the status
          # line; only frames may follow it.
          mode: if(Keepalive.committed_dialect(conn), do: :committed, else: :pending),
          keepalive_ms: Keepalive.interval_for(true, request.ingress_dialect),
          last_write_us: System.monotonic_time(:microsecond),
          copy: [],
          copy_limit: copy_limit(),
          copy_truncated: false,
          bytes: 0,
          timings: [],
          timing_count: 0,
          collect_timings?: collect_timings?(),
          first_byte_at: nil,
          started_mono: System.monotonic_time(:millisecond),
          usage: nil,
          finished: false,
          # Whether the client has been told the turn is over: a finish frame
          # or an in-band error. A relay that ends without either is a cut
          # stream, and `settle_stream/3` says so before closing.
          terminal: false,
          closing_usage: false,
          usage_semantics: usage_semantics,
          reasoning_visible:
            TranslatedReasoning.visible?(request.ingress_dialect, request.parsed_body),
          reasoning_dropped: false,
          stream_response: stream_response,
          relay_us: 0,
          relay_chunks: 0
        }

        stream_response
        |> ReqLLM.StreamResponse.events()
        |> consume(state)
        |> settle_stream(conn, started_at)

      {:error, reason} ->
        translate_error(reason, conn, started_at, request.ingress_dialect)
    end
  end

  # Always through a pump, so the relay can wake for a keepalive and a
  # stopping node's drain can cut it (ADR-0175, ADR-0196).
  defp consume(events, state) do
    pump = Pump.start(&read_events(events, &1))
    pump_events(pump, {:done, state})
  end

  # Runs in the pump: hands each event over and stops when told to.
  defp read_events(events, emit) do
    Enum.reduce_while(events, :read, fn event, :read -> {emit.(event), :read} end)
  end

  defp pump_events(pump, {_outcome, state} = acc) do
    case Pump.next(pump, wait_ms(state)) do
      {:item, event} ->
        case handle_event(event, state) do
          {:cont, acc} ->
            Pump.ack(pump, :cont)
            pump_events(pump, acc)

          {:halt, acc} ->
            Pump.ack(pump, :halt)
            Pump.await_done(pump)
            acc
        end

      {:done, _read} ->
        acc

      {:cut, reason} ->
        Pump.stop(pump)
        cut_stream(state, reason)

      :timeout ->
        case keepalive(state) do
          {:ok, state} ->
            pump_events(pump, {elem(acc, 0), state})

          {:closed, state} ->
            Pump.stop(pump)
            {:halt, acc} = halt_closed(state)
            acc
        end
    end
  end

  # A drain's cut (ADR-0196). Frames are whole events here, so a stream that
  # has started ends at once with the dialect's in-band `overloaded_error`;
  # one that has not answers `:gateway_draining`, which the gateway turns into
  # a retryable refusal instead of a failover.
  # The frame is ixway's, not the upstream's, so it goes to the client and not
  # into the settlement copy — settlement reads an error event in the copy as
  # the upstream's, and this one is the gateway's.
  defp cut_stream(%{mode: :relay} = state, reason) do
    ReqLLM.StreamResponse.close(state.stream_response)
    count_cut(:relay, reason)

    case Plug.Conn.chunk(state.conn, StreamEnd.cancellation_frame(state.ingress_dialect, reason)) do
      {:ok, conn} -> {:gateway_cut, reason, %{state | conn: conn, terminal: true}}
      {:error, _reason} -> {:client_closed, state}
    end
  end

  defp cut_stream(state, reason) do
    ReqLLM.StreamResponse.close(state.stream_response)
    count_cut(:pending, reason)
    {:request_cut, reason, state}
  end

  defp count_cut(phase, reason)
       when reason in [:authority_revoked, :request_deadline, :authority_unavailable],
       do:
         :telemetry.execute([:ixway, :managed_authority, :cut], %{count: 1}, %{
           path: :req_llm,
           reason: reason,
           phase: phase
         })

  defp count_cut(phase, _reason),
    do: Metrics.inc("ixway_gateway_drain_cuts_total", egress_path: :req_llm, phase: phase)

  defp wait_ms(%{keepalive_ms: nil}), do: :infinity
  defp wait_ms(state), do: until_keepalive(state)

  defp until_keepalive(state) do
    since_ms = div(System.monotonic_time(:microsecond) - state.last_write_us, 1000)
    max(state.keepalive_ms - since_ms, 0)
  end

  # Frames are whole events here, so a comment can follow any of them.
  defp keepalive(%{mode: :pending} = state) do
    {outcome, conn} = Keepalive.commit(state.conn, state.ingress_dialect)
    Keepalive.count(outcome, state.ingress_dialect, :req_llm, :commit)
    {outcome, %{state | conn: conn, mode: :committed, last_write_us: now_us()}}
  end

  defp keepalive(state) do
    {outcome, conn} = Keepalive.beat(state.conn)
    Keepalive.count(outcome, state.ingress_dialect, :req_llm, :silence)
    {outcome, %{state | conn: conn, last_write_us: now_us()}}
  end

  defp now_us, do: System.monotonic_time(:microsecond)

  defp handle_event(%ReqLLM.StreamEvent{type: :text_delta, data: text}, state)
       when is_binary(text) do
    relay_output(state, &state.encoder_mod.text_delta(&1, text))
  end

  defp handle_event(%ReqLLM.StreamEvent{type: :tool_call_start, data: data}, state)
       when is_map(data) do
    id = data[:id] || "toolu_ixway_" <> Ecto.UUID.generate()
    name = data[:name] || ""
    arguments = data[:arguments] || %{}
    key = tool_key(data) || id

    relay_output(state, fn encoder ->
      {start_frames, encoder} = state.encoder_mod.tool_call_start(encoder, key, id, name)

      # A tool call that arrived complete (no argument fragments follow)
      # carries its input here; stream it as one input_json_delta.
      if is_map(arguments) and map_size(arguments) > 0 do
        {delta_frames, encoder} =
          state.encoder_mod.tool_call_delta(encoder, key, Jason.encode!(arguments))

        {start_frames ++ delta_frames, encoder}
      else
        {start_frames, encoder}
      end
    end)
  end

  defp handle_event(%ReqLLM.StreamEvent{type: :tool_call_delta, data: data}, state)
       when is_map(data) do
    case data[:fragment] || data["fragment"] do
      fragment when is_binary(fragment) and fragment != "" ->
        relay_output(state, &state.encoder_mod.tool_call_delta(&1, tool_key(data), fragment))

      _other ->
        {:cont, {:done, state}}
    end
  end

  defp handle_event(
         %ReqLLM.StreamEvent{type: :provider_event, data: %{ixway_closing_usage: complete}},
         state
       ) do
    {:cont, {:done, %{state | closing_usage: complete}}}
  end

  defp handle_event(
         %ReqLLM.StreamEvent{type: :provider_event, data: %{ixway_bedrock_usage: usage}},
         %{usage_semantics: :bedrock_converse} = state
       ),
       do: {:cont, {:done, %{state | usage: BillingUsage.prepare(usage, :bedrock_converse)}}}

  defp handle_event(
         %ReqLLM.StreamEvent{type: :usage},
         %{usage_semantics: :bedrock_converse} = state
       ),
       do: {:cont, {:done, state}}

  defp handle_event(%ReqLLM.StreamEvent{type: :usage, data: usage}, state) when is_map(usage) do
    usage = BillingUsage.prepare(usage, state.usage_semantics)
    {:cont, {:done, %{state | usage: usage}}}
  end

  defp handle_event(
         %ReqLLM.StreamEvent{type: :reasoning_delta, data: text},
         %{reasoning_visible: true} = state
       ) do
    if is_binary(text) and text != "",
      do: relay_output(state, &state.encoder_mod.reasoning_delta(&1, text)),
      else: {:cont, {:done, state}}
  end

  defp handle_event(%ReqLLM.StreamEvent{type: :reasoning_delta}, state) do
    state =
      if state.reasoning_dropped do
        state
      else
        Projection.emit_loss(:reasoning)
        %{state | reasoning_dropped: true}
      end

    {:cont, {:done, state}}
  end

  # ReqLLM's own word for a body that ended without a terminal event: its
  # stream server puts `finish_reason: :incomplete` on the finish it
  # synthesizes at EOF, and no provider decoder produces that reason from a
  # frame (the Responses `incomplete_details.reason` values all map to
  # `:length` or `:content_filter`). Encoding it as a finish degraded it to
  # `finish_reason: "stop"` and `[DONE]` — a cut stream presented to the
  # client as a complete one. It ends the relay the way a cut ends it:
  # `settle_stream/3` writes the in-band error and settles the drop
  # (ADR-0173). With nothing relayed yet it is an empty upstream stream,
  # which fails over like any other pre-first-byte failure.
  defp handle_event(
         %ReqLLM.StreamEvent{type: :finish, data: %{finish_reason: :incomplete}},
         state
       ),
       do: {:halt, {:done, state}}

  defp handle_event(%ReqLLM.StreamEvent{type: :finish, data: data}, state) do
    reason = if is_map(data), do: data[:finish_reason]
    state = %{state | finished: reason in [:stop, :length, :tool_calls, :content_filter]}

    case start_response(state) do
      {:ok, state} ->
        {frames, encoder} =
          state.encoder_mod.finish(state.encoder, reason, Response.stream_usage(state))

        case relay(%{state | encoder: encoder, terminal: true}, frames) do
          {:ok, state} -> {:halt, {:done, state}}
          {:closed, state} -> halt_closed(state)
        end

      {:closed, state} ->
        halt_closed(state)
    end
  end

  defp handle_event(%ReqLLM.StreamEvent{type: :error, data: error}, %{mode: mode} = state)
       when mode in [:pending, :committed] do
    case unwrap_api_error(error) do
      {:ok, %ReqLLM.Error.API.Request{status: status, response_body: body} = error} ->
        {mapped_status, body_map} = map_error(state.ingress_dialect, status, body)
        {:halt, {{:upstream_error, mapped_status, body_map, error.headers}, state}}

      :not_http ->
        # Nothing reached the wire: connect/transport failures stay failover-able.
        {:halt, {{:failed, error}, state}}
    end
  end

  defp handle_event(%ReqLLM.StreamEvent{type: :error, data: error}, state) do
    # Mid-stream: status is committed, the error travels in-band and the
    # stream ends without message_stop.
    frame = state.encoder_mod.error_frame(in_band_error_body(error, state.ingress_dialect))

    case relay(%{state | terminal: true}, [frame]) do
      # `:dropped`, not `:done`. The upstream died after we committed a 200,
      # which is the same event passthrough records as `upstream_dropped` and
      # settles `:upstream_error`. Returning `:done` here settled it `:ok`, so
      # the two egress paths disagreed about an identical failure — and the
      # waste report reads both.
      {:ok, state} -> {:halt, {:dropped, state}}
      {:closed, state} -> halt_closed(state)
    end
  end

  defp handle_event(%ReqLLM.StreamEvent{type: :cancelled}, %{mode: mode} = state)
       when mode in [:pending, :committed] do
    {:halt, {{:failed, :cancelled}, state}}
  end

  defp handle_event(%ReqLLM.StreamEvent{type: :cancelled}, state) do
    {:halt, {:done, state}}
  end

  # :start, :tool_call (assembled duplicates of the streamed deltas),
  # :warning, :provider_event, :output_item, :source, :file, :tool_result.
  defp handle_event(%ReqLLM.StreamEvent{}, state), do: {:cont, {:done, state}}

  # OpenAI's `index` is the only correlation key across interleaved parallel
  # tool calls; the id rides only on the first delta.
  defp tool_key(data) do
    case data[:index] || data["index"] do
      nil -> data[:id] || data["id"]
      index -> index
    end
  end

  defp relay_output(state, build_frames) do
    case start_response(state) do
      {:ok, state} ->
        {frames, encoder} = build_frames.(state.encoder)

        case relay(%{state | encoder: encoder}, frames) do
          {:ok, state} -> {:cont, {:done, state}}
          {:closed, state} -> halt_closed(state)
        end

      {:closed, state} ->
        halt_closed(state)
    end
  end

  defp start_response(%{mode: :relay} = state), do: {:ok, state}

  defp start_response(%{mode: :committed} = state) do
    {frames, encoder} = state.encoder_mod.message_start(state.encoder)
    relay(%{state | mode: :relay, encoder: encoder}, frames)
  end

  defp start_response(%{mode: :pending} = state) do
    conn =
      state.conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.put_resp_header("cache-control", "no-cache")
      |> Plug.Conn.send_chunked(200)

    {frames, encoder} = state.encoder_mod.message_start(state.encoder)
    relay(%{state | conn: conn, mode: :relay, encoder: encoder}, frames)
  end

  # Same observation-copy cap as Egress.Passthrough: the relay is
  # never capped, only what settlement gets to keep.
  @max_timing_entries 50_000

  # One write per upstream event: the whole frame list goes to
  # `Plug.Conn.chunk/2` as one iodata call — same bytes, one syscall — and
  # copy/timing accounting happens once per write (moduledoc, "Relay
  # granularity"). The empty head keeps a frameless event from emitting a
  # zero-length chunk write or a phantom timing entry.
  defp relay(state, []), do: {:ok, state}

  # Bracketed for the same reason as the identically-shaped clause in
  # `Egress.Passthrough` — this is where the translation path's half of
  # ADR-0014's metric 2 comes from, and reporting the two paths separately is
  # what keeps translation overhead from hiding behind passthrough's.
  defp relay(state, frames) do
    started_us = System.monotonic_time(:microsecond)

    case Plug.Conn.chunk(state.conn, frames) do
      {:ok, conn} ->
        state = record_frames(%{state | conn: conn}, frames)

        {:ok,
         %{
           state
           | relay_us: state.relay_us + (System.monotonic_time(:microsecond) - started_us),
             relay_chunks: state.relay_chunks + 1,
             last_write_us: started_us
         }}

      {:error, _reason} ->
        {:closed, state}
    end
  end

  defp record_frames(state, frames) do
    size = IO.iodata_length(frames)
    over_cap = state.bytes + size > state.copy_limit

    if over_cap and not state.copy_truncated do
      :telemetry.execute([:ixway, :egress, :copy_truncated], %{bytes: state.bytes}, %{})
    end

    %{
      state
      | # Proper-list iodata append; see the note in Egress.Passthrough.
        copy: if(over_cap, do: state.copy, else: [state.copy, frames]),
        copy_truncated: state.copy_truncated or over_cap,
        timings: push_timing(state),
        timing_count: state.timing_count + 1,
        bytes: state.bytes + size,
        first_byte_at: state.first_byte_at || DateTime.utc_now()
    }
  end

  # Timings are dead weight when raw capture is off.
  defp push_timing(%{collect_timings?: false} = state), do: state.timings

  defp push_timing(%{timing_count: count} = state) when count < @max_timing_entries do
    [[state.bytes, System.monotonic_time(:millisecond) - state.started_mono] | state.timings]
  end

  defp push_timing(state), do: state.timings

  defp copy_limit do
    Settings.value!("gateway.max_settlement_copy_bytes")
  end

  # See the identically-named helper in Egress.Passthrough for the rationale:
  # raw_captures inserts are the only runtime consumer.
  defp collect_timings? do
    Settings.value!("gateway.raw_capture")
  end

  defp halt_closed(state) do
    # Nobody is reading: cancel the upstream stream so tokens stop burning.
    ReqLLM.StreamResponse.close(state.stream_response)
    {:halt, {:client_closed, state}}
  end

  defp in_band_error_body(error, ingress_dialect) do
    {status, body} =
      case unwrap_api_error(error) do
        {:ok, %ReqLLM.Error.API.Request{status: status, response_body: body}} ->
          {status, body}

        :not_http when is_binary(error) ->
          {500, error}

        :not_http ->
          {500, if(is_exception(error), do: Exception.message(error), else: inspect(error))}
      end

    {_status, body_map} = map_error(ingress_dialect, status, body)
    body_map
  end

  # Nothing relayed. The state's conn is the caller's unless a keepalive
  # committed it, and then it is the only conn that knows so.
  defp settle_stream({:done, %{mode: mode} = state}, _conn, _started_at)
       when mode in [:pending, :committed] do
    {:error, state.conn, :empty_upstream_stream}
  end

  # The upstream's event stream ended after the response had started but
  # before a finish or an error reached us — a clean early close, a stream
  # cancelled under us. Nothing told the client the turn is over, and a
  # silent end is indistinguishable from an empty answer, so say
  # so in-band and settle it as the drop it is (ADR-0173).
  defp settle_stream({:done, %{mode: :relay, terminal: false} = state}, conn, started_at) do
    frame = StreamEnd.cut_frame(state.ingress_dialect, StreamEnd.cut_message())

    case relay(state, [frame]) do
      {:ok, state} -> settle_stream({:dropped, state}, conn, started_at)
      {:closed, state} -> settle_stream({:client_closed, state}, conn, started_at)
    end
  end

  defp settle_stream({:done, state}, _conn, started_at) do
    {:ok, state.conn, stream_result(state, started_at, false)}
  end

  defp settle_stream({:gateway_cut, reason, state}, _conn, started_at) do
    {:ok, state.conn,
     %{
       stream_result(state, started_at, false)
       | gateway_cut: true,
         gateway_cut_reason: StreamEnd.cancellation_reason(reason)
     }}
  end

  defp settle_stream({:request_cut, reason, state}, _conn, _started_at) do
    {:error, state.conn, StreamEnd.cancellation_reason(reason)}
  end

  defp settle_stream({:dropped, state}, _conn, started_at) do
    result = stream_result(state, started_at, false)
    {:ok, state.conn, %{result | upstream_dropped: true}}
  end

  defp settle_stream({:client_closed, state}, _conn, started_at) do
    {:ok, state.conn, stream_result(state, started_at, true)}
  end

  defp settle_stream({{:upstream_error, status, body_map, headers}, state}, _conn, started_at) do
    {:upstream_error, state.conn, error_result(status, body_map, started_at, headers)}
  end

  defp settle_stream({{:failed, reason}, state}, _conn, _started_at) do
    # Pre-first-byte failures include the checkout timing out against our own
    # exhausted pool — classified so the plug sheds instead of cooling the
    # backend.
    {:error, state.conn, Ixway.Egress.classify_transport_error(reason)}
  end

  defp stream_result(state, started_at, client_closed) do
    usage =
      state.usage
      |> normalize_usage(state.usage_semantics)
      |> Response.settlement_usage(state.usage_semantics)

    usage = BillingUsage.settlement(state.usage, usage)

    usage =
      if is_map(usage) and not (state.finished and state.closing_usage),
        do: Map.put(usage, "usage_complete", false),
        else: usage

    %Result{
      http_status: 200,
      headers: [
        {"content-type", "text/event-stream; charset=utf-8"},
        {"cache-control", "no-cache"}
      ],
      body: IO.iodata_to_binary(state.copy),
      chunk_timings: Enum.reverse(state.timings),
      upstream_started_at: started_at,
      first_byte_at: state.first_byte_at,
      completed_at: DateTime.utc_now(),
      relayed: true,
      client_closed: client_closed,
      copy_truncated: state.copy_truncated,
      relay: %{us: state.relay_us, chunks: state.relay_chunks},
      usage: usage,
      origin: :translated
    }
  end
end
