defmodule Ixway.Observe.AIBOM.Sources do
  @moduledoc """
  What the bill knows about a dispatched backend and model beyond the
  ledger: the operator's topology (`Ixway.Gateway.Registry`, the current
  `gateway.topology`), its model profiles and cards, and the `llm_db`
  catalogue settlement already prices from.

  Every fact is `%{value: term(), basis: basis()}`: `:configured` for the
  operator's declaration, `:catalogue` for `llm_db`, `:inferred` where a
  value follows from one of those by a stated rule. The topology is read as
  it is now, not as it was when a request was sent; a backend removed
  since leaves its ledger rows and no configured facts.

  Nothing here reads or returns a credential. An endpoint is reduced to its
  scheme, host and port before it leaves this module, so a `base_url` with
  user info, a path or a query cannot carry them into a bill.
  """

  alias Ixway.Gateway.{Backend, Registry}

  @type basis :: :observed | :configured | :catalogue | :inferred | :declared
  @type fact :: %{
          required(:value) => term(),
          required(:basis) => basis(),
          optional(:evidence) => map(),
          optional(:stale) => boolean(),
          optional(:conflict) => boolean()
        }

  # Providers that publish the models they serve on their own API, so the
  # host is the producer when the catalogue names no canonical producer.
  @first_party ~w(anthropic openai google mistral xai deepseek cohere)a

  @doc "The backend as currently configured, or `nil` when the topology no longer has it."
  @spec backend(id :: String.t()) :: Backend.t() | nil
  def backend(id) when is_binary(id) do
    case Registry.dispatch_backend(id) do
      {:ok, backend} -> backend
      :error -> nil
    end
  end

  @doc "The catalogue entry for a model on a backend's logical provider, or `nil`."
  @spec catalogue(Backend.t() | nil, model :: String.t()) :: LLMDB.Model.t() | nil
  def catalogue(nil, _model), do: nil

  def catalogue(backend, model) do
    with provider when not is_nil(provider) <- Backend.logical_provider(backend),
         {:ok, %LLMDB.Model{} = entry} <- safe_lookup(provider, model) do
      entry
    else
      _missing -> nil
    end
  end

  defp safe_lookup(provider, model) do
    LLMDB.model(provider, model)
  rescue
    # An unloaded catalogue or an unparseable id is a miss, not a failed bill.
    _error -> :error
  end

  # Engines that serve weights the operator runs: the engine is software the
  # operator installed, never the party supplying the model.
  @self_hosting_engines ~w(local ollama vllm sglang llamacpp trt_llm)a

  @doc "Whether the backend runs on the operator's own hardware."
  @spec local?(Backend.t() | nil) :: boolean()
  def local?(nil), do: false
  def local?(backend), do: Backend.local?(backend)

  @doc """
  Whether the operator runs the backend's engine: it is local, or its engine
  is one that serves weights the operator deployed (Ollama, vLLM, SGLang,
  llama.cpp, TensorRT-LLM), wherever its hardware sits. Such a backend's
  logical provider names the engine's wire API, not a supplier, so the bill
  names no supplier for it.
  """
  @spec self_hosted?(Backend.t() | nil) :: boolean()
  def self_hosted?(nil), do: false

  def self_hosted?(backend),
    do: local?(backend) or Map.get(backend, :engine) in @self_hosting_engines

  @doc """
  The service facts of a configured backend: logical and transport
  provider, wire dialect, engine, location, endpoint origin, region where
  the configuration states one, billing channel, deployment revision and
  the kind of credential configured (never the credential).
  """
  @spec service_facts(Backend.t()) :: %{optional(atom()) => fact()}
  def service_facts(%Backend{} = backend) do
    %{
      provider: configured(atom_string(Backend.logical_provider(backend))),
      transport_provider: configured(atom_string(backend.transport_provider)),
      dialect: configured(atom_string(backend.dialect)),
      engine: configured(atom_string(backend.engine)),
      location: location(backend),
      endpoint: endpoint(backend),
      region: region(backend),
      billing_channel: configured(billing_channel(backend)),
      deployment_revision: configured(backend.deployment_revision),
      auth_configured: configured(auth_kind(backend.auth)),
      lifecycle: configured(atom_string(backend.lifecycle))
    }
    |> drop_unknown()
  end

  @doc "The catalogue's facts about one model, keyed for a component's `facts`."
  @spec catalogue_facts(LLMDB.Model.t() | nil) :: %{optional(atom()) => fact()}
  def catalogue_facts(nil), do: %{}

  def catalogue_facts(%LLMDB.Model{} = entry) do
    limits = entry.limits || %{}
    modalities = entry.modalities || %{}
    lifecycle = entry.lifecycle || %{}

    %{
      catalogue_ref: catalogued("#{entry.provider}:#{entry.id}"),
      display_name: catalogued(entry.name),
      family: catalogued(entry.family),
      release_date: catalogued(entry.release_date),
      last_updated: catalogued(entry.last_updated),
      knowledge_cutoff: catalogued(entry.knowledge),
      input_modalities: catalogued(modality_list(modalities[:input])),
      output_modalities: catalogued(modality_list(modalities[:output])),
      context_limit: catalogued(limits[:context]),
      output_limit: catalogued(limits[:output]),
      lifecycle_status: catalogued(lifecycle[:status]),
      deprecated: catalogued(entry.deprecated),
      retired: catalogued(entry.retired),
      deprecated_at: catalogued(lifecycle[:deprecated_at]),
      retires_at: catalogued(lifecycle[:retires_at]),
      replacement: catalogued(lifecycle[:replacement]),
      primary_task: catalogued(primary_task(entry)),
      doc_url: catalogued(entry.doc_url),
      open_weights: catalogued(open_weights(entry.extra))
    }
    |> drop_unknown()
  end

  # The task a catalogue entry's own data supports, or nil. Only values the
  # catalogue states explicitly count: `capabilities.chat` defaults to true
  # for every entry, so it says nothing; a rerank flag, an embeddings
  # capability without text output, or the output and input modalities do.
  defp primary_task(%LLMDB.Model{} = entry) do
    capabilities = entry.capabilities || %{}
    modalities = entry.modalities || %{}

    task(
      capabilities[:rerank] == true,
      embeddings?(capabilities[:embeddings]),
      modality_list(modalities[:input]) || [],
      modality_list(modalities[:output]) || []
    )
  end

  defp task(true = _rerank, _embeddings, _inputs, _outputs), do: "rerank"

  defp task(_rerank, embeddings?, inputs, outputs),
    do: by_modality(embeddings? and "text" not in outputs, inputs, outputs)

  defp by_modality(true = _embedding, _inputs, _outputs), do: "embedding"
  defp by_modality(_embedding, _inputs, ["image"]), do: "image-generation"
  defp by_modality(_embedding, _inputs, ["audio"]), do: "speech-generation"
  defp by_modality(_embedding, ["audio"], ["text"]), do: "transcription"

  defp by_modality(_embedding, inputs, outputs),
    do: if("text" in outputs and "text" in inputs, do: "text-generation")

  defp embeddings?(true), do: true
  defp embeddings?(%{} = _dimensions), do: true
  defp embeddings?(_absent), do: false

  @doc """
  The operator's model profile and model card for one model on one backend:
  context, revision, quantization and source reference; the card's
  evidence reference and revision (not its text).
  """
  @spec operator_facts(Backend.t() | nil, model :: String.t()) :: %{optional(atom()) => fact()}
  def operator_facts(nil, _model), do: %{}

  def operator_facts(%Backend{} = backend, model) do
    profile = Backend.model_profile(backend, model)
    card = card(backend.id, model)

    %{
      profile_context_tokens: configured(profile["context_tokens"]),
      profile_revision: configured(profile["revision"]),
      profile_quantization: configured(profile["quantization"]),
      profile_source_ref: configured(profile["source_ref"]),
      card_evidence_ref: configured(card["evidence_ref"]),
      card_revision: configured(card["revision"])
    }
    |> drop_unknown()
  end

  defp card(backend_id, model) do
    Registry.config()
    |> Keyword.get(:model_cards, [])
    |> Enum.find_value(%{}, fn
      %{backend: ^backend_id, model: ^model, card: %{} = card} -> card
      _other -> nil
    end)
  end

  @doc """
  Who made the model, where it can be told: the catalogue's canonical id
  names its producer, or a first-party provider serving its own model is.
  `nil` otherwise; a hosting provider is not assumed to be the producer.
  """
  @spec producer(LLMDB.Model.t() | nil, Backend.t() | nil) :: fact() | nil
  def producer(%LLMDB.Model{extra: %{"canonical_model_id" => canonical}}, _backend)
      when is_binary(canonical) do
    case String.split(canonical, "/", parts: 2) do
      [producer, _model] when producer != "" -> catalogued(producer)
      _unqualified -> nil
    end
  end

  def producer(%LLMDB.Model{provider: provider}, _backend) when provider in @first_party,
    do: %{value: Atom.to_string(provider), basis: :inferred}

  def producer(_entry, _backend), do: nil

  @doc """
  The owner of the Hugging Face repository an operator `source_ref` names
  (`meta-llama` for `https://huggingface.co/meta-llama/Meta-Llama-3-8B`), or
  `nil`. It is who published the weights the operator says it deployed; a
  republished or quantized copy names its republisher.
  """
  @spec huggingface_owner(source_ref :: String.t() | nil) :: String.t() | nil
  def huggingface_owner(source_ref) do
    case huggingface_repository(source_ref) do
      {owner, _name} -> owner
      nil -> nil
    end
  end

  @doc """
  A Hugging Face package URL for a local model whose operator `source_ref`
  names a Hugging Face repository, or `nil`. Hosted API models have no purl
  type and get none.
  """
  @spec huggingface_purl(source_ref :: String.t() | nil, revision :: String.t() | nil) ::
          String.t() | nil
  def huggingface_purl(source_ref, revision) do
    case huggingface_repository(source_ref) do
      {owner, name} -> "pkg:huggingface/#{owner}/#{name}" <> commit(revision)
      nil -> nil
    end
  end

  defp huggingface_repository(source_ref) when is_binary(source_ref) do
    repository =
      case source_ref do
        "https://huggingface.co/" <> rest -> rest
        "hf://" <> rest -> rest
        "pkg:huggingface/" <> rest -> rest |> String.split("@", parts: 2) |> hd()
        _other -> nil
      end

    with repository when is_binary(repository) <- repository,
         [owner, name] <- String.split(String.trim_trailing(repository, "/"), "/"),
         true <- Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._-]*\z/, owner),
         true <- Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._-]*\z/, name) do
      {owner, name}
    else
      _not_huggingface -> nil
    end
  end

  defp huggingface_repository(_source_ref), do: nil

  defp commit(revision) when is_binary(revision) do
    if Regex.match?(~r/\A[0-9a-f]{40}\z/, revision), do: "@" <> revision, else: ""
  end

  defp commit(_revision), do: ""

  @doc """
  `scheme://host[:port]` of a URL, or `nil`: user info, path, query and
  fragment never survive. Only `http` and `https` are kept.
  """
  @spec origin(url :: String.t() | nil) :: String.t() | nil
  def origin(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host, port: port}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        host = if String.contains?(host, ":"), do: "[" <> host <> "]", else: host
        port = if port in [nil, URI.default_port(scheme)], do: "", else: ":#{port}"
        scheme <> "://" <> String.downcase(host) <> port

      _other ->
        nil
    end
  end

  def origin(_url), do: nil

  @doc "The host of an origin or URL, or `nil`."
  @spec host(url :: String.t() | nil) :: String.t() | nil
  def host(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) and host != "" -> String.downcase(host)
      _other -> nil
    end
  end

  def host(_url), do: nil

  defp location(backend) do
    case Map.get(backend, :location) do
      location when location in [:local, :cloud, :unknown] ->
        configured(Atom.to_string(location))

      nil ->
        # The legacy rule: no declared location, so the engine decides.
        %{value: if(Backend.local?(backend), do: "local", else: "cloud"), basis: :inferred}
    end
  end

  defp endpoint(%Backend{base_url: url}) when is_binary(url), do: configured(origin(url))

  defp endpoint(%Backend{} = backend) do
    case Backend.logical_provider(backend) do
      nil -> nil
      provider -> %{value: provider |> default_base_url() |> origin(), basis: :inferred}
    end
  end

  defp default_base_url(provider) do
    Backend.default_base_url(provider)
  rescue
    _error -> nil
  end

  # A region the configuration states: an AWS regional host, a Vertex
  # regional host, or a literal `region` provider option.
  defp region(%Backend{} = backend) do
    host = host(backend.base_url)

    from_host =
      host && (aws_region(host) || vertex_region(host))

    cond do
      from_host -> %{value: from_host, basis: :inferred}
      region = literal_region(backend.provider_options) -> configured(region)
      true -> nil
    end
  end

  defp aws_region(host) do
    case Regex.run(
           ~r/\A(?:bedrock-runtime|bedrock)(?:-fips)?\.([a-z]{2}(?:-gov)?-[a-z]+-\d)\.amazonaws\.com\z/,
           host
         ) do
      [_host, region] -> region
      nil -> nil
    end
  end

  defp vertex_region(host) do
    case Regex.run(~r/\A([a-z]+-[a-z]+\d+)-aiplatform\.googleapis\.com\z/, host) do
      [_host, region] -> region
      nil -> nil
    end
  end

  defp literal_region(options) when is_list(options) do
    case Keyword.get(options, :region) do
      region when is_binary(region) ->
        if Regex.match?(~r/\A[a-z0-9-]{2,32}\z/, region), do: region

      _env_or_absent ->
        nil
    end
  end

  defp literal_region(_options), do: nil

  defp billing_channel(%Backend{} = backend) do
    cond do
      Backend.local?(backend) -> "local"
      not is_nil(backend.subscription) or not is_nil(backend.codex_account_id) -> "subscription"
      true -> "api"
    end
  end

  # The kind of credential only: `{:api_key, {:env, "NAME"}}` is "api_key".
  defp auth_kind(auth) when is_atom(auth), do: Atom.to_string(auth)
  defp auth_kind({kind, _source}) when is_atom(kind), do: Atom.to_string(kind)
  defp auth_kind(_other), do: nil

  defp modality_list(values) when is_list(values) and values != [],
    do: values |> Enum.map(&to_string/1) |> Enum.sort()

  defp modality_list(_values), do: nil

  defp open_weights(%{"open_weights" => value}) when is_boolean(value), do: value
  defp open_weights(_extra), do: nil

  defp atom_string(nil), do: nil
  defp atom_string(value) when is_atom(value), do: Atom.to_string(value)
  defp atom_string(value) when is_binary(value), do: value

  defp configured(nil), do: nil
  defp configured(value), do: %{value: value, basis: :configured}

  defp catalogued(nil), do: nil
  defp catalogued(value), do: %{value: value, basis: :catalogue}

  defp drop_unknown(facts) do
    facts
    |> Enum.reject(fn {_key, fact} -> is_nil(fact) or is_nil(fact.value) end)
    |> Map.new()
  end
end
