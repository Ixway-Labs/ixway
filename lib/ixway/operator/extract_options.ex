defmodule Ixway.Operator.ExtractOptions do
  @moduledoc """
  Render-time options for the labeling model and endpoint pickers
  (`extract.model`, `extract.base_url`; `IxwayWeb.Configure.SettingRow`).

  Like `Ixway.Operator.AskModelOptions`, these are runtime data, read from
  the gateway registry and its model catalogue (ETS and `:persistent_term`,
  no database work, no probe) on every render rather than baked into the
  settings registry. Neither function raises: a cold or empty registry
  yields no models and only the local Ollama endpoint, and the picker's
  "Other…" choice still takes any value.

  ## Models

  Every concrete model id the catalogue publishes, noted with the backends
  that serve it. A catalogue id is the id its backend sends upstream, so it
  is right for `self` (routed by this gateway) and, for `openai` and
  `anthropic`, right at the endpoint of a backend that serves it. Under a
  direct labeling backend, the models of backends speaking that backend's
  wire are listed first. Intents and aliases are not listed: only `self`
  could address them, and Other takes them.

  ## Endpoints

  Each backend's base URL in the form its labeling client expects: an
  `openai_chat` backend's base plus `/v1` (the client appends
  `/chat/completions`, the gateway `/v1/chat/completions`), an `anthropic`
  backend's base as it is (both append `/v1/messages`), and a ReqLLM-only
  OpenAI or Anthropic backend's base as ReqLLM holds it. Responses-dialect
  and Codex backends are left out, since no labeling client speaks them, and
  so is any URL carrying credentials, a query or a fragment: a picker's
  options are page text. Local Ollama (`http://localhost:11434/v1`, the boot
  default `Ixway.Observe.Extract` documents) is always offered.

  ## Steering by class

  Labeling runs on every turn and tool call, so the model it asks for decides
  most of what it costs. `steered/1` keeps a model list to what labeling
  should use, by the highest capability class declared for each
  (`Ixway.Gateway.RequestedClass`):

  1. **Recommended**: the curated `@recommended` list, in its order, for the
     models this gateway serves.
  2. Other light models.
  3. Models with no declared class, noted that their size is not known.

  Standard and frontier models are not offered ("hide, don't block"): a
  value typed through Other is still accepted, and Configure warns about it
  inline and in the review dialog. A routing profile or alias is classed by
  the highest class among its primary targets (`class_of/1`), since that is
  what it can cost.
  """

  alias Ixway.Gateway.{Backend, Fallback, ModelCatalog, Registry, RequestedClass}

  # The labeling recommendations. One small model
  # per route, in this order, each shown only when this gateway serves it,
  # matched exactly on the catalogue id's last path segment (an Ollama tag
  # with its size). Anthropic has none: Haiku is too large for labeling.
  # `{id, tag}`; the tag is shown beside "Recommended".
  @recommended [
    # local / Ollama
    {"gemma4:31b", "Most tested"},
    # OpenAI
    {"gpt-5-nano", nil},
    # Google
    {"gemini-2.5-flash-lite", nil}
  ]
  @recommended_ids Enum.map(@recommended, &elem(&1, 0))

  # Classes labeling should not use. They are left out of the pickers, never
  # refused.
  @hidden_classes [:standard, :frontier]

  @class_rank %{light: 0, standard: 1, frontier: 2, unknown: 3}

  @ollama "http://localhost:11434/v1"
  @reqllm_defaults %{anthropic: "https://api.anthropic.com", openai: "https://api.openai.com/v1"}

  @type option :: {label :: String.t(), value :: String.t(), meta :: String.t()}

  @doc """
  Model options for the labeling backend `labeling_backend` (an
  `extract.backend` value): its wire's models first, then the rest, each
  alphabetical.
  """
  @spec models(labeling_backend :: String.t() | atom() | nil) :: [option()]
  def models(labeling_backend) do
    wire = wire(labeling_backend)
    wires = Map.new(Registry.backends(), &{Backend.id(&1), endpoint_wire(&1)})

    ModelCatalog.models_by_backend()
    |> Enum.sort_by(fn {model, ids} ->
      {wire == nil or not Enum.any?(ids, &(wires[&1] == wire)), model}
    end)
    |> Enum.map(fn {model, ids} -> {model, model, Enum.join(ids, ", ")} end)
  rescue
    # A registry that is not warm yet: the picker still offers Other.
    _error -> []
  end

  @doc "Endpoint options: the configured backends' labeling bases, then local Ollama."
  @spec endpoints() :: [option()]
  def endpoints do
    listed =
      for backend <- Registry.backends(),
          {wire, url} <- [endpoint(backend)],
          shareable?(url) do
        {url, Backend.id(backend), wire}
      end
      |> Enum.group_by(&elem(&1, 0))
      |> Enum.sort()
      |> Enum.map(fn {url, rows} -> {url, url, meta(rows)} end)

    if Enum.any?(listed, &(elem(&1, 1) == @ollama)), do: listed, else: listed ++ [ollama()]
  rescue
    _error -> [ollama()]
  end

  defp ollama, do: {@ollama, @ollama, "local Ollama · openai"}

  defp meta(rows) do
    ids = rows |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.join(", ")
    wires = rows |> Enum.map(&elem(&1, 2)) |> Enum.uniq() |> Enum.join(", ")
    "#{ids} · #{wires}"
  end

  defp wire(backend) when backend in [:anthropic, "anthropic"], do: :anthropic
  defp wire(backend) when backend in [:openai, "openai"], do: :openai
  defp wire(_backend), do: nil

  defp endpoint_wire(backend) do
    case endpoint(backend) do
      {wire, _url} -> wire
      nil -> nil
    end
  end

  # `{wire, base}` for the labeling client that can reach this backend, or nil.
  defp endpoint(%{codex_account_id: id}) when is_binary(id), do: nil
  defp endpoint(%{upstream_path: path}) when is_binary(path), do: nil

  defp endpoint(%{dialect: :anthropic, base_url: url}) when is_binary(url),
    do: {:anthropic, String.trim_trailing(url, "/")}

  defp endpoint(%{dialect: :openai_chat, base_url: url} = backend) when is_binary(url),
    do: {:openai, Backend.api_base_url(backend)}

  defp endpoint(%{dialect: nil} = backend) do
    provider = Map.get(backend, :transport_provider) || Map.get(backend, :provider)

    case Map.fetch(@reqllm_defaults, provider) do
      {:ok, default} -> {provider, Map.get(backend, :base_url) || default}
      :error -> nil
    end
  end

  defp endpoint(_backend), do: nil

  defp shareable?(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host, userinfo: nil, query: nil, fragment: nil}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        true

      _uri ->
        false
    end
  end

  @doc """
  Route options for labeling through this gateway (`extract.backend` `self`):
  every routing profile, alias and model the gateway's catalogue publishes,
  steered by class (`steered/1`).
  """
  @spec routes() :: [option()]
  def routes do
    ModelCatalog.entries()
    |> Enum.map(fn entry -> {entry["id"], kind_note(entry["ixway_model_kind"])} end)
    |> steered()
  rescue
    # A registry that is not warm yet: the picker still offers Other.
    _error -> []
  end

  @doc """
  `{id, note}` pairs as picker options: the recommended models in their
  curated order, then light, then undeclared, each noted with its group.
  Standard and frontier models are left out.
  """
  @spec steered(models :: [{String.t(), String.t() | nil}]) :: [option()]
  def steered(models) do
    models
    |> Enum.map(fn {id, note} -> {id, note, class_of(id), recommendation(id)} end)
    |> Enum.reject(fn {_id, _note, class, rank} -> rank == nil and class in @hidden_classes end)
    |> Enum.sort_by(fn {id, _note, class, rank} -> {group(rank, class), rank || 0, id} end)
    |> Enum.map(fn {id, note, class, rank} ->
      {id, id,
       [group_word(rank, class), note]
       |> Enum.reject(&(&1 in [nil, ""]))
       |> Enum.join(" · ")}
    end)
  end

  defp group(rank, _class) when is_integer(rank), do: 0
  defp group(nil, :light), do: 1
  defp group(nil, _unknown), do: 2

  defp group_word(rank, _class) when is_integer(rank) do
    case Enum.at(@recommended, rank) do
      {_id, nil} -> "Recommended"
      {_id, tag} -> "Recommended · " <> tag
    end
  end

  defp group_word(nil, class), do: class_word(class)

  # The recommendation's place in `@recommended`, or nil.
  defp recommendation(id), do: Enum.find_index(@recommended_ids, &(&1 == base(id)))

  defp base(id), do: id |> String.split("/") |> List.last()

  @doc """
  The highest capability class declared for a model, or for a routing
  profile or alias the highest among its primary targets; `:unknown` when
  none is declared.
  """
  @spec class_of(route :: String.t() | nil) :: :light | :standard | :frontier | :unknown
  def class_of(route) when is_binary(route) and route != "" do
    case targets(route) do
      [] -> RequestedClass.of(route)
      targets -> targets |> Enum.map(&RequestedClass.of(&1.model)) |> highest()
    end
  rescue
    _error -> :unknown
  end

  def class_of(_route), do: :unknown

  @doc """
  The model a route is priced as: a routing profile's or alias's first
  primary target, or the model itself.
  """
  @spec priced_model(route :: String.t()) :: String.t()
  def priced_model(route) when is_binary(route) do
    case targets(route) do
      [first | _] -> first.model
      [] -> route
    end
  rescue
    _error -> route
  end

  @doc "Whether a model is on the curated labeling recommendations (`@recommended`)."
  @spec recommended?(id :: String.t()) :: boolean()
  def recommended?(id) when is_binary(id), do: base(id) in @recommended_ids

  @doc "The word a class reads as beside a model that is not recommended."
  @spec class_word(class :: atom()) :: String.t()
  def class_word(:light), do: "light"
  def class_word(:unknown), do: "size not known"
  def class_word(class), do: to_string(class)

  defp targets(route) do
    case {Registry.intent(route), Registry.model_alias(route)} do
      {{:ok, intent}, _} -> Fallback.primary_targets(intent)
      {_, {:ok, model_alias}} -> model_alias.targets
      _concrete -> []
    end
  end

  defp highest(classes) do
    declared = Enum.reject(classes, &(&1 == :unknown))
    if declared == [], do: :unknown, else: Enum.max_by(declared, &Map.fetch!(@class_rank, &1))
  end

  defp kind_note("intent"), do: "routing profile"
  defp kind_note("alias"), do: "alias"
  defp kind_note(_concrete), do: nil
end
