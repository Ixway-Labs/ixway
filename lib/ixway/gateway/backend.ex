defmodule Ixway.Gateway.Backend do
  @moduledoc """
  A serving endpoint: logical provider, optional raw wire dialect, auth, the
  models it serves, and an engine discriminator that the capacity-metric
  adapters key off.

  Backends are distinct from models on purpose (docs/local-inference-fleet.md) — the same
  weights served at two endpoints are two backends with independent
  capability, cost, and health.
  """

  alias Ixway.Catalogue.Availability
  alias Ixway.Gateway.{FleetConfig, Forwarding, Subscription}
  alias Ixway.ManagedPolicy
  alias Ixway.ManagedPolicy.Gateway, as: ManagedGateway
  alias Ixway.Operator.Secrets
  alias Ixway.Security.CredentialEnv

  @enforce_keys [:id]
  # A backend is one flat, persisted declaration whose fields each map to a
  # topology key; nesting them to satisfy a count would change the document.
  # credo:disable-for-next-line Credo.Check.Warning.StructFieldAmount
  defstruct [
    :id,
    # A display name for people, never a key (the label is not part of any
    # deployment, qualification or credential identity). Routing, prices and
    # history all name the backend by `id`.
    :label,
    # Logical catalog/accounting provider. A backend with no dialect is
    # ReqLLM-only; one with a dialect retains the byte-faithful fast path for
    # matching clients and uses this provider only when translation is needed.
    :provider,
    # An explicit compatible ReqLLM encoder for a provider whose native
    # transport is temporarily unsuitable. The logical provider above remains
    # routing and pricing truth (for example Z.AI through OpenAI-compatible
    # wire while an upstream tool-result defect is open).
    :transport_provider,
    :dialect,
    :base_url,
    :codex_account_id,
    :subscription,
    # Runtime type and deployment location have separate owners. nil retains
    # the legacy engine-derived locality; an explicit unknown is not local.
    :location,
    :resource_group,
    :resource_authority,
    :replica_group,
    :deployment_revision,
    :telemetry,
    engine: :cloud,
    lifecycle: :ready,
    model_profiles: %{},
    # Per-model operator settings that are not deployment facts (ADR-0272):
    # `model => %{max_in_flight:, reasoning_effort:, thinking:,
    # thinking_budget:}`, each key present only when set.
    model_settings: %{},
    auth: :none,
    # Provider-specific ReqLLM defaults. Values may contain `{:env, "NAME"}`
    # references, resolved immediately before a translated request is built.
    # The gateway owns api_key/base_url/retry/timeout, so those stay outside
    # this container.
    provider_options: [],
    # Optional quota shards. Enabled credentials are selected by deterministic
    # weighted round-robin and may narrow themselves to model patterns.
    credentials: [],
    # The literal model ids this backend is declared to serve. Empty means
    # "whatever this backend's provider catalogue lists" — see
    # `served_models` below, which is the resolved answer and the only thing
    # `serves?/2` reads. Patterns are refused (ADR-0111): a pattern can be
    # routed against but never enumerated, so it let routing accept models
    # discovery could not advertise.
    models: [],
    # Resolved once at `from_config!/1`, never declared. `nil` marks a plain
    # `compatible()` map that never went through construction, which falls
    # back to the declared list.
    served_models: nil,
    # Constructed off-path from the exact host baseline, never parsed from a
    # customer document. Resolution verifies the full binding before using
    # host credentials, including after a caller changes a copied backend.
    credential_binding: nil,
    supports_count_tokens: false,
    # Declared concurrent-request capacity. `nil` means unknown, which is
    # treated as "never saturated" — inventing a limit would divert traffic
    # off a backend that was coping fine. Ollama's OLLAMA_NUM_PARALLEL
    # defaults to 1, which is why a serialized local engine is the easiest
    # possible diversion demo.
    max_parallel: nil,
    # Per-backend override of the egress per-chunk idle guard, in
    # milliseconds. `nil` means the global default applies (600s — the
    # `Ixway.Egress.Request` struct default). The guard is per-chunk
    # *silence*, not a wall-clock deadline, and the right silence threshold
    # is a property of the backend: a cloud API that has produced nothing
    # for ten minutes is dead, while a slow local model still grinding
    # through prefill is healthy.
    receive_timeout_ms: nil,
    # Overrides the dialect's `upstream_path/1` for this backend. `nil` — the
    # normal case — uses the dialect's own path, which is where the `/v1`
    # prefix every cloud SDK expects lives.
    #
    # Needed because a dialect's path is not universal: ChatGPT-subscription
    # Codex traffic is served at `/backend-api/codex/responses`, with no
    # `/v1` anywhere, while the same dialect against `api.openai.com` is at
    # `/v1/responses`. One dialect, two upstream layouts — so the layout is a
    # property of the backend, not of the wire format.
    upstream_path: nil,
    # The API path between `base_url` and an OpenAI Chat or Responses
    # operation (`/chat/completions`, `/responses`, `/models`). `nil` is the
    # usual `/v1`; `""` means the operations sit directly under `base_url`.
    # Both the raw path and translation read it, so a provider whose
    # compatible API is not at `<root>/v1` (Z.ai `/api/paas/v4`, Gemini
    # `/v1beta/openai`, DeepInfra `/v1/openai`) is one declaration rather than
    # an `upstream_path` the translated path cannot follow. Normalized once
    # when the backend is built: `/v1` is folded to `nil`, and a `base_url`
    # pasted with the prefix already on it is trimmed (`api_path!/1`).
    api_prefix: nil,
    # What of the client's request reaches this backend with its credential
    # (`Ixway.Gateway.Forwarding`), normalized from the backend's
    # `trace_context` and `forwarding` declarations. W3C correlation is a
    # privacy boundary: external providers get neither traceparent nor
    # tracestate unless the backend is declared `trace_context: :preserve`,
    # inside the same trusted trace domain. Headers and query relay as the
    # gateway always has unless the backend pins or denies them; a managed
    # installation denies the tenant-steering ones on operator-credential
    # backends. The literal is `Forwarding.default/0`.
    forwarding: %{trace_context: :strip, pin_headers: [], deny_headers: [], deny_query: []},
    priority: 100,
    cost_model: nil
  ]

  @type auth ::
          :none
          | :provider
          | :client_passthrough
          | {:api_key, {:env, String.t()} | {:secret, String.t()} | String.t()}
          | {:bearer, {:env, String.t()} | {:secret, String.t()} | String.t()}
          | {:google_api_key | :azure_api_key | :elevenlabs_api_key,
             {:env, String.t()} | {:secret, String.t()} | String.t()}

  @type t :: %__MODULE__{
          id: String.t(),
          label: String.t() | nil,
          provider: atom() | nil,
          codex_account_id: String.t() | nil,
          subscription: map() | nil,
          transport_provider: atom() | nil,
          dialect: :anthropic | :openai_chat | :responses | nil,
          base_url: String.t() | nil,
          engine: atom(),
          location: :local | :cloud | :unknown | nil,
          resource_group: String.t() | nil,
          resource_authority: :qualified_v1 | nil,
          replica_group: String.t() | nil,
          deployment_revision: String.t() | nil,
          lifecycle: :ready | :draining | :disabled,
          telemetry: map() | nil,
          model_profiles: map(),
          model_settings: %{optional(String.t()) => model_setting()},
          auth: auth(),
          provider_options: keyword(),
          credentials: [map()],
          models: [String.t()],
          supports_count_tokens: boolean(),
          max_parallel: pos_integer() | nil,
          receive_timeout_ms: pos_integer() | nil,
          upstream_path: String.t() | nil,
          api_prefix: String.t() | nil,
          forwarding: Ixway.Gateway.Forwarding.t(),
          priority: non_neg_integer(),
          cost_model: map() | nil
        }

  @typedoc "One model's operator settings on one backend (ADR-0272)."
  @type model_setting :: %{
          optional(:max_in_flight) => pos_integer(),
          optional(:reasoning_effort) => String.t(),
          optional(:thinking) => :enabled | :disabled,
          optional(:thinking_budget) => pos_integer()
        }

  @gateway_owned_provider_options [:api_key, :base_url, :receive_timeout, :max_retries]

  @doc "Whether the deployment is local under its explicit or legacy declaration."
  @spec local?(compatible()) :: boolean()
  def local?(%{} = backend) do
    case Map.get(backend, :location) do
      :local -> true
      location when location in [:cloud, :unknown] -> false
      nil -> Map.get(backend, :engine) in [:local, :ollama, :vllm, :sglang, :llamacpp, :trt_llm]
      _invalid -> false
    end
  end

  @doc "The declared shared resource reservation key, or the legacy backend key."
  @spec capacity_key(compatible()) :: String.t()
  def capacity_key(%{} = backend) do
    case Map.get(backend, :resource_group) do
      group when is_binary(group) and group != "" -> "resource:" <> group
      _ungrouped -> Map.fetch!(backend, :id)
    end
  end

  @doc "The bounded operator performance profile for one model deployment."
  @spec model_profile(compatible(), String.t()) :: map()
  def model_profile(%{} = backend, model),
    do: Map.get(Map.get(backend, :model_profiles) || %{}, model, %{})

  @doc "One model's operator settings (ADR-0272); `%{}` when none are set."
  @spec model_setting(compatible(), String.t()) :: model_setting()
  def model_setting(%{} = backend, model),
    do: Map.get(Map.get(backend, :model_settings) || %{}, model, %{})

  @typedoc "A current backend or a stale struct-shaped map retained across dev hot reload."
  @type compatible :: t() | map()

  @doc "Upgrades a struct-shaped backend map to the current field set."
  @spec normalize(backend :: compatible()) :: t()
  def normalize(
        %__MODULE__{
          provider: _provider,
          transport_provider: _transport,
          codex_account_id: _account,
          subscription: _subscription,
          location: _location,
          resource_group: _resource,
          replica_group: _replicas,
          deployment_revision: _revision,
          telemetry: _telemetry,
          lifecycle: _lifecycle,
          model_profiles: _profiles,
          model_settings: _settings,
          api_prefix: _prefix
        } = backend
      ),
      do: backend

  def normalize(%{} = backend) do
    fields = __struct__() |> Map.keys() |> List.delete(:__struct__)

    __MODULE__
    |> struct(Map.take(backend, fields))
  end

  @doc "The stable backend identifier."
  @spec id(backend :: compatible()) :: String.t() | nil
  def id(%{} = backend), do: Map.get(backend, :id)

  @doc "The backend's configured literal model IDs, normalized for legacy values."
  @spec models(backend :: compatible()) :: [String.t()]
  def models(%{} = backend) do
    case Map.get(backend, :models, []) do
      models when is_list(models) -> Enum.filter(models, &is_binary/1)
      _invalid -> []
    end
  end

  @doc """
  Whether this backend speaks the Gemini API wire (ADR-0294): the
  provider-native Google AI Studio backend, `provider: :google` with no raw
  dialect and no transport override. A Google backend declared on the
  OpenAI-compatible route (`dialect: :openai_chat`) speaks that wire instead.
  """
  @spec gemini_wire?(backend :: compatible()) :: boolean()
  def gemini_wire?(%{} = backend) do
    Map.get(backend, :provider) == :google and is_nil(Map.get(backend, :dialect)) and
      is_nil(Map.get(backend, :transport_provider)) and is_nil(Map.get(backend, :upstream_path))
  end

  @doc "The raw wire dialect, if one is configured."
  @spec wire_dialect(backend :: compatible()) :: atom() | nil
  def wire_dialect(%{} = backend), do: Map.get(backend, :dialect)

  @doc false
  @spec priority(backend :: compatible()) :: non_neg_integer()
  def priority(%{} = backend) do
    case Map.get(backend, :priority, 100) do
      priority when is_integer(priority) and priority >= 0 -> priority
      _invalid -> 100
    end
  end

  @doc "Builds a backend from its config-file map, raising on invalid shape."
  @spec from_config!(config :: map()) :: t()
  def from_config!(%{} = config) do
    config |> construct() |> ManagedGateway.bind_backend(&construct/1) |> project_hosted_models()
  end

  defp construct(config) do
    config = Map.put(config, :credentials, validate_credentials!(config))

    {trace_context, config} = Map.pop(config, :trace_context)
    {forwarding, config} = Map.pop(config, :forwarding)
    backend = struct!(__MODULE__, Map.delete(config, :served_models))

    backend
    |> forwarding!(forwarding, trace_context)
    |> hosted_nvidia_url()
    |> workers_ai_url!()
    |> api_path!()
    |> validate_models!()
    |> resolve_served_models()
    |> validate_addressing!()
    |> validate_provider!()
    |> validate_transport_provider!()
    |> validate_base_url!()
    |> validate_provider_options!()
    |> validate_auth!()
    |> validate_receive_timeout!()
    |> validate_codex_account!()
    |> validate_subscription!()
    |> validate_model_settings!()
    |> validate_label!()
    |> FleetConfig.validate_backend!()
  end

  @label_max 80

  defp validate_label!(%__MODULE__{label: nil} = backend), do: backend

  defp validate_label!(%__MODULE__{label: label} = backend)
       when is_binary(label) and label != "" do
    if String.length(label) <= @label_max and String.trim(label) == label,
      do: backend,
      else:
        raise(
          ArgumentError,
          "backend #{backend.id}: label must be at most #{@label_max} characters, with no surrounding spaces"
        )
  end

  defp validate_label!(%__MODULE__{} = backend),
    do: raise(ArgumentError, "backend #{backend.id}: label must be a string")

  @setting_keys [:max_in_flight, :reasoning_effort, :thinking, :thinking_budget]

  # The catalogue decides which reasoning controls a model offers; that is the
  # editor's check (`GatewayEditor`). Here only the shape is held, so a
  # hand-written document cannot carry a value the request path misreads.
  defp validate_model_settings!(%__MODULE__{model_settings: settings} = backend)
       when is_map(settings) and map_size(settings) <= 500 do
    Enum.each(settings, fn {model, setting} ->
      unless is_binary(model) and is_map(setting) and Map.keys(setting) -- @setting_keys == [] and
               valid_setting?(setting) do
        raise ArgumentError, "backend #{backend.id}: invalid model_settings for #{inspect(model)}"
      end
    end)

    backend
  end

  defp validate_model_settings!(%__MODULE__{} = backend),
    do:
      raise(
        ArgumentError,
        "backend #{backend.id}: model_settings must be an object of at most 500 models"
      )

  defp valid_setting?(setting) do
    Enum.all?(setting, fn
      {:max_in_flight, n} ->
        is_integer(n) and n in 1..1_000_000

      {:reasoning_effort, effort} ->
        is_binary(effort) and byte_size(effort) in 1..32

      {:thinking, :enabled} ->
        is_integer(setting[:thinking_budget])

      {:thinking, :disabled} ->
        not Map.has_key?(setting, :thinking_budget)

      {:thinking_budget, n} ->
        is_integer(n) and n in 1..1_000_000 and setting[:thinking] == :enabled

      _invalid ->
        false
    end)
  end

  # Raw Chat paths own /v1, whereas ReqLLM owns the API base. Accept the
  # NVIDIA-documented API base as well as the origin without doubling /v1
  # on either path. Native format keeps its provider-specific API base.
  defp hosted_nvidia_url(%__MODULE__{provider: :nvidia, dialect: :openai_chat} = backend) do
    base = backend.base_url || "https://integrate.api.nvidia.com"

    if is_binary(base),
      do: %{backend | base_url: base |> String.trim_trailing("/") |> String.trim_trailing("/v1")},
      else: backend
  end

  defp hosted_nvidia_url(backend), do: backend

  defp workers_ai_url!(%__MODULE__{provider: :cloudflare_workers_ai} = backend) do
    unless backend.dialect in [nil, :openai_chat],
      do: raise(ArgumentError, "Workers AI supports OpenAI Chat or Provider-native format only")

    unless is_binary(backend.base_url) and backend.base_url != "",
      do: raise(ArgumentError, "Workers AI requires an account-scoped endpoint URL")

    base = backend.base_url |> String.trim_trailing("/") |> String.trim_trailing("/v1")
    %{backend | base_url: if(backend.dialect == :openai_chat, do: base, else: base <> "/v1")}
  end

  defp workers_ai_url!(backend), do: backend

  @raw_dialects [:anthropic, :openai_chat, :responses]

  # The one place a raw dialect's API path is decided, so the raw path, the
  # translated path and discovery agree and the request path only reads it.
  # Provider documentation gives the API base (`https://api.groq.com/openai/v1`)
  # while a raw path appends `/v1/...` to `base_url`; a base pasted with its
  # prefix on would double it, so that suffix is trimmed here. An explicit
  # `upstream_path` owns the whole path, so its `base_url` is left exactly
  # as written. Anthropic-compatible APIs all place `/v1/messages` under the
  # base their SDK takes, so their prefix is fixed.
  defp api_path!(%__MODULE__{api_prefix: nil, dialect: dialect} = backend)
       when dialect in @raw_dialects,
       do: trim_api_base(backend, "/v1")

  defp api_path!(%__MODULE__{api_prefix: nil} = backend), do: backend

  defp api_path!(%__MODULE__{api_prefix: prefix, dialect: dialect} = backend)
       when is_binary(prefix) and dialect in [:openai_chat, :responses] do
    case normalize_api_prefix(prefix) do
      {:ok, "/v1"} -> trim_api_base(%{backend | api_prefix: nil}, "/v1")
      {:ok, prefix} -> trim_api_base(%{backend | api_prefix: prefix}, prefix)
      :error -> raise ArgumentError, api_prefix_message(backend)
    end
  end

  defp api_path!(%__MODULE__{api_prefix: prefix} = backend) when is_binary(prefix) do
    raise ArgumentError,
          "backend #{backend.id}: api_prefix applies only to the OpenAI Chat and Responses formats; " <>
            "an Anthropic-compatible base_url is the URL its SDK takes, without /v1"
  end

  defp api_path!(backend), do: raise(ArgumentError, api_prefix_message(backend))

  defp api_prefix_message(backend),
    do:
      "backend #{backend.id}: api_prefix must be a URL path such as /v1beta/openai, " <>
        "or / when operations sit directly under base_url"

  # `/` and `""` both say "no prefix"; a trailing slash is not part of it.
  defp normalize_api_prefix(prefix) do
    prefix = String.trim_trailing(prefix, "/")

    if prefix == "" or
         (Regex.match?(~r{\A(/[A-Za-z0-9._~%-]+)+\z}, prefix) and
            not String.contains?(prefix <> "/", ["/../", "/./"])),
       do: {:ok, prefix},
       else: :error
  end

  defp trim_api_base(%__MODULE__{upstream_path: path} = backend, _prefix) when is_binary(path),
    do: backend

  # A base that does not end in the prefix is left byte for byte as written:
  # it is part of deployment and qualification identity.
  defp trim_api_base(%__MODULE__{base_url: url} = backend, prefix)
       when is_binary(url) and prefix != "" do
    root = String.trim_trailing(url, "/")

    with true <- String.ends_with?(root, prefix),
         trimmed = binary_part(root, 0, byte_size(root) - byte_size(prefix)),
         true <- valid_http_url?(trimmed) and URI.parse(trimmed).host not in [nil, ""] do
      %{backend | base_url: trimmed}
    else
      _unchanged -> backend
    end
  end

  defp trim_api_base(backend, _prefix), do: backend

  @doc """
  The OpenAI-shaped API base under which this backend's operations sit:
  `base_url` plus its API prefix (`/v1` unless declared). The raw path's
  `/v1/chat/completions` is this plus `/chat/completions`.
  """
  @spec api_base_url(compatible()) :: String.t() | nil
  def api_base_url(%{} = backend) do
    case {Map.get(backend, :base_url), api_prefix(backend)} do
      {url, prefix} when is_binary(url) ->
        root = String.trim_trailing(url, "/")
        # A built backend has already been trimmed; a struct made by hand
        # (or carried across a hot reload) may still carry its prefix.
        if prefix != "" and String.ends_with?(root, prefix), do: root, else: root <> prefix

      _none ->
        nil
    end
  end

  @doc """
  The upstream path for one dialect operation on this backend.

  `dialect_path` is a dialect module's `upstream_path/1` (`/v1/chat/completions`,
  `/v1/messages/count_tokens`, `/v1/embeddings`, ...): the default `/v1`
  prefix plus a relative operation path. A declared `upstream_path` replaces
  the whole path; a declared `api_prefix` replaces only the `/v1`, so every
  operation under the same API, chat or not, follows it. The default costs
  one match: this is read on the raw request path.
  """
  @spec upstream_path(compatible(), String.t()) :: String.t()
  def upstream_path(%{upstream_path: path}, _dialect_path) when is_binary(path), do: path

  def upstream_path(%{api_prefix: prefix}, "/v1" <> operation) when is_binary(prefix),
    do: prefix <> operation

  def upstream_path(_backend, dialect_path), do: dialect_path

  @doc "The API prefix a raw dialect path takes on this backend: `/v1` unless declared."
  @spec api_prefix(compatible()) :: String.t()
  def api_prefix(%{} = backend) do
    case Map.get(backend, :api_prefix) do
      prefix when is_binary(prefix) -> prefix
      _default -> "/v1"
    end
  end

  # ADR-0111: a model declaration is a literal allowlist. A pattern could be
  # routed against but never enumerated, so `/v1/models` and the router
  # disagreed — a client could not select a model the gateway would happily
  # serve, and a backend silently claimed models it had none of.
  defp validate_models!(%__MODULE__{} = backend) do
    case Enum.filter(backend.models, &String.contains?(&1, "*")) do
      [] ->
        backend

      patterns ->
        raise ArgumentError,
              "backend #{backend.id}: model patterns are no longer supported, got " <>
                "#{Enum.join(patterns, ", ")}. List the model IDs this backend serves, or " <>
                "omit `models` entirely to serve everything its provider catalogue lists. " <>
                "`mix ixway.models.expand` rewrites an existing topology."
    end
  end

  # An omitted list follows the provider's catalogue, so a model the provider
  # ships later is served without a config edit — which is what the wildcard
  # was reached for, done by the catalogue that can also enumerate it. A
  # provider llm_db does not carry (openai_codex, ollama) resolves empty, and
  # the operator states the ids.
  defp resolve_served_models(%__MODULE__{models: [], subscription: subscription} = backend)
       when is_map(subscription),
       do: %{backend | served_models: MapSet.new()}

  defp resolve_served_models(%__MODULE__{models: []} = backend),
    do: %{backend | served_models: MapSet.new(provider_catalogue(backend))}

  defp resolve_served_models(%__MODULE__{models: models} = backend),
    do: %{backend | served_models: MapSet.new(models)}

  # These providers publish a batch inference API in their own documentation,
  # while the pinned model catalogue does not yet describe that capability.
  # See the provider references in docs/routing-and-batches.md.
  @documented_batch_providers [
    :alibaba,
    :fireworks_ai,
    :google_vertex,
    :groq,
    :mistral,
    :togetherai
  ]

  @doc "Whether the provider on this direct connection offers batch inference. Checked when publishing topology."
  @spec batch_provider?(t()) :: boolean()
  def batch_provider?(
        %__MODULE__{
          engine: engine,
          provider: provider,
          upstream_path: nil,
          lifecycle: :ready,
          subscription: nil,
          codex_account_id: nil,
          cost_model: nil
        } = backend
      )
      when engine in [:cloud, :bedrock, :vertex] and not is_nil(provider) do
    not local?(backend) and batch_origin?(backend) and
      (provider in @documented_batch_providers or
         Enum.any?(LLMDB.models(provider), &batch_model?/1))
  end

  def batch_provider?(_backend), do: false

  defp batch_model?(model) do
    get_in(model.capabilities || %{}, [:batch, :supported]) == true or
      Enum.any?(get_in(model.pricing || %{}, [:components]) || [], fn component ->
        match?(%{"api" => "batch"}, component[:applies_when])
      end)
  end

  # The wizard offers first-party Bedrock and Gemini endpoints speaking the
  # OpenAI wire. Their transport does not change which provider owns them.
  defp batch_origin?(
         %{provider: :google, transport_provider: :openai, api_prefix: "/v1beta/openai"} = backend
       ),
       do: batch_endpoint?(backend, "https://generativelanguage.googleapis.com")

  defp batch_origin?(
         %{provider: :amazon_bedrock, transport_provider: :openai, api_prefix: nil} = backend
       ),
       do: batch_endpoint?(backend, "https://bedrock-runtime.{region}.amazonaws.com/openai/v1")

  defp batch_origin?(%{transport_provider: nil, api_prefix: nil, base_url: nil}), do: true

  defp batch_origin?(%{transport_provider: nil, api_prefix: nil} = backend),
    do: batch_endpoint?(backend, catalogue_origin(backend.provider))

  defp batch_origin?(_backend), do: false

  defp batch_endpoint?(%{base_url: actual}, standard)
       when is_binary(actual) and is_binary(standard) do
    expected = URI.parse(standard)

    with %URI{scheme: "https", port: 443, userinfo: nil, query: nil, fragment: nil} = uri <-
           URI.parse(actual),
         true <- batch_host?(uri.host, expected.host) do
      path = String.trim_trailing(expected.path || "", "/")
      root = String.replace_suffix(path, "/v1", "")
      String.trim_trailing(uri.path || "", "/") in [path, root, root <> "/v1"]
    else
      _ -> false
    end
  end

  defp batch_endpoint?(_backend, _origin), do: false

  defp batch_host?(host, host) when is_binary(host), do: true

  defp batch_host?(host, template) when is_binary(host) and is_binary(template) do
    with [prefix, suffix] <- String.split(template, "{region}"),
         true <- String.starts_with?(host, prefix) and String.ends_with?(host, suffix) do
      region = host |> String.replace_prefix(prefix, "") |> String.replace_suffix(suffix, "")
      Regex.match?(~r/^[a-z0-9-]+$/, region)
    else
      _ -> false
    end
  end

  defp batch_host?(_host, _template), do: false

  @doc "Whether the declared connection follows a hosted provider's own catalogue."
  @spec hosted_catalogue?(t()) :: boolean()
  def hosted_catalogue?(
        %__MODULE__{subscription: nil, codex_account_id: nil, provider: provider} = backend
      )
      when not is_nil(provider) and provider not in [:ollama, :openai_codex] do
    not local?(backend) and (is_nil(backend.base_url) or provider_origin?(backend, provider))
  end

  def hosted_catalogue?(_backend), do: false

  defp provider_origin?(%{base_url: url}, :cloudflare_workers_ai) do
    match?(
      %URI{
        scheme: "https",
        host: "api.cloudflare.com",
        port: 443,
        path: "/client/v4/accounts/" <> _
      },
      URI.parse(url)
    )
  end

  defp provider_origin?(backend, provider) do
    with url when is_binary(url) <- catalogue_origin(provider),
         %URI{scheme: "https", host: host, port: port} <- URI.parse(url) do
      match?(%URI{scheme: "https", host: ^host, port: ^port}, URI.parse(backend.base_url))
    else
      _ -> false
    end
  end

  defp catalogue_origin(provider) do
    case default_base_url(provider) do
      url when is_binary(url) and url != "" ->
        url

      _ ->
        with {:ok, %{base_url: url}} <- LLMDB.provider(provider), do: url
    end
  end

  defp project_hosted_models(%{models: []} = backend), do: backend

  defp project_hosted_models(backend) do
    if hosted_catalogue?(backend) do
      live = Availability.confirmed(backend)

      served =
        for id <- backend.models,
            available_model?(backend, id, live),
            into: MapSet.new(),
            do: id

      %{backend | served_models: served}
    else
      backend
    end
  end

  defp available_model?(backend, id, live) do
    case LLMDB.model(backend.provider, id) do
      {:ok, %{id: ^id} = model} ->
        (explicit_transport?(backend) or served_catalogue_model?(backend, backend.provider, model)) and
          permitted?(id, model, live)

      _ ->
        not is_nil(live) and MapSet.member?(live.exceptions, id) and explicit_transport?(backend)
    end
  end

  defp explicit_transport?(backend),
    do:
      not is_nil(backend.dialect || backend.transport_provider) or
        match?({:ok, _}, ReqLLM.provider(backend.provider))

  defp permitted?(_id, model, nil), do: not LLMDB.Model.retired?(model)

  defp permitted?(id, model, live) do
    evidence = if LLMDB.Model.retired?(model), do: live.exceptions, else: live.ids
    MapSet.member?(evidence, id)
  end

  @doc """
  Every model id this backend serves, sorted.

  Hosted selections follow confirmed provider availability or active catalogue
  entries. An omitted list follows the provider's generation catalogue.
  Since ADR-0111 this is also exactly what `/v1/models` publishes for it:
  routing and discovery read one set.
  """
  @spec served_models(backend :: compatible()) :: [String.t()]
  def served_models(%{} = backend) do
    case Map.get(backend, :served_models) do
      nil -> backend |> models() |> Enum.sort()
      served -> served |> MapSet.to_list() |> Enum.sort()
    end
  end

  @doc """
  Every active chat model id the backend's logical provider publishes in the
  llm_db catalogue, or `[]` for a backend with no provider or a provider the
  catalogue does not carry.
  """
  @spec provider_catalogue(backend :: compatible()) :: [String.t()]
  def provider_catalogue(%{} = backend) do
    case logical_provider(backend) do
      nil ->
        []

      provider ->
        provider
        |> LLMDB.models()
        |> Enum.reject(&LLMDB.Model.retired?/1)
        |> Enum.filter(&served_catalogue_model?(backend, provider, &1))
        |> Enum.map(& &1.id)
    end
  end

  defp served_catalogue_model?(%{dialect: nil, transport_provider: nil}, provider, model) do
    if match?({:ok, _}, ReqLLM.provider(provider)),
      do: catalogue_chat_model?(provider, model),
      else: match?(%{catalog_only: false, execution: %{text: %{supported: true}}}, model)
  end

  defp served_catalogue_model?(_backend, provider, model),
    do: catalogue_chat_model?(provider, model)

  # NVIDIA's bundled rows are catalog-only, including non-generation APIs.
  # Only an affirmative chat declaration qualifies automatic enumeration.
  defp catalogue_chat_model?(:nvidia, %{capabilities: %{chat: true}}), do: true
  defp catalogue_chat_model?(:nvidia, _model), do: false

  defp catalogue_chat_model?(:cloudflare_workers_ai, model),
    do: match?(%{execution: %{text: %{wire_protocol: "openai_chat", supported: true}}}, model)

  defp catalogue_chat_model?(_provider, model), do: chat_model?(model)

  defp chat_model?(%{execution: %{text: %{supported: true}}}), do: true
  defp chat_model?(%{capabilities: %{chat: true}}), do: true
  defp chat_model?(_model), do: false

  @doc """
  The llm_db providers whose rows *describe* this backend's model ids, most
  specific first: the logical provider, and for `openai_codex` the `openai`
  row behind it.

  Codex serves OpenAI's own model ids through a subscription, and llm_db
  carries no `openai_codex` catalogue, so a Codex target's context window,
  output cap, effort vocabulary and release date are the OpenAI row's — the
  row ReqLLM's `openai_codex` provider resolves for the same id (ADR-0170).
  Should llm_db ever ship a Codex catalogue, its row comes first and wins.

  This describes an id; it never enumerates one. `provider_catalogue/1` is
  what an omitted `models` follows, and it reads the logical provider alone:
  which ids a Codex account may use is the account's entitlement, not
  OpenAI's API catalogue (ADR-0111, ADR-0129). Merging the two would have a
  Codex account with no `models` serve every OpenAI model.
  """
  @spec catalogue_providers(backend :: compatible()) :: [atom()]
  def catalogue_providers(%{} = backend) do
    case logical_provider(backend) do
      nil -> []
      :openai_codex -> [:openai_codex, :openai]
      provider -> [provider]
    end
  end

  defp validate_subscription!(%__MODULE__{subscription: nil} = backend), do: backend

  defp validate_subscription!(backend) do
    unless is_nil(backend.codex_account_id) and backend.credentials == [] and
             match?(
               {kind, _}
               when kind in [
                      :api_key,
                      :bearer,
                      :google_api_key,
                      :azure_api_key,
                      :elevenlabs_api_key
                    ],
               backend.auth
             ) and
             is_nil(backend.cost_model) do
      raise ArgumentError,
            "subscription connections require one server-side API credential and no hardware cost model or Codex account"
    end

    unless (backend.models != [] or backend.subscription["model_selection"] == "all") and
             Enum.all?(backend.models, &(is_binary(&1) and not String.contains?(&1, "*"))) do
      raise ArgumentError,
            "subscription connections require explicit model IDs; discover and review models before enabling pooling"
    end

    %{backend | subscription: Subscription.validate!(backend.subscription)}
  end

  defp validate_codex_account!(%__MODULE__{codex_account_id: nil} = backend), do: backend

  defp validate_codex_account!(
         %__MODULE__{
           codex_account_id: id,
           provider: :openai_codex,
           dialect: nil,
           base_url: nil,
           transport_provider: nil,
           auth: :none,
           credentials: [],
           provider_options: [],
           upstream_path: nil
         } = backend
       )
       when is_binary(id) do
    if match?({:ok, _}, Ecto.UUID.cast(id)) and backend.id == "codex-" <> id,
      do: backend,
      else:
        raise(
          ArgumentError,
          "managed Codex backend must have its canonical codex-<account UUID> id"
        )
  end

  defp validate_codex_account!(_backend),
    do:
      raise(
        ArgumentError,
        "managed Codex accounts require openai_codex with no transport, URL, auth, credential or provider-option override"
      )

  defp validate_addressing!(%__MODULE__{dialect: nil, provider: nil} = backend) do
    raise ArgumentError, "backend #{backend.id}: either dialect or provider must be configured"
  end

  defp validate_addressing!(%__MODULE__{dialect: dialect} = backend)
       when dialect in [nil, :anthropic, :openai_chat, :responses],
       do: backend

  defp validate_addressing!(backend) do
    raise ArgumentError,
          "backend #{backend.id}: unknown dialect #{inspect(backend.dialect)}"
  end

  defp validate_provider!(%__MODULE__{provider: nil} = backend), do: backend

  defp validate_provider!(%__MODULE__{provider: provider} = backend) when is_atom(provider) do
    cond do
      match?({:ok, _}, ReqLLM.provider(provider)) ->
        backend

      not LLMDB.Catalog.provider_exists?(provider) ->
        validate_req_llm_provider!(backend, provider, "provider")

      backend.dialect || backend.transport_provider ->
        backend

      catalog_base_url(provider) ->
        backend

      true ->
        raise ArgumentError,
              "backend #{backend.id}: catalogue provider #{provider} requires an explicit wire format and endpoint"
    end
  end

  defp validate_provider!(backend) do
    raise ArgumentError,
          "backend #{backend.id}: provider must be a ReqLLM provider atom, got " <>
            inspect(backend.provider)
  end

  defp validate_transport_provider!(%__MODULE__{transport_provider: nil} = backend), do: backend

  defp validate_transport_provider!(%__MODULE__{transport_provider: transport} = backend)
       when is_atom(transport) do
    validate_req_llm_provider!(backend, transport, "transport_provider")
  end

  defp validate_transport_provider!(backend) do
    raise ArgumentError,
          "backend #{backend.id}: transport_provider must be a registered ReqLLM provider atom"
  end

  defp validate_req_llm_provider!(backend, provider, field) do
    case ReqLLM.provider(provider) do
      {:ok, _module} ->
        backend

      {:error, _reason} ->
        raise ArgumentError,
              "backend #{backend.id}: unknown ReqLLM provider #{inspect(provider)} in #{field}"
    end
  end

  defp validate_base_url!(%__MODULE__{base_url: url} = backend) when is_binary(url) do
    if valid_http_url?(url) do
      backend
    else
      raise ArgumentError, "backend #{backend.id}: base_url must be an http(s) URL"
    end
  end

  defp validate_base_url!(
         %__MODULE__{base_url: nil, dialect: nil, transport_provider: nil} = backend
       ) do
    if valid_http_url?(default_base_url(backend.provider)) do
      backend
    else
      raise ArgumentError,
            "backend #{backend.id}: base_url is required for provider #{inspect(backend.provider)}"
    end
  end

  defp validate_base_url!(backend) do
    raise ArgumentError, "backend #{backend.id}: base_url must be an http(s) URL"
  end

  @doc "The logical provider IDs available to the topology editor."
  @spec logical_providers() :: [atom()]
  def logical_providers do
    Enum.uniq(ReqLLM.Providers.list() ++ Enum.map(LLMDB.Catalog.providers(), & &1.id))
  end

  @doc "The native endpoint published by the adapter or the executable catalogue runtime."
  @spec default_base_url(atom()) :: String.t() | nil
  def default_base_url(provider) do
    case ReqLLM.provider(provider) do
      {:ok, module} ->
        if Code.ensure_loaded?(module) and function_exported?(module, :default_base_url, 0),
          do: module.default_base_url()

      {:error, _} ->
        catalog_base_url(provider)
    end
  end

  defp catalog_base_url(provider) do
    case LLMDB.provider(provider) do
      {:ok, %{catalog_only: false, runtime: %{base_url: url, auth: %{type: "bearer"}}}} -> url
      _ -> nil
    end
  end

  defp valid_http_url?(url) when is_binary(url) do
    String.starts_with?(url, "http://") or String.starts_with?(url, "https://")
  end

  defp valid_http_url?(_url), do: false

  defp validate_provider_options!(%__MODULE__{provider_options: options} = backend)
       when is_list(options) do
    keyword? = Keyword.keyword?(options)

    forbidden =
      if keyword?,
        do: Enum.filter(@gateway_owned_provider_options, &Keyword.has_key?(options, &1)),
        else: []

    if keyword? and forbidden == [] do
      reject_reserved_option_env!(options, backend.id)
      backend
    else
      raise ArgumentError,
            "backend #{backend.id}: provider_options must be a keyword list and cannot own " <>
              inspect(@gateway_owned_provider_options)
    end
  end

  defp validate_provider_options!(backend) do
    raise ArgumentError, "backend #{backend.id}: provider_options must be a keyword list"
  end

  # An `{:env, name}` anywhere inside provider options is read with the same
  # process environment as a credential and sent to the same base_url, so it
  # is held to the same deny-list, here at snapshot construction rather than
  # per request.
  defp reject_reserved_option_env!(options, backend_id) do
    for name <- option_envs(options) do
      cond do
        name == "" or String.contains?(name, ["=", <<0>>]) ->
          raise ArgumentError,
                "backend #{backend_id}: " <> CredentialEnv.message(name, :invalid)

        CredentialEnv.reserved?(name) ->
          raise ArgumentError,
                "backend #{backend_id}: " <> CredentialEnv.message(name, :reserved)

        true ->
          :ok
      end
    end

    :ok
  end

  # Mirrors `resolve_option/2`: a reference is an `{:env, name}` in value
  # position, never a keyword key.
  defp option_envs({:env, var}) when is_binary(var), do: [var]
  defp option_envs({_key, value}), do: option_envs(value)

  defp option_envs(value) when is_map(value),
    do: value |> Map.values() |> Enum.flat_map(&option_envs/1)

  defp option_envs(value) when is_list(value) do
    if Keyword.keyword?(value),
      do: value |> Keyword.values() |> Enum.flat_map(&option_envs/1),
      else: Enum.flat_map(value, &option_envs/1)
  end

  defp option_envs(_value), do: []

  defp validate_auth!(%__MODULE__{auth: auth} = backend)
       when auth in [:none, :provider, :client_passthrough],
       do: backend

  defp validate_auth!(%__MODULE__{auth: auth} = backend) do
    reject_reserved_env!(auth, backend.id)

    if valid_credential_auth?(auth) do
      backend
    else
      raise ArgumentError,
            "backend #{backend.id}: auth must be :none, :provider, :client_passthrough, " <>
              "a supported API-key header, or :bearer"
    end
  end

  defp validate_receive_timeout!(%__MODULE__{receive_timeout_ms: nil} = backend), do: backend

  defp validate_receive_timeout!(%__MODULE__{receive_timeout_ms: ms} = backend)
       when is_integer(ms) and ms > 0,
       do: backend

  defp validate_receive_timeout!(backend) do
    raise ArgumentError,
          "backend #{backend.id}: receive_timeout_ms must be a positive integer of " <>
            "milliseconds (or nil for the global 600s idle guard), got " <>
            inspect(backend.receive_timeout_ms)
  end

  defp forwarding!(backend, declared, trace_context) do
    %{
      backend
      | forwarding:
          Forwarding.normalize!(declared, trace_context, backend, ManagedPolicy.managed?())
    }
  end

  @doc "Whether this backend relays the client's W3C trace context (`:preserve`) or strips it."
  @spec trace_context(backend :: t() | map()) :: :strip | :preserve
  def trace_context(%{forwarding: %{} = forwarding}), do: Forwarding.trace_context(forwarding)
  def trace_context(_backend), do: :strip

  @doc """
  Resolves the auth setting to concrete request headers.

  `:client_passthrough` returns `:client` — the egress layer forwards the
  caller's own `authorization`/`x-api-key`/`anthropic-beta` headers untouched
  (the OAuth Pro/Max subscription path, docs/architecture.md#transport-and-dialects).
  """
  @spec resolve_auth(t()) ::
          {:headers, [{String.t(), String.t()}]} | :client | :provider | {:error, term()}
  def resolve_auth(%__MODULE__{codex_account_id: id}) when is_binary(id),
    do: {:error, :codex_account_requires_request_scope}

  def resolve_auth(%__MODULE__{auth: :none}), do: {:headers, []}
  def resolve_auth(%__MODULE__{auth: :client_passthrough}), do: :client

  def resolve_auth(%__MODULE__{auth: :provider} = backend) do
    if host_auth_allowed?(backend), do: :provider, else: {:error, :managed_credential}
  end

  def resolve_auth(%__MODULE__{auth: {kind, source}} = backend)
      when kind in [:api_key, :bearer, :google_api_key, :azure_api_key, :elevenlabs_api_key] do
    case fetch_secret(source, backend) do
      {:ok, secret} -> {:headers, auth_headers(kind, secret)}
      :error -> {:error, {:missing_credential, backend.id, source}}
    end
  end

  @doc "Resolves one enabled, model-scoped credential by configured weight."
  @spec resolve_auth(t(), String.t()) ::
          {:headers, [{String.t(), String.t()}]} | :client | :provider | {:error, term()}
  def resolve_auth(%__MODULE__{credentials: []} = backend, _model), do: resolve_auth(backend)

  def resolve_auth(%__MODULE__{} = backend, model) do
    eligible =
      Enum.filter(backend.credentials, fn credential ->
        credential.enabled and (credential.models == [] or model in credential.models)
      end)

    case choose_credential(backend.id, eligible) do
      nil ->
        {:error, {:missing_credential, backend.id, :no_enabled_credential_for_model}}

      %{auth: {kind, source}, id: id}
      when kind in [:api_key, :bearer, :google_api_key, :azure_api_key, :elevenlabs_api_key] ->
        case fetch_secret(source, backend) do
          {:ok, secret} -> {:headers, auth_headers(kind, secret)}
          :error -> {:error, {:missing_credential, backend.id, {:credential, id}}}
        end

      %{auth: :none} ->
        {:headers, []}
    end
  end

  @doc "Whether an explicit gateway-owned credential source can serve this model."
  @spec auth_configured?(compatible(), String.t()) :: boolean()
  def auth_configured?(backend, model) when is_binary(model) do
    backend = normalize(backend)

    case backend.credentials do
      [] -> auth_source_configured?(backend.auth, backend)
      credentials -> Enum.any?(credentials, &credential_configured?(&1, model, backend))
    end
  end

  defp credential_configured?(credential, model, backend) do
    credential.enabled and (credential.models == [] or model in credential.models) and
      auth_source_configured?(credential.auth, backend)
  end

  defp auth_source_configured?({kind, source}, backend)
       when kind in [:api_key, :bearer, :google_api_key, :azure_api_key, :elevenlabs_api_key],
       do: match?({:ok, _}, fetch_secret(source, backend))

  defp auth_source_configured?(:provider, backend), do: host_auth_allowed?(backend)
  defp auth_source_configured?(_, _backend), do: true

  defp auth_headers(:api_key, secret), do: [{"x-api-key", secret}]
  defp auth_headers(:google_api_key, secret), do: [{"x-goog-api-key", secret}]
  defp auth_headers(:azure_api_key, secret), do: [{"api-key", secret}]
  defp auth_headers(:elevenlabs_api_key, secret), do: [{"xi-api-key", secret}]
  defp auth_headers(:bearer, secret), do: [{"authorization", "Bearer " <> secret}]

  @doc "The ReqLLM transport provider for translated calls from this backend."
  @spec req_llm_provider(compatible()) :: {:ok, atom()} | {:error, :no_req_llm_provider}
  def req_llm_provider(%{} = backend) do
    case {Map.get(backend, :transport_provider), Map.get(backend, :provider),
          Map.get(backend, :dialect)} do
      {provider, _, _} when is_atom(provider) and not is_nil(provider) ->
        {:ok, provider}

      {_, provider, dialect} when is_atom(provider) and not is_nil(provider) ->
        {:ok, compatible_transport(provider, dialect)}

      {_, _, :anthropic} ->
        {:ok, :anthropic}

      {_, _, :openai_chat} ->
        {:ok, :openai}

      {_, _, :responses} ->
        {:ok, responses_transport(backend)}

      _other ->
        {:error, :no_req_llm_provider}
    end
  end

  # A provider-less Responses backend speaks the OpenAI Responses wire. Only
  # ChatGPT's Codex backend needs the Codex encoder, and it is the one host
  # that accepts it; vLLM, Ollama and hosted Responses servers would receive
  # Codex's `/codex/responses` path and instructions otherwise.
  defp responses_transport(backend) do
    case Map.get(backend, :base_url) do
      "https://chatgpt.com/" <> _codex -> :openai_codex
      _responses -> :openai
    end
  end

  defp compatible_transport(provider, nil), do: provider

  defp compatible_transport(provider, dialect) do
    case ReqLLM.provider(provider) do
      {:ok, _module} -> provider
      {:error, _reason} when dialect == :anthropic -> :anthropic
      {:error, _reason} -> :openai
    end
  end

  @doc "The logical provider retained for routing, pricing, and observability."
  @spec logical_provider(compatible()) :: atom() | nil
  def logical_provider(%{} = backend) do
    case Map.get(backend, :provider) do
      provider when is_atom(provider) and not is_nil(provider) -> provider
      _legacy_or_invalid -> nil
    end
  end

  @doc "Resolves environment references inside provider-specific ReqLLM options."
  @spec resolve_provider_options(t()) :: {:ok, keyword()} | {:error, term()}
  def resolve_provider_options(%__MODULE__{provider_options: options, id: backend_id} = backend) do
    if host_auth_allowed?(backend) or not ManagedGateway.host_provider_options?(options),
      do: resolve_keyword(options, backend_id),
      else: {:error, :managed_credential}
  end

  defp resolve_keyword(options, backend_id) do
    Enum.reduce_while(options, {:ok, []}, fn {key, value}, {:ok, resolved} ->
      case resolve_option(value, backend_id) do
        {:ok, value} -> {:cont, {:ok, [{key, value} | resolved]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, resolved} -> {:ok, Enum.reverse(resolved)}
      {:error, _reason} = error -> error
    end
  end

  defp resolve_option({:env, var} = source, backend_id) when is_binary(var) do
    case fetch_environment(var) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, {:missing_credential, backend_id, source}}
    end
  end

  defp resolve_option({key, value}, backend_id) do
    case resolve_option(value, backend_id) do
      {:ok, resolved} -> {:ok, {key, resolved}}
      {:error, _reason} = error -> error
    end
  end

  defp resolve_option(value, backend_id) when is_map(value) do
    Enum.reduce_while(value, {:ok, %{}}, fn {key, nested}, {:ok, resolved} ->
      case resolve_option(nested, backend_id) do
        {:ok, nested} -> {:cont, {:ok, Map.put(resolved, key, nested)}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp resolve_option(value, backend_id) when is_list(value) do
    if Keyword.keyword?(value) do
      resolve_keyword(value, backend_id)
    else
      resolve_list(value, backend_id)
    end
  end

  defp resolve_option(value, _backend_id), do: {:ok, value}

  defp resolve_list(values, backend_id) do
    values
    |> Enum.reduce_while({:ok, []}, &resolve_list_item(&1, backend_id, &2))
    |> reverse_resolved_list()
  end

  defp resolve_list_item(value, backend_id, {:ok, resolved}) do
    case resolve_option(value, backend_id) do
      {:ok, value} -> {:cont, {:ok, [value | resolved]}}
      {:error, _reason} = error -> {:halt, error}
    end
  end

  defp reverse_resolved_list({:ok, resolved}), do: {:ok, Enum.reverse(resolved)}
  defp reverse_resolved_list({:error, _reason} = error), do: error

  @doc "Does this backend serve the given model id? Patterns support a trailing `*`."
  @spec serves?(compatible(), model :: String.t()) :: boolean()
  def serves?(%{} = backend, model) when is_binary(model) do
    case Map.get(backend, :served_models) do
      # A plain `compatible()` map that never went through `from_config!/1`
      # carries no resolved set, so its declared list is the answer.
      nil -> model in models(backend)
      served -> MapSet.member?(served, model)
    end
  end

  defp fetch_environment(var) do
    case System.get_env(var) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> :error
    end
  end

  defp fetch_secret({:env, var}, backend) do
    if host_auth_allowed?(backend), do: fetch_environment(var), else: :error
  end

  # A host-owned backend on a managed installation reads host secrets. Every
  # other backend, standalone or customer, resolves only a vault entry stored
  # for the provider purpose, so an unrelated secret (an export or webhook
  # credential) cannot be sent to a provider URL. A `deployment.` name is the
  # host's own namespace: only the host seeds it, saving a new reference to a
  # non-provider secret is refused at write time (`CredentialDestination`), and
  # a standalone host's stored reference keeps resolving as it always has.
  defp fetch_secret({:secret, name}, backend) do
    cond do
      ManagedPolicy.managed?() and ManagedGateway.host_backend?(backend) -> Secrets.fetch(name)
      ManagedPolicy.managed?() -> Secrets.fetch_provider(name)
      String.starts_with?(name, "deployment.") -> Secrets.fetch(name)
      true -> Secrets.fetch_destination(name, "provider")
    end
  end

  # A literal comes from a trusted runtime declaration or a customer's typed
  # connection probe; persisted customer auth accepts references only.
  defp fetch_secret(literal, _backend) when is_binary(literal), do: {:ok, literal}

  defp host_auth_allowed?(backend),
    do: not ManagedPolicy.managed?() or ManagedGateway.host_backend?(backend)

  defp validate_credential!(config, backend_id) when is_map(config) do
    %{enabled: true, weight: 1, models: []}
    |> Map.merge(config)
    |> validate_credential_id!(backend_id)
    |> validate_credential_enabled!(backend_id)
    |> validate_credential_weight!(backend_id)
    |> validate_credential_models!(backend_id)
    |> validate_credential_auth!(backend_id)
  end

  defp validate_credential!(_config, backend_id) do
    raise ArgumentError, "backend #{backend_id}: credentials must be maps"
  end

  defp validate_credentials!(config) do
    credentials = Map.get(config, :credentials, [])

    unless is_list(credentials) do
      raise ArgumentError, "backend #{config.id}: credentials must be a list"
    end

    credentials = Enum.map(credentials, &validate_credential!(&1, config.id))
    ids = Enum.map(credentials, & &1.id)

    if Enum.uniq(ids) == ids do
      credentials
    else
      raise ArgumentError, "backend #{config.id}: credential ids must be unique"
    end
  end

  # Snapshot construction is where a reference is vetted, so the request path
  # never pays for it: a credential may not name one of Ixway's own variables
  # (`Ixway.Security.CredentialEnv`), whoever wrote the topology and whenever.
  defp reject_reserved_env!({_kind, {:env, env}}, backend_id) when is_binary(env) do
    if CredentialEnv.reserved?(env),
      do: raise(ArgumentError, "backend #{backend_id}: " <> CredentialEnv.message(env, :reserved))

    :ok
  end

  defp reject_reserved_env!(_auth, _backend_id), do: :ok

  defp valid_credential_auth?(:none), do: true

  defp valid_credential_auth?({kind, {:env, env}})
       when kind in [:api_key, :bearer, :google_api_key, :azure_api_key, :elevenlabs_api_key] and
              is_binary(env) and env != "",
       do: not CredentialEnv.reserved?(env)

  defp valid_credential_auth?({kind, {:secret, name}})
       when kind in [:api_key, :bearer, :google_api_key, :azure_api_key, :elevenlabs_api_key] and
              is_binary(name) and name != "",
       do: true

  defp valid_credential_auth?({kind, value})
       when kind in [:api_key, :bearer, :google_api_key, :azure_api_key, :elevenlabs_api_key] and
              is_binary(value) and value != "",
       do: true

  defp valid_credential_auth?(_auth), do: false

  defp validate_credential_id!(credential, backend_id) do
    unless is_binary(credential[:id]) and credential[:id] != "",
      do: raise(ArgumentError, "backend #{backend_id}: every credential needs a non-empty id")

    credential
  end

  defp validate_credential_enabled!(credential, backend_id) do
    unless credential[:enabled] in [true, false],
      do: raise(ArgumentError, "backend #{backend_id}: credential enabled must be boolean")

    credential
  end

  defp validate_credential_weight!(credential, backend_id) do
    unless is_integer(credential[:weight]) and credential[:weight] > 0,
      do: raise(ArgumentError, "backend #{backend_id}: credential weight must be positive")

    credential
  end

  # An empty list is the default and means "every model the backend serves";
  # a stated list narrows to those exact ids. Patterns are refused for the
  # same reason a backend's are (ADR-0111).
  defp validate_credential_models!(credential, backend_id) do
    unless is_list(credential[:models]) and Enum.all?(credential[:models], &is_binary/1),
      do: raise(ArgumentError, "backend #{backend_id}: credential models must be a list of ids")

    case Enum.filter(credential[:models], &String.contains?(&1, "*")) do
      [] ->
        credential

      patterns ->
        raise ArgumentError,
              "backend #{backend_id}: credential #{credential[:id]} narrows by model patterns " <>
                "(#{Enum.join(patterns, ", ")}), which are no longer supported. List the model " <>
                "IDs it serves, or omit `models` to let it serve every model the backend does."
    end
  end

  defp validate_credential_auth!(credential, backend_id) do
    reject_reserved_env!(credential[:auth], backend_id)

    unless valid_credential_auth?(credential[:auth]),
      do:
        raise(
          ArgumentError,
          "backend #{backend_id}: credential auth must be :none, a supported API-key header, or :bearer"
        )

    credential
  end

  defp choose_credential(_backend_id, []), do: nil

  defp choose_credential(backend_id, credentials) do
    total = Enum.reduce(credentials, 0, &(&1.weight + &2))
    slot = Ixway.Gateway.Registry.next_credential_slot(backend_id, total)

    Enum.reduce_while(credentials, slot, fn credential, remaining ->
      if remaining <= credential.weight,
        do: {:halt, credential},
        else: {:cont, remaining - credential.weight}
    end)
  end
end
