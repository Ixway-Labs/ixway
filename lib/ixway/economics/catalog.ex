defmodule Ixway.Economics.Catalog do
  @moduledoc """
  Reviewed LLMDB proposals for the supported conditional tariff vocabulary.

  Simple documents retain Ixway's decimal evaluator and bound support. Richer
  USD documents retain their upstream graph for the version-pinned ReqLLM
  evaluator. Operator source, effective dates, coverage and confirmed billing
  context are required; importing does not activate a tariff.
  """
  alias Ixway.Economics.Tariff
  alias Ixway.Routing.Intelligence.Config

  @fields ~w(id kind unit rate per meter charge_scope mode applies_when excludes_when multiplier derives_from applies_to source notes)
  @meters ~w(input_tokens output_tokens cache_read_tokens cache_write_tokens cache_write_5m_tokens cache_write_1h_tokens)

  @doc "Builds a reviewable tariff from catalog pricing and operator evidence without activating it."
  @spec propose(model :: map(), metadata :: map()) :: {:ok, map()} | {:error, term()}
  def propose(model, metadata) do
    case native_proposal(model, metadata) do
      {:ok, _} = result -> result
      {:error, _} = error -> shared_proposal(model, metadata, error)
    end
  end

  defp native_proposal(model, metadata) do
    pricing = json_map(Map.get(model, :pricing) || Map.get(model, "pricing"))

    with :ok <- currency(pricing),
         :ok <- document_fields(pricing),
         :ok <- evidence_fields(model),
         {:ok, converted} <- components(pricing["components"]),
         {:ok, tariff} <-
           Tariff.normalize(
             Map.merge(metadata, %{
               "currency" => "USD",
               "components" => converted,
               "catalog" => provenance(model, pricing)
             })
           ) do
      {:ok, Map.delete(tariff, "revision")}
    end
  end

  defp shared_proposal(model, metadata, original_error) do
    pricing = json_map(Map.get(model, :pricing) || Map.get(model, "pricing"))
    extra = json_map(Map.get(model, :extra) || Map.get(model, "extra")) || %{}

    if is_map(pricing) and is_list(pricing["components"]) do
      document =
        Map.merge(metadata, %{
          "evaluator" => "req_llm",
          "currency" => pricing["currency"],
          "upstream_pricing" => pricing,
          "pricing_context" => %{},
          "pricing_metadata" => extra["pricing"] || %{},
          "catalog" => provenance(model, pricing)
        })

      case Tariff.normalize(document) do
        {:ok, tariff} -> {:ok, Map.delete(tariff, "revision")}
        _ -> original_error
      end
    else
      original_error
    end
  end

  @doc "Operator-facing explanation; no unknown charge is silently dropped."
  @spec explain(reason :: term()) :: String.t()
  def explain({:component, id, reason}),
    do: "Catalog component #{id || "(unnamed)"}: #{explain(reason)}"

  def explain(:unsupported_currency), do: "Only explicit USD prices can be imported."
  def explain(:unknown_catalog_model), do: "Select a route with a catalog model."

  def explain(:missing_tariff_source),
    do:
      "This catalog has no source reference. Enter a published price list or contract reference first."

  def explain(:missing_components), do: "The catalog has no complete component document."

  def explain(:unsupported_pricing_metadata),
    do: "The pricing document contains unsupported rules."

  def explain(:unsupported_modifier),
    do: "This derived rate or modifier graph is unsupported by the pinned evaluator."

  def explain(:unsupported_component), do: "This charge or component field is not supported."

  def explain(:unsupported_conditions),
    do: "These conditions cannot be represented without losing pricing rules."

  def explain(:missing_charge_scope),
    do: "The catalog does not establish whole-request or marginal charging."

  def explain(:incomplete_component),
    do: "An explicit token meter, rate and denominator are required."

  def explain(_), do: "Check the source, effective dates, coverage and complete price metadata."

  defp currency(%{"currency" => "USD"}), do: :ok
  defp currency(_), do: {:error, :unsupported_currency}

  defp document_fields(p) do
    if Map.keys(p) -- ~w(currency components merge excluded_cost_components) == [],
      do: :ok,
      else: {:error, :unsupported_pricing_metadata}
  end

  defp evidence_fields(model) do
    extra = json_map(Map.get(model, :extra) || Map.get(model, "extra")) || %{}

    validate_evidence(extra)
  end

  defp validate_evidence(%{"pricing" => nil}), do: :ok

  defp validate_evidence(%{"pricing" => p}) when is_map(p) do
    if Map.keys(p) -- ~w(source_urls sources_checked_at) == [],
      do: :ok,
      else: {:error, :unsupported_pricing_metadata}
  end

  defp validate_evidence(%{"pricing" => _}), do: {:error, :unsupported_pricing_metadata}
  defp validate_evidence(p) when is_map(p), do: :ok
  defp validate_evidence(_), do: {:error, :unsupported_pricing_metadata}

  defp components(cs) when is_list(cs) and length(cs) in 2..64 do
    Enum.reduce_while(cs, {:ok, []}, fn c, {:ok, acc} ->
      case component(c) do
        {:ok, converted} -> {:cont, {:ok, [converted | acc]}}
        {:error, reason} -> {:halt, {:error, {:component, if(is_map(c), do: c["id"]), reason}}}
      end
    end)
    |> case do
      {:ok, cs} -> {:ok, Enum.reverse(cs)}
      error -> error
    end
  end

  defp components(_), do: {:error, :missing_components}

  defp component(c) when is_map(c) do
    with :ok <- supported(c),
         {:ok, conditions} <- conditions(c) do
      {:ok,
       %{
         "id" => c["id"],
         "meter" => String.replace_suffix(c["meter"], "_tokens", ""),
         "rate" => to_string(c["rate"]),
         "per" => c["per"],
         "charge_scope" => c["charge_scope"],
         "when" => conditions
       }}
    end
  end

  defp component(_), do: {:error, :unsupported_component}

  defp supported(c) do
    cond do
      modified?(c) ->
        {:error, :unsupported_modifier}

      not token_component?(c) ->
        {:error, :unsupported_component}

      c["meter"] not in @meters or not is_number(c["rate"]) or not is_integer(c["per"]) ->
        {:error, :incomplete_component}

      c["charge_scope"] not in ~w(full_request marginal) ->
        {:error, :missing_charge_scope}

      true ->
        :ok
    end
  end

  defp modified?(c),
    do: c["multiplier"] != nil or c["derives_from"] != nil or c["applies_to"] not in [nil, []]

  defp token_component?(c),
    do: Map.keys(c) -- @fields == [] and c["kind"] == "token" and c["unit"] == "token"

  defp conditions(c) do
    with true <- marginal_bounds?(c),
         {:ok, positive} <- flatten(c["applies_when"] || %{}),
         {:ok, negative} <- exclude(c["excludes_when"] || %{}),
         true <- Map.keys(positive) -- Map.keys(negative) == Map.keys(positive) do
      {:ok, Map.merge(positive, negative)}
    else
      _ -> {:error, :unsupported_conditions}
    end
  end

  defp marginal_bounds?(%{"charge_scope" => "marginal"} = c) do
    Enum.all?(~w(applies_when excludes_when), fn key ->
      case c[key] do
        nil -> true
        %{"input_tokens" => b} when is_map(b) -> Map.keys(b) -- ~w(gt lte) == []
        b when is_map(b) -> not Map.has_key?(b, "input_tokens")
        _ -> false
      end
    end)
  end

  defp marginal_bounds?(_), do: true

  defp flatten(map) when is_map(map) do
    Enum.reduce_while(map, {:ok, %{}}, fn
      {"input_tokens", bounds}, {:ok, acc} when is_map(bounds) ->
        case bounds(bounds) do
          {:ok, converted} -> {:cont, {:ok, Map.merge(acc, converted)}}
          _ -> {:halt, :error}
        end

      {key, value}, {:ok, acc}
      when key in ~w(api service_tier inference_geo) and is_binary(value) ->
        key = if key == "inference_geo", do: "region", else: key
        {:cont, {:ok, Map.put(acc, key, value)}}

      _, _ ->
        {:halt, :error}
    end)
  end

  defp flatten(_), do: :error

  # Integer token counts let >= N / < N become > N-1 / <= N-1 exactly.
  # A marginal boundary has different allocation semantics, so its source must
  # already use the evaluator's gt/lte vocabulary (checked below).
  defp bounds(b) do
    if valid_bounds?(b) do
      low = Enum.max([Map.get(b, "gt", -1), Map.get(b, "gte", 0) - 1])
      highs = Enum.reject([b["lte"], if(b["lt"], do: b["lt"] - 1)], &is_nil/1)
      high = if highs != [], do: Enum.min(highs)
      result = if low >= 0, do: %{"input_tokens_gt" => low}, else: %{}
      {:ok, if(high, do: Map.put(result, "input_tokens_lte", high), else: result)}
    else
      :error
    end
  end

  defp valid_bounds?(b),
    do:
      map_size(b) > 0 and Map.keys(b) -- ~w(gt gte lt lte) == [] and
        Enum.all?(b, fn {_, n} -> is_integer(n) and n >= 0 end) and b["lt"] != 0

  defp exclude(map) when map == %{}, do: {:ok, %{}}

  defp exclude(%{"input_tokens" => b} = m)
       when map_size(m) == 1 and is_map(b) and map_size(b) == 1 do
    case Enum.at(Map.to_list(b), 0) do
      {"gt", n} -> bounds(%{"lte" => n})
      {"gte", n} -> bounds(%{"lt" => n})
      {"lt", n} -> bounds(%{"gte" => n})
      {"lte", n} -> bounds(%{"gt" => n})
      _ -> :error
    end
  end

  defp exclude(_), do: :error

  defp provenance(model, pricing) do
    extra = json_map(Map.get(model, :extra) || Map.get(model, "extra")) || %{}
    evidence = extra["pricing"] || %{}

    %{
      "adapter_version" => "2",
      "document_revision" => Config.fingerprint(%{"pricing" => pricing, "evidence" => evidence}),
      "provider" =>
        to_string(Map.get(model, :provider) || Map.get(model, "provider") || "unknown"),
      "model" => Map.get(model, :id) || Map.get(model, "id") || "unknown",
      "sources_checked_at" => evidence["sources_checked_at"],
      "source_urls" => evidence["source_urls"] || [],
      "components" => Enum.map(pricing["components"], &Map.take(&1, ~w(id source notes mode)))
    }
  end

  defp json_map(nil), do: nil
  defp json_map(map), do: map |> Jason.encode!() |> Jason.decode!()
end
