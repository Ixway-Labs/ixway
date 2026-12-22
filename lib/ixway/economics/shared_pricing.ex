defmodule Ixway.Economics.SharedPricing do
  @moduledoc """
  Version-pinned adapter to ReqLLM's conditional billing calculator.

  Reviewed tariff documents carry the complete upstream component graph and
  operator-confirmed billing context. Evaluation never fetches a newer catalog,
  derives a billing period from the clock, or substitutes requested processing
  for confirmed billing facts. ReqLLM's internal calculator is isolated here;
  changing its pin requires the compatibility tests and a pricing-version bump.

  Upstream rounds each component to six decimal places. Those rounded amounts
  become Decimal ledger lines; Ixway does not re-evaluate the modifier graph.
  This adapter supplies estimates and settlement, never a guaranteed bound.
  """
  @component_fields ~w(id kind unit rate per meter charge_scope mode source notes applies_when excludes_when multiplier derives_from applies_to tool size_class)
  @context_fields ~w(api service_tier regional_processing inference_geo region base_url cache_type cache_ttl pricing_period context_tier billing_product plan_generation account_type request_body)
  @meters ~w(input_tokens output_tokens cache_read_tokens cache_write_tokens cache_write_5m_tokens cache_write_1h_tokens reasoning_tokens)

  @doc "Identifies the paired ReqLLM evaluator and LLMDB pricing vocabulary used for replay."
  @spec version() :: String.t()
  def version,
    do:
      "req_llm-1.31.0+git.a02fe3e1e99bae3875a90dd73ad3428a1f5b134b/" <>
        "llmdb-2026.11.6+git.836b069f46839270b179386aa515dfcd196f67b1"

  @doc "Checks the supported USD pricing graph, bounded metadata and request context."
  @spec valid?(map()) :: boolean()
  def valid?(tariff) do
    pricing = tariff["upstream_pricing"]
    context = tariff["pricing_context"] || %{}

    valid_pricing?(pricing) and valid_context?(context) and
      bounded_json?(tariff["pricing_metadata"] || %{}) and
      not Map.has_key?(tariff, "components") and not Map.has_key?(tariff, "bounds")
  end

  defp valid_pricing?(pricing) when is_map(pricing),
    do:
      pricing["currency"] == "USD" and
        Map.keys(pricing) -- ~w(currency components merge excluded_cost_components) == [] and
        valid_components?(pricing["components"])

  defp valid_pricing?(_), do: false

  defp valid_components?(cs) when is_list(cs) and length(cs) in 1..128 do
    Enum.all?(cs, fn c ->
      is_map(c) and Map.keys(c) -- @component_fields == [] and
        c["charge_scope"] in [nil, "full_request"] and
        Enum.all?(~w(applies_when excludes_when), &conditions?(c[&1])) and
        (not token_threshold?(c) or c["charge_scope"] == "full_request")
    end) and LLMDB.Pricing.validate_components(cs) == :ok
  end

  defp valid_components?(_), do: false

  defp token_threshold?(c),
    do: Enum.any?(~w(applies_when excludes_when), &is_map(get_in(c, [&1, "input_tokens"])))

  defp conditions?(nil), do: true

  defp conditions?(conditions) when is_map(conditions) do
    Enum.all?(conditions, fn
      {"input_tokens", bounds} when is_map(bounds) ->
        map_size(bounds) > 0 and Map.keys(bounds) -- ~w(gt gte lt lte) == [] and
          Enum.all?(Map.values(bounds), &count?/1)

      {key, value} when key in @context_fields ->
        is_binary(value) or is_boolean(value) or is_map(value)

      _ ->
        false
    end)
  end

  defp conditions?(_), do: false

  defp valid_context?(context) when is_map(context),
    do:
      Map.keys(context) -- @context_fields == [] and bounded_json?(context) and
        context["service_tier"] != "auto"

  defp valid_context?(_), do: false

  defp bounded_json?(value) when is_map(value) do
    case Jason.encode(value) do
      {:ok, encoded} -> byte_size(encoded) <= 32_768
      _ -> false
    end
  end

  defp bounded_json?(_), do: false

  @doc "Evaluates reported meters with the pinned upstream graph and records the pricing version."
  @spec cost(map(), map() | nil, map(), String.t()) :: map()
  def cost(tariff, usage, terms, pricing_version)

  # Conditional request-level fees and context tiers cannot be applied to the
  # top-level message alone or blindly multiplied by the sampling count.
  def cost(tariff, %{"billing_iterations" => _}, _terms, pricing_version),
    do: unknown(tariff, pricing_version, "sampling_iteration_tariff_unqualified")

  def cost(tariff, usage, terms, pricing_version) do
    context = tariff["pricing_context"] || %{}

    with :ok <- context_matches_route(context, terms),
         {:ok, normalized} <- usage(usage),
         {:ok, %{currency: "USD"} = result} <- calculate(tariff, normalized, context) do
      complete = tariff["coverage"] == "request" and Map.get(terms, "request_coverage", true)

      lines =
        result.line_items |> Enum.filter(&(&1.kind == :tokens)) |> Enum.map(&line(&1, tariff))

      total = Enum.reduce(result.line_items, Decimal.new(0), &Decimal.add(&2, decimal(&1.cost)))

      %{
        cost_usd: if(complete, do: total),
        provenance: if(complete, do: "tariff"),
        unpriced: not complete,
        line_items: lines,
        row_ids: [],
        basis: "conditional_tariff",
        breakdown:
          details(tariff, pricing_version)
          |> Map.put("evaluated_cost_usd", Decimal.to_string(total, :normal))
          |> Map.put("charges", charges(result.line_items))
          |> Map.put("pricing_context", context)
          |> Map.put("reason", if(complete, do: nil, else: "request_coverage_unknown"))
      }
    else
      {:error, reason} -> unknown(tariff, pricing_version, reason)
      _ -> unknown(tariff, pricing_version, "billing_context_or_usage_unknown")
    end
  end

  defp context_matches_route(%{"api" => "batch"}, %{"api" => "interactive"}),
    do: {:error, "billing_context_conflicts_with_route"}

  defp context_matches_route(_, _), do: :ok

  # No inference, registry lookup, legacy cost overlay or catalog reload here.
  # Billing is currently an upstream internal module; this is its only call site.
  defp calculate(tariff, usage, context) do
    model = %LLMDB.Model{
      id: "ixway-reviewed-tariff",
      provider: :ixway,
      pricing: tariff["upstream_pricing"]
    }

    ReqLLM.Billing.calculate(usage, model, context)
  rescue
    # Reviewed JSON is still operator input. Invalid upstream numeric ranges
    # or unsupported graph shapes must not crash quote or settlement workers.
    _ in [ArithmeticError, ArgumentError, FunctionClauseError, KeyError, BadMapError] ->
      {:error, "unsupported_pricing_calculation"}
  end

  defp usage(%{"usage_complete" => true, "input_includes_cached" => includes} = u)
       when is_boolean(includes) do
    with true <- count?(u["input_tokens"]) and count?(u["output_tokens"]),
         true <- Enum.all?(@meters, &(is_nil(u[&1]) or count?(u[&1]))),
         true <- u["billing_usage_complete"] != false,
         {:ok, writes, groups} <- writes(u) do
      {:ok,
       %{
         input_tokens: u["input_tokens"],
         output_tokens: u["output_tokens"],
         input_includes_cached: includes,
         cache_read_tokens: u["cache_read_tokens"] || 0,
         cache_write_tokens: writes,
         cache_write_tokens_by_ttl: groups,
         reasoning_tokens: u["reasoning_tokens"] || 0,
         add_reasoning_to_cost: u["add_reasoning_to_cost"] == true,
         image_usage: u["image_usage"] || %{},
         billing_usage_complete: true,
         cache_storage_token_hours: u["cache_storage_token_hours"],
         tool_usage: u["tool_usage"] || %{}
       }}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, "incomplete_usage"}
    end
  end

  defp usage(_), do: {:error, "incomplete_usage"}

  defp writes(u) do
    generic = u["cache_write_tokens"] || 0
    groups = %{"5m" => u["cache_write_5m_tokens"] || 0, "1h" => u["cache_write_1h_tokens"] || 0}
    grouped = Enum.sum(Map.values(groups))

    if generic > 0 and grouped > 0,
      do: {:error, "mixed_cache_write_allocation_unknown"},
      else: {:ok, generic + grouped, if(grouped > 0, do: groups)}
  end

  defp count?(n), do: is_integer(n) and n >= 0

  defp line(item, tariff) do
    %{
      usage_type: meter(item, tariff),
      tokens: item.quantity,
      usd: decimal(item.cost),
      usd_per_million:
        Decimal.div(Decimal.mult(decimal(item.rate), 1_000_000), decimal(item.per)),
      provenance: "tariff",
      row_id: nil,
      component_id: item.component
    }
  end

  defp charges(items) do
    Enum.map(items, fn item ->
      %{
        "component_id" => item.component,
        "kind" => to_string(item.kind),
        "quantity" => item.quantity,
        "rate" => Decimal.to_string(decimal(item.rate), :normal),
        "per" => item.per,
        "amount" => Decimal.to_string(decimal(item.cost), :normal)
      }
    end)
  end

  defp meter(%{component: "token." <> id} = item, tariff) do
    component = Enum.find(tariff["upstream_pricing"]["components"], &(&1["id"] == item.component))
    meter = id |> String.split(".") |> hd()

    case {meter, get_in(component, ["applies_when", "cache_ttl"])} do
      {"cache_write", ttl} when ttl in ["5m", "1h"] -> "cache_write_" <> ttl
      {"cache", _} -> "cache_read"
      _ -> meter
    end
  end

  defp meter(item, _), do: to_string(item.kind)
  defp decimal(n) when is_integer(n), do: Decimal.new(n)
  defp decimal(n) when is_float(n), do: Decimal.from_float(n)

  defp details(tariff, pricing_version),
    do: %{
      "tariff_revision" => tariff["revision"],
      "pricing_version" => pricing_version,
      "evaluator" => version(),
      "rounding" => "component_usd_6_decimal_places",
      "currency" => "USD",
      "coverage" => tariff["coverage"]
    }

  defp unknown(tariff, pricing_version, reason),
    do: %{
      cost_usd: nil,
      provenance: nil,
      unpriced: true,
      line_items: [],
      row_ids: [],
      basis: "conditional_tariff",
      breakdown: Map.put(details(tariff, pricing_version), "reason", reason)
    }
end
