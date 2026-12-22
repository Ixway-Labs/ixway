defmodule IxwayWeb.Configure.ProvidersWizard do
  @moduledoc """
  The Add-provider wizard's choices and summaries, without its state.

  Four steps: the kind of provider, which sets the format, engine and
  credential type at once; the credential, checked against the provider's
  model list; the models to enable with a quality class each; and the prices
  the catalogue publishes for them. Nothing is written until the last step's
  Save, and the "Pending Changes" list beside the steps says what it will write.

  A kind is a preset of the connection form's fields
  (`Ixway.Operator.Connections.add_provider/2`). Anything a preset does not
  cover is edited afterwards on the provider, or added with every field at
  once from "All fields".
  """

  alias Ixway.Gateway.Backend
  alias Ixway.Operator.GatewayConfig
  alias Ixway.Pricing.{Basis, CatalogRates, Seeder, UndeclaredPrice}

  @kinds [
    %{
      id: "anthropic",
      name: "Anthropic",
      sub: "API key",
      fields: %{
        "provider" => "anthropic",
        "dialect" => "anthropic",
        "engine" => "cloud",
        "base_url" => "https://api.anthropic.com"
      },
      auth: "new_secret",
      location: "cloud"
    },
    %{
      id: "openai",
      name: "OpenAI",
      sub: "API key",
      fields: %{
        "provider" => "openai",
        "dialect" => "openai_chat",
        "engine" => "cloud",
        "base_url" => "https://api.openai.com"
      },
      auth: "new_secret",
      location: "cloud"
    },
    %{
      id: "cloudflare_workers_ai",
      name: "Cloudflare Workers AI",
      sub: "Account ID and API token",
      fields: %{
        "provider" => "cloudflare_workers_ai",
        "dialect" => "openai_chat",
        "engine" => "cloud"
      },
      auth: "new_secret",
      location: "cloud"
    },
    %{id: "chatgpt", name: "ChatGPT subscription", sub: "sign in with ChatGPT", link: :chatgpt},
    %{
      id: "openrouter",
      name: "OpenRouter",
      sub: "API key",
      fields: %{
        "provider" => "openrouter",
        "dialect" => "openai_chat",
        "engine" => "cloud",
        "base_url" => "https://openrouter.ai/api"
      },
      auth: "new_secret",
      location: "cloud"
    },
    %{
      id: "bedrock",
      name: "AWS Bedrock",
      sub: "cloud identity",
      fields: %{"provider" => "amazon_bedrock", "dialect" => "", "engine" => "bedrock"},
      auth: "provider",
      location: "cloud"
    },
    %{
      id: "vertex",
      name: "Google Vertex",
      sub: "cloud identity",
      fields: %{"provider" => "google_vertex", "dialect" => "", "engine" => "vertex"},
      auth: "provider",
      location: "cloud"
    },
    %{
      id: "ollama",
      name: "Ollama",
      sub: "local or cloud",
      fields: %{
        "provider" => "ollama",
        "dialect" => "openai_chat",
        "engine" => "ollama",
        "base_url" => "http://localhost:11434"
      },
      auth: "none",
      location: "local",
      endpoint: :required
    },
    %{
      id: "vllm",
      name: "vLLM",
      sub: "self-hosted",
      fields: %{"provider" => "vllm", "dialect" => "openai_chat", "engine" => "vllm"},
      auth: "none",
      location: "local",
      endpoint: :required
    },
    %{
      id: "compatible",
      name: "OpenAI-compatible",
      sub: "any endpoint",
      fields: %{"provider" => "", "dialect" => "openai_chat", "engine" => "cloud"},
      auth: "new_secret",
      location: "unknown",
      endpoint: :required
    },
    %{id: "topology", name: "Import from topology", sub: "advanced", link: :topology}
  ]

  # Hosted OpenAI-compatible APIs, offered from the "More providers" list
  # rather than as tiles. Each is a preset of the same connection fields:
  # the documented API base (split into server root and `api_prefix` where
  # it is not under `/v1`), OpenAI Chat format, the provider's credential
  # scheme and its conventional environment variable. Base URLs were read
  # from each provider's documentation on 2026-11-26 (the OpenAI-compatible
  # providers guide lists the sources). `transport_provider: openai` marks
  # a provider whose native ReqLLM adapter speaks another wire, so
  # translated requests use the OpenAI encoder against the same endpoint.
  @compatible [
    {"groq", "Groq", :groq, :adapter, []},
    {"deepseek", "DeepSeek", :deepseek, :adapter, api_prefix: "/"},
    {"xai", "xAI", :xai, :adapter, []},
    {"mistral", "Mistral", :mistral, :adapter, []},
    {"fireworks", "Fireworks AI", :fireworks_ai, :adapter, []},
    {"cerebras", "Cerebras", :cerebras, :adapter, []},
    {"together", "Together AI", :togetherai, :catalog, []},
    {"deepinfra", "DeepInfra", :deepinfra, :catalog, api_prefix: "/v1/openai"},
    {"huggingface", "Hugging Face", :huggingface, :catalog, []},
    {"moonshot", "Moonshot (Kimi)", :moonshotai, :adapter, []},
    {"zai", "Z.ai", :zai, :adapter, api_prefix: "/api/paas/v4"},
    {"minimax", "MiniMax", :minimax, :adapter, []},
    {"alibaba", "Alibaba Model Studio", :alibaba, :adapter, []},
    {"cohere", "Cohere (Compatibility API)", "cohere", "https://api.cohere.ai/compatibility",
     "COHERE_API_KEY", transport_provider: "openai"},
    {"sambanova", "SambaNova", :sambanova, :catalog, []},
    {"nebius", "Nebius Token Factory", :nebius, :catalog, []},
    {"novita", "Novita AI", :novita_ai, :catalog, api_prefix: "/openai/v1"},
    {"baseten", "Baseten", :baseten, :catalog, []},
    {"perplexity", "Perplexity Orchestrator", "", "https://api.perplexity.ai/orchestrator",
     "PERPLEXITY_API_KEY", []},
    {"gemini", "Google Gemini (OpenAI-compatible)", "google",
     "https://generativelanguage.googleapis.com", "GEMINI_API_KEY",
     api_prefix: "/v1beta/openai", transport_provider: "openai"},
    {"ollama_cloud", "Ollama Cloud", :ollama_cloud, :catalog, []},
    {"bedrock_openai", "AWS Bedrock (API key)", "amazon_bedrock",
     "https://bedrock-runtime.us-east-1.amazonaws.com/openai", "AWS_BEARER_TOKEN_BEDROCK",
     transport_provider: "openai",
     endpoint: :required,
     placeholder: "https://bedrock-runtime.REGION.amazonaws.com/openai"},
    {"azure_v1", "Azure OpenAI (v1 API)", "azure", "", "AZURE_API_KEY",
     transport_provider: "openai",
     endpoint: :required,
     placeholder: "https://RESOURCE.openai.azure.com/openai"}
  ]

  # Each key belongs to the plan. The starter model is editable if the provider
  # cannot list models, and a successful list only preselects that model.
  @subscriptions [
    %{
      id: "ollama-cloud",
      name: "Ollama Cloud",
      provider: "ollama_cloud",
      product: "cloud",
      url: "https://ollama.com",
      prefix: "/v1",
      model: "gemma4:31b",
      env: "OLLAMA_API_KEY",
      key: "Ollama API key",
      hint: "Use the API key from your Ollama account."
    },
    %{
      id: "zai-coding-plan",
      name: "Z.AI GLM Coding Plan",
      provider: "zai",
      product: "coding-plan",
      url: "https://api.z.ai",
      prefix: "/api/coding/paas/v4",
      model: "glm-5.4",
      env: "ZAI_CODING_PLAN_API_KEY",
      key: "Coding Plan API key",
      quota_adapter: "zai",
      hint: "Use your Coding Plan key with a supported coding tool."
    },
    %{
      id: "minimax-m-plan",
      name: "MiniMax M Plan",
      provider: "minimax",
      product: "m-plan",
      url: "https://api.minimax.io",
      prefix: "/v1",
      model: "MiniMax-M3.1-Flash",
      env: "MINIMAX_SUBSCRIPTION_KEY",
      key: "Subscription Key",
      hint:
        "Choose the Subscription Key in your MiniMax account. A standard API key bills separately."
    },
    %{
      id: "opencode-go",
      name: "OpenCode Go",
      provider: "opencode_go",
      product: "go",
      url: "https://opencode.ai",
      prefix: "/inference/go/openai/v1",
      model: "glm-5.3",
      env: "OPENCODE_GO_API_KEY",
      key: "Go workspace API key",
      hint: "Use a key from your Go workspace. Extra Usage can spend workspace credits."
    }
  ]

  defp subscription_kind(plan) do
    %{
      id: plan.id,
      name: plan.name,
      sub: plan.key,
      hint: plan.hint,
      location: "cloud",
      auth: "new_secret",
      fields: %{
        "provider" => plan.provider,
        "dialect" => "openai_chat",
        "engine" => "cloud",
        "base_url" => plan.url,
        "api_prefix" => plan.prefix,
        "transport_provider" => "openai",
        "credential_env" => plan.env,
        "models" => plan.model,
        "subscription_policy" => %{
          "adapter" => Map.get(plan, :quota_adapter, "push"),
          "quota" => if(plan[:quota_adapter], do: "required", else: "optional"),
          "subscription_type" => plan.product,
          "model_selection" => "selected"
        }
      }
    }
  end

  defp preset({id, name, provider, source, opts}) do
    case preset_endpoint(provider, source) do
      {base, env} when is_binary(base) and is_binary(env) ->
        preset({id, name, Atom.to_string(provider), server_root(base, opts), env, opts})

      _unavailable ->
        nil
    end
  end

  defp preset({id, name, provider, base_url, env, opts}) do
    fields =
      %{
        "provider" => provider,
        "dialect" => "openai_chat",
        "engine" => "cloud",
        "base_url" => base_url,
        "api_prefix" => Keyword.get(opts, :api_prefix, ""),
        "transport_provider" => Keyword.get(opts, :transport_provider, ""),
        "credential_env" => env
      }

    %{
      id: id,
      name: name,
      sub: "API key",
      fields: fields,
      auth: "new_secret",
      location: "cloud",
      more: true
    }
    |> Map.merge(Map.new(Keyword.take(opts, [:endpoint, :placeholder])))
  end

  defp preset_endpoint(provider, :adapter) do
    with {:ok, module} <- ReqLLM.provider(provider),
         do: {module.default_base_url(), module.default_env_key()}
  end

  defp preset_endpoint(provider, :catalog) do
    with {:ok, catalog} <- LLMDB.provider(provider),
         [env | _] <- catalog.env do
      {catalog.base_url || get_in(catalog.runtime || %{}, [:base_url]), env}
    end
  end

  defp server_root(base, opts) do
    prefix = Keyword.get(opts, :api_prefix, "/v1")
    if prefix == "/", do: base, else: String.replace_suffix(base, prefix, "")
  end

  @steps [
    {1, "Provider"},
    {2, "Credential"},
    {3, "Models"},
    {4, "Prices"}
  ]

  @doc "The provider kinds of step 1, in board order."
  @spec kinds() :: [map()]
  def kinds, do: @kinds

  @doc """
  The hosted OpenAI-compatible presets behind "More providers", by name.
  Cloud providers only; a local engine is one of the tiles.
  """
  @spec more_kinds(tab :: String.t()) :: [map()]
  def more_kinds("cloud"),
    do:
      @compatible
      |> Enum.map(&preset/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.sort_by(&String.downcase(&1.name))

  def more_kinds(_tab), do: []

  @doc "Provider presets relevant to this subpage, including the shared custom editor."
  @spec kinds(tab :: String.t()) :: [map()]
  def kinds("local"),
    do: Enum.filter(@kinds, &(&1[:location] in ["local", "unknown"] or &1[:link] == :topology))

  def kinds("subscriptions"),
    do:
      Enum.filter(@kinds, &(&1[:link] == :chatgpt)) ++
        Enum.map(@subscriptions, &subscription_kind/1)

  def kinds("cloud"),
    do: Enum.reject(@kinds, &(&1[:location] == "local" or &1[:link] == :chatgpt))

  @doc "One kind by id."
  @spec kind(id :: String.t() | nil) :: map() | nil
  def kind(id) do
    Enum.find(@kinds, &(&1.id == id)) ||
      Enum.find_value(@subscriptions, fn plan -> if plan.id == id, do: subscription_kind(plan) end) ||
      Enum.find_value(@compatible, fn spec -> if elem(spec, 0) == id, do: preset(spec) end)
  end

  @doc false
  @spec kind(id :: String.t() | nil, tab :: String.t()) :: map() | nil
  def kind(id, tab) do
    Enum.find(kinds(tab), &(&1.id == id)) ||
      if(tab == "cloud", do: Enum.find(more_kinds(tab), &(&1.id == id)))
  end

  @doc false
  @spec title(tab :: String.t()) :: String.t()
  def title("cloud"), do: "Add a Cloud Provider"
  def title("local"), do: "Add a Local Provider"
  def title("subscriptions"), do: "Add a Subscription"

  @doc "The four steps as `{number, title}`."
  @spec steps() :: [{pos_integer(), String.t()}]
  def steps, do: @steps

  @doc false
  @spec steps(tab :: String.t()) :: [{pos_integer(), String.t()}]
  def steps("subscriptions"),
    do: [{1, "Subscription"}, {2, "Credential"}, {3, "Models"}, {4, "Review"}]

  def steps(_tab), do: steps()

  @doc "A fresh wizard."
  @spec new() :: map()
  def new,
    do: %{step: 1, kind: nil, params: %{}, check: nil, models: [], prices: nil, error: nil}

  @doc """
  The connection fields a kind starts from. The id is suggested from the kind
  and stays editable.
  """
  @spec start(kind :: map(), taken :: [String.t()], tab :: String.t() | nil) :: map()
  def start(kind, taken, tab \\ nil) do
    Map.merge(kind.fields, %{
      "id" => free_id(kind.id, taken),
      "auth" => kind.auth,
      "auth_scheme" => "recommended",
      "location" => if(tab == "local", do: "local", else: kind.location),
      "credential_name" => "",
      "models" => Map.get(kind.fields, "models", ""),
      "follow_catalogue" => "true"
    })
  end

  @doc "Whether this connection can enumerate its hosted generation models."
  @spec can_follow?(params :: map()) :: boolean()
  def can_follow?(params), do: Backend.hosted_catalogue?(catalogue_backend(params))

  @doc false
  @spec following?(params :: map()) :: boolean()
  def following?(params), do: params["follow_catalogue"] == "true" and can_follow?(params)

  @doc false
  @spec catalogue_models(params :: map()) :: [String.t()]
  def catalogue_models(params), do: Backend.provider_catalogue(catalogue_backend(params))

  defp catalogue_backend(params) do
    %Backend{
      id: params["id"],
      base_url: params["base_url"],
      provider: known_atom(params["provider"]),
      subscription: params["subscription_policy"],
      dialect: known_atom(params["dialect"]),
      location: known_atom(params["location"]),
      transport_provider: known_atom(params["transport_provider"])
    }
  end

  defp known_atom(value) when value in [nil, ""], do: nil

  defp known_atom(value) do
    String.to_existing_atom(value)
  rescue
    ArgumentError -> nil
  end

  defp free_id(base, taken) do
    Enum.find(Stream.map(Stream.iterate(1, &(&1 + 1)), &suffix(base, &1)), &(&1 not in taken))
  end

  defp suffix(base, 1), do: base
  defp suffix(base, n), do: "#{base}-#{n}"

  @doc """
  The fields of step 2 a person may set. The kind's own format, engine and
  provider are not among them: a different kind is a different choice.
  """
  @spec editable_fields() :: [String.t()]
  def editable_fields,
    do:
      ~w(id label account_id base_url auth auth_scheme credential_name secret credential_env models follow_catalogue)

  @doc """
  A backend that discovery can ask, built from the checked object and the
  credential as typed. The credential stays in this struct only; it is never
  stored by discovery or rendered.
  """
  @spec probe_backend(config :: map(), credential :: String.t() | nil) :: Backend.t()
  def probe_backend(config, credential) do
    backend = config |> GatewayConfig.runtime_backend!() |> Backend.from_config!()

    case {backend.auth, credential} do
      {{kind, {:secret, _name}}, value} when is_binary(value) and value != "" ->
        %{backend | auth: {kind, value}}

      _ ->
        backend
    end
  end

  @doc """
  The discovered models as wizard rows: the newest first as the provider
  listed them, each enabled unless the catalogue marks it an older snapshot,
  with a class suggested from published benchmarks when one exists.
  """
  @spec model_rows(discovered :: [map()], suggestions :: %{String.t() => String.t()}) :: [map()]
  def model_rows(discovered, suggestions) do
    for model <- discovered do
      older? = older_snapshot?(model.id)

      %{
        id: model.id,
        enabled: not older?,
        class: Map.get(suggestions, model.id, ""),
        suggested: Map.get(suggestions, model.id),
        note: if(older?, do: "older snapshot")
      }
    end
  end

  @doc """
  The model rows the picker shows, with their index in `models`: all of them
  once the person asked to see all, otherwise every row but the older
  snapshots.
  """
  @spec shown_models(wizard :: map()) :: [{map(), non_neg_integer()}]
  def shown_models(wizard) do
    indexed = Enum.with_index(wizard.models)
    if wizard[:all_models], do: indexed, else: Enum.reject(indexed, fn {m, _} -> m.note end)
  end

  @doc """
  The picker's bulk selection. `:enable` turns on the rows it shows, so an
  older snapshot is enabled only once it is shown; `:disable` clears the
  whole selection, hidden rows included. Each row keeps its quality class.
  """
  @spec bulk_select(wizard :: map(), action :: :enable | :disable) :: [map()]
  def bulk_select(wizard, :disable), do: Enum.map(wizard.models, &%{&1 | enabled: false})

  def bulk_select(wizard, :enable) do
    shown = MapSet.new(shown_models(wizard), fn {_m, index} -> index end)

    wizard.models
    |> Enum.with_index()
    |> Enum.map(fn {m, index} ->
      if index in shown, do: %{m | enabled: true}, else: m
    end)
  end

  # A dated snapshot id (`…-20250219`) when the provider also lists its
  # undated alias is the older of the two.
  defp older_snapshot?(id), do: Regex.match?(~r/-20\d{6}$/, id)

  @doc """
  What Save will write, one line each: the provider, the models, the prices
  and what it leaves alone.
  """
  @spec will_write(params :: map(), models :: [map()], prices :: map() | nil, kind :: map()) ::
          [{:add | :note, String.t()}]
  def will_write(params, models, prices, kind) do
    enabled = Enum.count(models, & &1.enabled)
    off = length(models) - enabled

    [
      {:add, "Provider #{params["id"]} · #{format_label(params)} · #{location_label(kind)}"},
      {:add, credential_line(params)},
      if(following?(params),
        do: {:add, "Follow the provider catalogue as models change"},
        else: models_line(enabled, off, params)
      ),
      prices_line(prices),
      banded_line(prices),
      {:note, "No routing profile changes: new models join a profile only when you add them"}
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp format_label(%{"dialect" => "anthropic"}), do: "Anthropic format"
  defp format_label(%{"dialect" => "openai_chat"}), do: "OpenAI format"
  defp format_label(_params), do: "provider-native format"

  defp location_label(%{location: "local"}), do: "self-hosted"
  defp location_label(%{location: "cloud"}), do: "cloud"
  defp location_label(_kind), do: "location unknown"

  defp credential_line(%{"auth" => "new_secret"} = params),
    do: "#{credential_name(params)}, encrypted in the vault"

  defp credential_line(%{"auth" => "secret", "secret" => name}),
    do: "Uses the saved credential #{name}"

  defp credential_line(%{"auth" => "env", "credential_env" => name}),
    do: "Reads the key from #{name} on every node"

  defp credential_line(%{"auth" => "provider"}), do: "Uses the server's own provider sign-in"
  defp credential_line(_params), do: "No credential"

  defp credential_name(%{"credential_name" => name}) when name not in [nil, ""],
    do: "Credential " <> name

  defp credential_name(_params), do: "A new provider credential"

  defp models_line(0, 0, %{"models" => typed}) when typed not in [nil, ""],
    do: {:add, "Models #{typed}"}

  defp models_line(0, 0, _params), do: {:note, "Models are chosen after the connection check"}
  defp models_line(enabled, 0, _params), do: {:add, "#{enabled} enabled #{noun(enabled)}"}

  defp models_line(enabled, off, _params),
    do: {:add, "#{enabled} enabled #{noun(enabled)}, #{off} left off"}

  defp noun(1), do: "model"
  defp noun(_), do: "models"

  defp prices_line(%{local: true, policy: policy}),
    do:
      {:note,
       "Local tokens without a declared rate: " <> UndeclaredPrice.describe(:local, policy)}

  defp prices_line(nil), do: nil
  defp prices_line(%{refused: reason}), do: {:note, "No prices: #{reason}"}

  defp prices_line(%{priced: [], banded: [_ | _]}), do: nil

  defp prices_line(%{priced: []}),
    do: {:note, "No catalogue prices for these models: they stay unpriced"}

  defp prices_line(%{priced: priced}),
    do: {:add, "Prices for #{length(priced)} #{noun(length(priced))} from the catalogue"}

  defp banded_line(%{banded: [_ | _] = banded}),
    do:
      {:note,
       "Length-banded prices for #{length(banded)} #{noun(length(banded))} are shown, not loaded: unpriced until you add a route tariff"}

  defp banded_line(_prices), do: nil

  @doc """
  The catalogue's flat rates for the chosen models, read the way the pricing
  seed reads them (`Ixway.Pricing.Seeder.model_rows/1`), without writing.
  A model the seed refuses stays unpriced, with the seed's reason. Returns
  the seed's `{backend, model}` pairs for Save.
  """
  @spec prices(params :: map(), models :: [String.t()]) :: map()
  def prices(%{"location" => "local", "id" => backend} = params, models) do
    if Basis.local_tokens?(%{location: :local}) do
      now = DateTime.utc_now()

      policy = UndeclaredPrice.policy(:local)
      rows = Enum.map(models, &local_price(&1, now, backend, policy))

      %{
        local: true,
        policy: policy,
        priced: for({:priced, row} <- rows, do: row),
        unpriced: for({:unpriced, row} <- rows, do: row),
        pairs: []
      }
    else
      prices(params["provider"], backend, models)
    end
  end

  def prices(params, models), do: prices(params["provider"], params["id"], models)

  # A declared rate, or what the local pricing policy fills in; the policy
  # can leave a model unpriced (ADR-0300).
  defp local_price(id, now, backend, policy) do
    with {:ok, input} <- UndeclaredPrice.local_rate(id, "input", now, backend, policy),
         {:ok, output} <- UndeclaredPrice.local_rate(id, "output", now, backend, policy) do
      {:priced, %{id: id, input: input.usd_per_million, output: output.usd_per_million}}
    else
      :unpriced -> {:unpriced, %{id: id, reason: unpriced_reason(policy)}}
    end
  end

  defp unpriced_reason(:api_equivalent), do: "no API catalogue rate"
  defp unpriced_reason(_policy), do: "no local token rate declared"

  @doc "Groups selected models by catalogue pricing and prepares rates for the target backend."
  @spec prices(provider :: String.t() | nil, backend :: String.t(), models :: [String.t()]) ::
          map()
  def prices(provider, backend, models) do
    rows = Enum.map(models, &price_row(provider, &1))

    priced = for {:priced, id, model, rates} <- rows, do: {id, model, rates}

    %{
      priced:
        for(
          {id, _model, rates} <- priced,
          do: %{id: id, input: rate(rates, "input"), output: rate(rates, "output")}
        ),
      banded: for({:banded, row} <- rows, do: row),
      unpriced: for({:unpriced, id, reason} <- rows, do: %{id: id, reason: reason}),
      pairs: for({_id, model, _rates} <- priced, do: {backend, model})
    }
  end

  # A banded model is shown, never loaded: it has no pair for Save, so the
  # seeder never sees it and settlement keeps its total unknown until a route
  # tariff prices it.
  defp price_row(provider, id) do
    with {:ok, model} <- catalogue_model(provider, id),
         {:ok, _standard} <- CatalogRates.standard(model) do
      {:priced, id, model, Seeder.model_rows(model)}
    else
      :error ->
        {:unpriced, id, "not in the catalogue"}

      {:error, :conditional_rates} = refused ->
        banded_row(provider, id, refused)

      {:error, reason} ->
        {:unpriced, id, refusal(reason)}
    end
  end

  defp banded_row(provider, id, {:error, reason}) do
    {:ok, model} = catalogue_model(provider, id)

    case CatalogRates.bands(model) do
      {:ok, %{threshold: threshold, bands: bands}} ->
        {:banded,
         %{
           id: id,
           threshold: threshold,
           bands: Enum.map(bands, &band_row(&1, threshold))
         }}

      {:error, _} ->
        {:unpriced, id, refusal(reason)}
    end
  end

  defp band_row(band, threshold) do
    %{
      label: band_label(band.bound, threshold),
      input: band.rates["input"],
      output: band.rates["output"],
      cache_read: band.rates["cache_read"],
      cache_write: band.rates["cache_write"] || band.rates["cache_write_5m"]
    }
  end

  defp band_label(:lte, threshold), do: "≤ #{tokens(threshold)}"
  defp band_label(:gt, threshold), do: "> #{tokens(threshold)}"

  defp tokens(n), do: IxwayWeb.Metric.delimit(n)

  @doc """
  Each model's price as the Prices step shows it, by model ID, for the model
  picker: `{:priced, row}`, `{:banded, row}` or `{:unpriced, row}`. A local
  provider's rows are tagged `:local`; the rest are catalogue references.
  """
  @spec price_index(prices :: map() | nil) :: %{String.t() => {atom(), map()}}
  def price_index(nil), do: %{}

  def price_index(prices) do
    [
      for(row <- prices.priced, do: {row.id, {:priced, row}}),
      for(row <- Map.get(prices, :banded, []), do: {row.id, {:banded, row}}),
      for(row <- prices.unpriced, do: {row.id, {:unpriced, row}})
    ]
    |> Enum.concat()
    |> Map.new()
  end

  defp refusal(:unsupported_component),
    do: "the catalogue lists a charge the price table cannot hold"

  defp refusal(:missing_rates), do: "the catalogue publishes no token prices"
  defp refusal(_reason), do: "the catalogue's prices are conditional or in another form"

  defp catalogue_model(provider, id) when provider not in [nil, ""] do
    case LLMDB.model({String.to_existing_atom(provider), id}) do
      {:ok, model} -> {:ok, model}
      _absent -> :error
    end
  rescue
    ArgumentError -> :error
  end

  defp catalogue_model(_provider, _id), do: :error

  defp rate(rates, usage) do
    Enum.find_value(rates, fn row -> row.usage_type == usage && row.usd_per_million end)
  end
end
