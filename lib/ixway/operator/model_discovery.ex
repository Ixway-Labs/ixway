defmodule Ixway.Operator.ModelDiscovery do
  @moduledoc """
  Read-only model discovery for operator review. Queries configured endpoints,
  never inference, with bounded time, response size and pagination. Credentials
  never enter results or errors; redirects are disabled. Ollama artifact metadata
  and provider capability flags take precedence over bundled LLMDB suggestions.
  Neither source assigns quality classes. Applying suggestions is a separate
  topology write, so discovery cannot silently overwrite an operator declaration.
  A managed Codex connection's ids are described by the OpenAI rows behind them
  (ADR-0170); which ids the account may use is still its policy, so the bundled
  *list* offered for it stays empty.

  Exact catalogue descriptions are returned as optional `model_card` snapshots
  with an evidence reference and content revision. They remain catalogue claims
  even when endpoint feature flags are verified. No linked web page is fetched,
  and missing descriptions stay missing.

  Every result carries an `outcome` and, unless the provider answered, a
  sentence (`warning`) an operator can act on:

    * `:discovered` — the provider's own model list answered.
    * `:not_verified` — there was nothing to ask, or nothing to ask *with*: a
      connection whose clients bring their own login, a Codex account, an
      engine with no model-list endpoint.
    * `:failed` — the endpoint was asked and did not answer with a model list.
      The sentence names the cause (a rejected key, a 404 at the URL asked,
      connection refused, a timeout) rather than one "unavailable" for all of
      them, because each points at a different fix.

  Bundled catalogue suggestions are mentioned only when there are some; a
  custom or local endpoint has none, and promising them there sends the
  reader looking at an empty table.
  """
  alias Ixway.Gateway.Backend
  alias Ixway.LocalInference.DeploymentFacts
  alias Ixway.Operator.ModelCard

  @capabilities ~w(tools vision thinking audio completion)
  @max_models 500
  @max_body_bytes 1_048_576
  @receive_timeout_ms 3_000
  @request_timeout_ms 5_000

  @type outcome :: :discovered | :not_verified | :failed
  @type result :: %{
          models: [map()],
          source: String.t(),
          partial: boolean(),
          outcome: outcome(),
          warning: String.t() | nil
        }

  @doc "Read-only serving identity; missing engine facts remain explicitly unknown."
  @spec deployment_facts(Backend.t(), String.t()) :: {:ok, map()} | {:error, atom()}
  def deployment_facts(backend, model) do
    with true <- Backend.local?(backend),
         {:ok, url, :ollama} <- endpoint(backend),
         {:headers, auth} <- Backend.resolve_auth(backend),
         {:ok, %{"models" => tags}} when is_list(tags) <-
           request(:get, url <> "/api/tags", auth, []),
         %{} = tag <-
           Enum.find(
             Enum.take(tags, @max_models),
             &(is_map(&1) and (&1["name"] || &1["model"]) == model)
           ),
         {:ok, %{} = show} <- request(:post, url <> "/api/show", auth, json: %{model: model}) do
      version =
        case request(:get, url <> "/api/version", auth, []) do
          {:ok, %{} = value} -> value
          _ -> %{}
        end

      {:ok, DeploymentFacts.ollama(tag, show, version)}
    else
      :unsupported -> {:ok, DeploymentFacts.unknown()}
      {:ok, _url, _other} -> {:ok, DeploymentFacts.unknown()}
      _ -> {:error, :deployment_observation_unavailable}
    end
  end

  @doc "Lists discoverable generation models and marks catalogue fallback when live verification is unavailable."
  @spec discover(backend :: Backend.t()) :: {:ok, result()}
  def discover(%Backend{codex_account_id: id} = backend) when is_binary(id),
    do: catalogue(backend, :not_verified, not_verified(:codex_account))

  def discover(%Backend{auth: :client_passthrough} = backend),
    do: catalogue(backend, :not_verified, not_verified(:client))

  def discover(backend) do
    case endpoint(backend) do
      {:ok, url, kind} ->
        with {:headers, headers} <- Backend.resolve_auth(backend),
             {:ok, models, partial} <- fetch_models(url, kind, headers, nil, [], 0) do
          describe_models(backend, models, kind, url, headers, partial)
        else
          access when access in [:client, :provider] ->
            catalogue(backend, :not_verified, not_verified(access))

          {:error, reason} ->
            catalogue(backend, :failed, failure(reason))
        end

      :unsupported ->
        catalogue(backend, :not_verified, not_verified(:unsupported))
    end
  end

  @doc "Complete provider model IDs for opted-in background synchronization; never catalogue fallback."
  @spec discover_ids(backend :: Backend.t()) :: {:ok, [String.t()]} | {:error, atom()}
  def discover_ids(backend), do: discover_ids(backend, Backend.resolve_auth(backend))

  @doc false
  @spec discover_ids(
          backend :: Backend.t(),
          access ::
            {:headers, [{String.t(), String.t()}]} | :client | :provider | {:error, term()}
        ) :: {:ok, [String.t()]} | {:error, :model_discovery_unavailable}
  def discover_ids(backend, access) do
    with {:ok, url, kind} <- endpoint(backend),
         {:headers, headers} <- access,
         {:ok, models, false} <- fetch_models(url, kind, headers, nil, [], 0) do
      {:ok,
       models
       |> generation_models_for(backend)
       |> Enum.map(&(&1["id"] || &1["name"]))
       |> Enum.uniq()
       |> Enum.sort()}
    else
      _ -> {:error, :model_discovery_unavailable}
    end
  end

  defp generation_models_for(models, backend), do: generation_models(backend, models)

  defp not_verified(:codex_account),
    do: "Managed by a Codex account: its models come from that account's policy in Settings."

  defp not_verified(:client),
    do: "Each client signs in with its own provider login, so there is nothing to verify here."

  defp not_verified(:provider),
    do:
      "This connection signs in with the server's provider credentials, which discovery " <>
        "does not read, so its model list was not checked."

  defp not_verified(:unsupported),
    do: "This kind of connection has no model-list endpoint to ask."

  defp describe_models(backend, models, kind, url, headers, partial) do
    models = generation_models(backend, models)
    {detailed, rest} = Enum.split(models, if(kind == :ollama, do: 20, else: @max_models))

    rows =
      detailed
      |> Task.async_stream(&describe(backend, &1, kind, url, headers),
        max_concurrency: 4,
        timeout: 6_000,
        on_timeout: :kill_task
      )
      |> Enum.zip(detailed)
      |> Enum.map(fn
        {{:ok, row}, _original} -> row
        {_, original} -> suggestion(backend, original["id"] || original["name"])
      end)

    rows = rows ++ Enum.map(rest, &suggestion(backend, &1["id"] || &1["name"]))

    {:ok,
     %{
       models: rows,
       source: "Provider API",
       partial: partial or rest != [],
       outcome: :discovered,
       warning: nil
     }}
  end

  @doc "Looks up catalogue suggestions using the connection’s provider identity and the exact model ID."
  @spec suggestion(Backend.compatible(), String.t()) :: map()
  def suggestion(backend, id), do: catalogue_suggestion(catalogue_provider(backend), id)

  # Legacy raw-wire backends may omit provider. Only known provider origins
  # establish catalogue identity; a compatible dialect alone does not.
  defp catalogue_provider(%{provider: provider}) when not is_nil(provider), do: provider

  defp catalogue_provider(%{base_url: url}) when is_binary(url) do
    case URI.parse(url).host do
      "api.anthropic.com" -> :anthropic
      "api.openai.com" -> :openai
      "chatgpt.com" -> :openai_codex
      "ollama.com" -> :ollama_cloud
      _ -> nil
    end
  end

  defp catalogue_provider(_backend), do: nil

  @doc """
  The bundled catalogue row for `backend`'s exact model ID, by the same
  provider identity `suggestion/2` uses, or `:error`.
  """
  @spec catalogue_model(Backend.compatible(), String.t()) :: {:ok, map()} | :error
  def catalogue_model(backend, id) when is_binary(id),
    do: catalogue_row(catalogue_provider(backend), id)

  @doc "Standard technical capabilities for an exact provider/model ID; never quality or entitlement."
  @spec catalogue_suggestion(atom() | String.t() | nil, String.t()) :: map()
  def catalogue_suggestion(provider, id) do
    codex? = provider in [:openai_codex, "openai_codex"]

    case catalogue_row(provider, id) do
      {:ok, model} ->
        %{
          id: id,
          capabilities: catalogue_capabilities(model),
          source: if(codex?, do: "Bundled OpenAI catalogue", else: "Bundled catalogue")
        }
        |> with_model_card(model)

      _absent ->
        %{id: id, capabilities: [], source: "Unknown"}
    end
  end

  defp with_model_card(suggestion, model) do
    case ModelCard.from_catalogue(model) do
      nil -> suggestion
      card -> Map.put(suggestion, :model_card, card)
    end
  end

  # Preserve the shared description order without treating the OpenAI
  # catalogue as a Codex account's model entitlement (ADR-0170).
  defp catalogue_row(provider, id) do
    providers =
      if provider in [:openai_codex, "openai_codex"],
        do: Backend.catalogue_providers(%{provider: :openai_codex}),
        else: List.wrap(provider)

    Enum.find_value(providers, :error, fn provider ->
      case LLMDB.model({provider, id}) do
        {:ok, model} -> {:ok, model}
        {:error, _absent} -> nil
      end
    end)
  end

  defp catalogue_capabilities(model) do
    caps = model.capabilities || %{}
    inputs = (model.modalities || %{}) |> Map.get(:input, []) |> List.wrap()

    values = [
      {"tools", get_in(caps, [:tools, :enabled]) == true},
      {"thinking", get_in(caps, [:reasoning, :enabled]) == true},
      {"vision", :image in inputs},
      {"audio", :audio in inputs},
      {"completion", Map.get(caps, :chat) == true}
    ]

    for {cap, true} <- values, do: cap
  end

  defp catalogue(backend, outcome, message) do
    provider = catalogue_provider(backend)
    bundled = bundled_models(provider)
    ids = Enum.uniq(bundled ++ Enum.reject(backend.models, &String.contains?(&1, "*")))

    {:ok,
     %{
       models: Enum.map(Enum.take(ids, @max_models), &suggestion(backend, &1)),
       source: "Bundled catalogue",
       partial: length(ids) > @max_models,
       outcome: outcome,
       warning: message <> suggestions_note(bundled)
     }}
  end

  defp bundled_models(:nvidia), do: Backend.provider_catalogue(%{provider: :nvidia})
  defp bundled_models(nil), do: []

  defp bundled_models(provider),
    do: provider |> LLMDB.models() |> Enum.reject(&LLMDB.Model.retired?/1) |> Enum.map(& &1.id)

  # A hosted /models list spans multiple NIM operations and is not a chat
  # execution contract. Unknown IDs need an explicit operator declaration;
  # doing so does not synthesize capabilities for them.
  defp generation_models(%{provider: :nvidia} = backend, models) do
    eligible = MapSet.new(Backend.provider_catalogue(backend) ++ Backend.models(backend))
    Enum.filter(models, &MapSet.member?(eligible, &1["id"] || &1["name"]))
  end

  # Go also lists decision and embedding models on its OpenAI-compatible endpoint.
  defp generation_models(%{provider: :opencode_go}, models),
    do: Enum.filter(models, &(&1["type"] == "chat"))

  defp generation_models(_backend, models), do: models

  defp suggestions_note([]), do: ""

  defp suggestions_note(bundled),
    do:
      " Showing #{length(bundled)} models from the bundled catalogue; " <>
        "what this account can use is not checked."

  defp endpoint(%{provider: :ollama, base_url: url}) when is_binary(url),
    do: {:ok, String.trim_trailing(url, "/") |> String.trim_trailing("/v1"), :ollama}

  defp endpoint(%{engine: :ollama, base_url: url}) when is_binary(url),
    do: {:ok, String.trim_trailing(url, "/") |> String.trim_trailing("/v1"), :ollama}

  # A raw OpenAI dialect names its own API base whatever encoder translation
  # uses, so its model list is `<api base>/models` either way.
  defp endpoint(%{dialect: dialect, base_url: url, engine: engine} = backend)
       when dialect in [:openai_chat, :responses] and is_binary(url) and
              engine not in [:bedrock, :vertex] and not is_nil(backend.transport_provider),
       do: {:ok, Backend.api_base_url(backend), :openai}

  defp endpoint(%{transport_provider: transport}) when not is_nil(transport), do: :unsupported
  defp endpoint(%{engine: engine}) when engine in [:bedrock, :vertex], do: :unsupported
  defp endpoint(%{codex_account_id: id}) when not is_nil(id), do: :unsupported

  defp endpoint(%{provider: :cloudflare_workers_ai, base_url: url}) when is_binary(url) do
    root = url |> String.trim_trailing("/") |> String.trim_trailing("/v1")
    {:ok, root, :cloudflare_workers_ai}
  end

  # The raw dialect's own API base, so a declared prefix (`/v1beta/openai`,
  # `/api/paas/v4`) lists `<prefix>/models` too.
  defp endpoint(%{dialect: dialect, base_url: url} = backend)
       when dialect in [:openai_chat, :responses, :anthropic] and is_binary(url),
       do: {:ok, Backend.api_base_url(backend), endpoint_kind(backend)}

  defp endpoint(backend) do
    provider = Backend.logical_provider(backend)
    base = backend.base_url || default_url(provider)

    if is_binary(base) and
         (provider in [:openai, :anthropic, :nvidia] or
            backend.engine in [:local, :vllm, :sglang]) do
      base = String.trim_trailing(base, "/")

      {:ok, if(String.ends_with?(base, "/v1"), do: base, else: base <> "/v1"),
       endpoint_kind(backend)}
    else
      native_list_endpoint(backend, provider)
    end
  end

  # Native API bases already include their provider-specific prefix. A hosted
  # provider with a different listing contract fails discovery without replacing
  # its last complete list. Never forward an auth header to a guessed origin.
  defp native_list_endpoint(backend, provider) do
    with true <- Backend.hosted_catalogue?(backend),
         {:ok, _} <- ReqLLM.provider(provider),
         base when is_binary(base) and base != "" <-
           backend.base_url || Backend.default_base_url(provider) do
      {:ok, String.trim_trailing(base, "/"), endpoint_kind(backend)}
    else
      _ -> :unsupported
    end
  end

  defp endpoint_kind(backend) do
    if Backend.logical_provider(backend) == :anthropic or backend.dialect == :anthropic,
      do: :anthropic,
      else: :openai
  end

  defp default_url(:openai), do: "https://api.openai.com/v1"
  defp default_url(:anthropic), do: "https://api.anthropic.com/v1"
  defp default_url(:nvidia), do: "https://integrate.api.nvidia.com/v1"
  defp default_url(_), do: nil

  defp fetch_models(url, :cloudflare_workers_ai = kind, headers, cursor, acc, page) do
    path = url <> "/models/search"
    query = [task: "Text Generation", per_page: 100, page: page + 1]

    with {:ok, body} <- request(:get, path, headers, params: query),
         %{"success" => true, "errors" => [], "result" => rows} when is_list(rows) <- body do
      models =
        for %{"name" => name, "task" => %{"name" => "Text Generation"}} <- rows,
            is_binary(name),
            byte_size(name) in 1..255,
            do: %{"id" => name}

      acc = Enum.uniq_by(acc ++ models, & &1["id"])
      more = length(rows) >= 100

      if more and page < 3 and length(acc) < @max_models,
        do: fetch_models(url, kind, headers, cursor, acc, page + 1),
        else: {:ok, Enum.take(acc, @max_models), more or length(acc) > @max_models}
    else
      {:error, reason} -> {:error, {reason, path}}
      _ -> {:error, {:not_a_model_list, path}}
    end
  end

  defp fetch_models(url, kind, headers, cursor, acc, page) do
    path = if kind == :ollama, do: "/api/tags", else: "/models"
    params = if cursor, do: [after_id: cursor, limit: 100], else: [limit: 100]

    with {:ok, body} <- request(:get, url <> path, headers(kind, headers), params: params),
         rows when is_list(rows) <- model_rows(body, kind) do
      valid = Enum.filter(rows, &valid_model?/1)
      acc = acc ++ valid

      if length(valid) == length(rows) do
        next_page(url, kind, headers, cursor, acc, page, body, body["has_more"] == true)
      else
        {:ok, Enum.take(acc, @max_models), true}
      end
    else
      {:error, reason} -> {:error, {reason, url <> path}}
      _not_a_model_list -> {:error, {:not_a_model_list, url <> path}}
    end
  end

  defp model_rows(body, :ollama) when is_map(body), do: body["models"]
  defp model_rows(body, _kind) when is_map(body), do: body["data"]
  defp model_rows(_body, _kind), do: nil

  defp next_page(url, kind, headers, cursor, acc, page, body, more) do
    if more and kind == :anthropic and is_binary(body["last_id"]) and
         body["last_id"] != cursor and page < 4 and length(acc) < @max_models do
      fetch_models(url, kind, headers, body["last_id"], acc, page + 1)
    else
      {:ok, Enum.take(acc, @max_models), more or length(acc) > @max_models}
    end
  end

  defp describe(backend, row, :ollama, url, headers) do
    id = row["name"] || row["id"]

    case request(:post, url <> "/api/show", headers, json: %{model: id}) do
      {:ok, %{"capabilities" => caps}} when is_list(caps) ->
        backend
        |> suggestion(id)
        |> Map.merge(%{
          capabilities: Enum.filter(caps, &(&1 in @capabilities)),
          source: "Provider API"
        })

      _ ->
        suggestion(backend, id)
    end
  end

  defp describe(backend, row, _kind, _url, _headers) do
    id = row["id"] || row["name"]
    fallback = suggestion(backend, id)

    case row["capabilities"] do
      caps when is_map(caps) -> merge_capabilities(id, caps, fallback)
      _ -> fallback
    end
  end

  defp merge_capabilities(id, caps, fallback) do
    values = [
      {"tools", "tool_calling"},
      {"vision", "vision"},
      {"thinking", "thinking"},
      {"audio", "audio"}
    ]

    known = Enum.filter(values, fn {_, key} -> is_boolean(supported(caps[key])) end)

    if known == [] do
      fallback
    else
      overridden = Enum.map(known, &elem(&1, 0))
      supported = for {cap, key} <- known, supported(caps[key]) == true, do: cap

      Map.merge(fallback, %{
        id: id,
        capabilities: Enum.uniq((fallback.capabilities -- overridden) ++ supported),
        source:
          if(fallback.source == "Unknown", do: "Provider API", else: "Provider API + catalogue")
      })
    end
  end

  defp valid_model?(row) when is_map(row) do
    id = row["id"] || row["name"]
    is_binary(id) and byte_size(id) in 1..255
  end

  defp valid_model?(_), do: false
  defp supported(%{"supported" => value}) when is_boolean(value), do: value
  defp supported(_), do: nil

  defp headers(:anthropic, headers), do: [{"anthropic-version", "2023-06-01"} | headers]

  defp headers(_, headers), do: headers

  defp request(method, url, headers, extra) do
    opts = [
      method: method,
      url: url,
      headers: headers,
      retry: false,
      redirect: false,
      receive_timeout: @receive_timeout_ms,
      request_timeout: @request_timeout_ms,
      decode_body: false,
      into: &collect/2,
      # A managed customer's endpoint is checked again as the connection
      # opens, saved or not (ADR-0252 decision 4).
      connect_options: Ixway.EgressGuard.connect_options()
    ]

    case Req.request(Keyword.merge(opts, extra)) do
      {:ok, %{status: 200, private: %{discovery_overflow: true}}} ->
        {:error, :too_large}

      {:ok, %{status: 200, body: body}} ->
        case Jason.decode(IO.iodata_to_binary(body || [])) do
          {:ok, decoded} -> {:ok, decoded}
          {:error, _invalid_json} -> {:error, :not_a_model_list}
        end

      {:ok, %{status: status}} ->
        {:error, {:status, status}}

      {:error, %{reason: reason}} ->
        {:error, {:transport, reason}}

      {:error, _other} ->
        {:error, {:transport, :unknown}}
    end
  end

  # One sentence per cause, each naming the URL that was asked — with any
  # userinfo and query stripped, because an endpoint URL is operator input and
  # may carry a credential the moduledoc promises never reaches a message.
  defp failure({:missing_credential, _backend, _source}),
    do:
      "This connection's API key is not available to the gateway, so its model list " <>
        "could not be checked. Edit the connection to enter it again."

  defp failure({{:status, status}, url}) when status in [401, 403],
    do:
      "The provider rejected the API key (#{status}). Check the key and that its account " <>
        "can list models at #{display(url)}."

  defp failure({{:status, 404}, url}),
    do: "No model list at #{display(url)} (404). Check the endpoint URL and API format."

  defp failure({{:status, 429}, url}),
    do: "#{display(url)} is rate limiting requests (429). Try discovery again shortly."

  defp failure({{:status, status}, url}) when status in 300..399,
    do:
      "#{display(url)} redirected (#{status}). Discovery does not follow redirects; " <>
        "enter the final endpoint URL."

  defp failure({{:status, status}, url}) when status in 500..599,
    do: "The provider answered with an error (#{status}) at #{display(url)}. Try again later."

  defp failure({{:status, status}, url}),
    do: "Unexpected response (#{status}) from #{display(url)}."

  defp failure({{:transport, :econnrefused}, url}) do
    hint =
      case URI.parse(url) do
        %URI{host: host} = uri when host in ["localhost", "127.0.0.1", "::1"] ->
          address =
            URI.to_string(%{
              uri
              | host: "host.docker.internal",
                authority: nil,
                path: nil,
                userinfo: nil,
                query: nil,
                fragment: nil
            })

          " In Compose, localhost is the Ixway container. For an engine on the Docker Desktop host, try #{address}. On Linux, use a reachable host address or a Compose service name."

        _other ->
          ""
      end

    "Nothing answered at #{display(url)} (connection refused). Check the host and port." <> hint
  end

  defp failure({{:transport, :timeout}, url}),
    do:
      "Timed out waiting for #{display(url)}; discovery waits at most " <>
        "#{div(@request_timeout_ms, 1_000)} s."

  defp failure({{:transport, :nxdomain}, url}),
    do: "Could not find the host in #{display(url)} (DNS lookup failed)."

  defp failure({{:transport, reason}, url}) when reason in [:ehostunreach, :enetunreach],
    do: "Could not reach #{display(url)} (host unreachable)."

  defp failure({{:transport, :closed}, url}),
    do: "#{display(url)} closed the connection before answering."

  defp failure({{:transport, {:tls_alert, _alert}}, url}),
    do: "Could not open a secure connection to #{display(url)} (TLS error)."

  defp failure({{:transport, _reason}, url}),
    do: "Could not reach #{display(url)}."

  defp failure({:too_large, url}),
    do: "The model list at #{display(url)} is larger than 1 MB, so it was not read."

  defp failure({:not_a_model_list, url}),
    do: "#{display(url)} answered, but not with a model list. Check the endpoint URL."

  defp failure(_unanticipated),
    do: "The model list could not be read. Existing configuration is unchanged."

  defp display(url) do
    case URI.parse(url) do
      %URI{host: host} = uri when is_binary(host) ->
        URI.to_string(%{uri | userinfo: nil, query: nil, fragment: nil})

      _unparseable ->
        "the endpoint"
    end
  end

  defp collect({:data, bytes}, {request, response}) do
    size = Map.get(response.private, :discovery_bytes, 0) + byte_size(bytes)

    if size > @max_body_bytes do
      {:halt, {request, Req.Response.put_private(response, :discovery_overflow, true)}}
    else
      {:cont,
       {request,
        response
        |> Req.Response.put_private(:discovery_bytes, size)
        |> Map.put(:body, [response.body || [], bytes])}}
    end
  end
end
