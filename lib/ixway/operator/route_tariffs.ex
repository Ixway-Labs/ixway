defmodule Ixway.Operator.RouteTariffs do
  @moduledoc "Guided tariff declarations and reviewed catalog proposals for exact routes."
  alias Ixway.Economics.{Catalog, Tariff, Tariffs}
  alias Ixway.Gateway.{Backend, ModelCatalog, Registry}
  alias Ixway.Routing.Intelligence.Config

  @doc "Lists exact backend and model targets available to the tariff editor."
  @spec targets() :: list()
  def targets do
    chat =
      for {model, backends} <- ModelCatalog.models_by_backend(),
          backend <- backends,
          do: %{backend: backend, model: model}

    judges =
      for {name, p} <- Config.profiles(), do: %{backend: "system_one:" <> name, model: p["model"]}

    Enum.sort_by(chat ++ judges, &Tariffs.key/1)
  end

  @doc "Builds a blank declaration with the current time as its effective date."
  @spec defaults() :: map()
  def defaults,
    do: %{
      "target" => "",
      "source" => "",
      "effective_from" => DateTime.to_iso8601(DateTime.utc_now(:second)),
      # No default: Tokens only never yields a request
      # total, so the declarer chooses what the rates cover.
      "coverage" => "",
      "service_tier" => "standard",
      "api" => "interactive",
      "threshold" => "",
      "input" => "",
      "output" => "",
      "cache_read" => "",
      "long_input" => "",
      "long_output" => "",
      "long_cache_read" => "",
      "advanced" => "",
      "mode" => "guided"
    }

  @doc "Validates the declaration and stores it for the selected route."
  @spec save(params :: map(), actor :: binary()) :: {:ok, term()} | {:error, term()}
  def save(params, actor) do
    with {:ok, target} <- target(params["target"]),
         {:ok, tariff} <- proposal(params),
         do: Tariffs.save(target, Map.delete(tariff, "revision"), actor)
  end

  @doc """
  The proposal for what the operator can see. `"mode"` decides which input
  counts: `"advanced"` reads only the document, anything else only the guided
  fields, so hidden or stale input in the other can never win.
  """
  @spec proposal(params :: map()) :: {:ok, map()} | {:error, term()}
  def proposal(%{"mode" => "advanced", "advanced" => text}) when is_binary(text) do
    with {:ok, value} <- Jason.decode(text), do: Tariff.normalize(value)
  end

  def proposal(%{"mode" => "advanced"}), do: {:error, :missing_document}

  def proposal(params) do
    with {:ok, threshold} <- threshold(params["threshold"]) do
      Tariff.normalize(Map.put(metadata(params), "components", components(params, threshold)))
    end
  end

  @doc """
  Guided field values for a document, only when the guided fields rebuild that
  exact document. Anything else (conditional rules, extra fields) is `:error`.
  """
  @spec to_guided(document :: term()) :: {:ok, map()} | :error
  def to_guided(%{"components" => [_ | _] = components} = document) do
    document = Map.drop(document, ["revision"])
    short = Enum.filter(components, &(not String.starts_with?(to_string(&1["id"]), "long_")))
    long = components -- short
    when_ = get_in(hd(components), ["when"]) || %{}

    threshold =
      case long do
        [c | _] -> get_in(c, ["when", "input_tokens_gt"])
        [] -> nil
      end

    guided =
      for c <- components, into: %{}, do: {c["id"], to_string(c["rate"])}

    params =
      defaults()
      |> Map.merge(%{
        "source" => document["source"],
        "effective_from" => document["effective_from"],
        "coverage" => document["coverage"],
        "service_tier" => when_["service_tier"] || "",
        "api" => when_["api"] || "",
        "threshold" => if(threshold, do: to_string(threshold), else: ""),
        "advanced" => ""
      })
      |> Map.merge(
        Map.take(guided, ~w(input output cache_read long_input long_output long_cache_read))
      )

    with true <- short != [],
         {:ok, rebuilt} <- proposal(params),
         true <- Map.delete(rebuilt, "revision") == document do
      {:ok, params}
    else
      _ -> :error
    end
  end

  def to_guided(_), do: :error

  @doc "One line naming the values a proposal would write."
  @spec summary(proposal :: map()) :: binary()
  def summary(%{"components" => [_ | _] = components} = tariff) do
    rates = Enum.map_join(components, ", ", &"#{&1["id"]} #{&1["rate"]}")
    "#{rates} USD/M · source #{tariff["source"]} · effective #{tariff["effective_from"]}"
  end

  def summary(tariff),
    do: "catalog document · source #{tariff["source"]} · effective #{tariff["effective_from"]}"

  @doc "Prepares a catalogue proposal for review without saving the tariff."
  @spec import_catalog(params :: map()) :: {:ok, map()} | {:error, term()}
  def import_catalog(params) do
    with {:ok, model} <- catalog_model(params["target"]),
         {:ok, metadata} <- catalog_metadata(params, model) do
      Catalog.propose(model, metadata)
    end
  end

  @doc "Read-only catalog rules for a route, available before a tariff is declared."
  @spec catalog_preview(term()) :: {:ok, map()} | {:error, atom()}
  def catalog_preview(value) do
    with {:ok, model} <- catalog_model(value) do
      document = model |> Jason.encode!() |> Jason.decode!()
      pricing = document["pricing"] || %{}
      components = pricing["components"] || []

      {:ok,
       %{
         provider: document["provider"],
         model: document["id"],
         pricing: pricing,
         components: components,
         evidence: get_in(document, ["extra", "pricing"]) || %{}
       }}
    end
  end

  defp catalog_model(value) do
    with {:ok, target} <- target(value),
         {:ok, backend} <- Registry.backend(target.backend),
         provider when not is_nil(provider) <- Backend.logical_provider(backend),
         {:ok, model} <- LLMDB.model(provider, target.model) do
      {:ok, model}
    else
      _ -> {:error, :unknown_catalog_model}
    end
  end

  defp catalog_metadata(params, model) do
    document = model |> Jason.encode!() |> Jason.decode!()
    sources = get_in(document, ["extra", "pricing", "source_urls"]) || []
    source = if params["source"] in [nil, ""], do: List.first(sources), else: params["source"]

    if source in [nil, ""],
      do: {:error, :missing_tariff_source},
      else: {:ok, Map.put(metadata(params), "source", source)}
  end

  @doc "Resolves a route key against the currently available targets."
  @spec target(value :: term()) :: {:ok, map()} | {:error, atom()}
  def target(value) do
    case Enum.find(targets(), &(Tariffs.key(&1) == value)) do
      nil -> {:error, :unknown_target}
      t -> {:ok, t}
    end
  end

  defp metadata(p),
    do: %{
      "currency" => "USD",
      "source" => p["source"],
      "effective_from" => p["effective_from"],
      "coverage" => p["coverage"]
    }

  defp threshold(v) when v in [nil, ""], do: {:ok, nil}

  defp threshold(v) do
    case Integer.parse(v) do
      {n, ""} when n > 0 -> {:ok, n}
      _ -> {:error, :invalid_threshold}
    end
  end

  defp components(p, threshold) do
    short = band(p, "", if(threshold, do: %{"input_tokens_lte" => threshold}, else: %{}))
    if threshold, do: short ++ band(p, "long_", %{"input_tokens_gt" => threshold}), else: short
  end

  defp band(p, prefix, conditions) do
    for meter <- ~w(input output cache_read), rate = p[prefix <> meter], rate not in [nil, ""] do
      %{
        "id" => prefix <> meter,
        "meter" => meter,
        "rate" => rate,
        "per" => 1_000_000,
        "charge_scope" => "full_request",
        "when" =>
          Map.merge(conditions, %{
            "api" => p["api"] || "interactive",
            "service_tier" => p["service_tier"] || "standard"
          })
      }
    end
  end
end
