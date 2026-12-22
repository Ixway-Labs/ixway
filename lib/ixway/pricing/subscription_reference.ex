defmodule Ixway.Pricing.SubscriptionReference do
  @moduledoc """
  Read-side API reference prices for subscription usage.

  A subscription catalog can publish zero allowance rates. For the API
  equivalent, managed Codex selects OpenAI's API catalog and Z.AI Coding Plan
  selects Z.AI's ordinary API catalog. Other explicitly configured
  subscription connections use their declared logical provider. The packaged
  LLMDB model is priced through the strict flat adapter or the pinned
  conditional calculator. Managed Codex compares against standard, nonregional
  OpenAI Responses API pricing; it does not claim that this is the subscription's
  billed tier. An Anthropic subscription connection compares against a
  standard, global Messages API request in the same way (ADR-0276). A group
  of requests has no single request size, so it is priced from summed usage
  only when the catalogue's choice of rates does not depend on size.
  Neither the serving subscription's zero rate nor an unrelated
  reseller's similarly named model can price the comparison. This never
  supplies a gateway tariff or modifies the price table.
  """

  alias Ixway.Gateway.{PassthroughBasis, Registry}
  alias Ixway.Pricing
  alias Ixway.Pricing.CatalogRates

  @context_fields ~w(api service_tier regional_processing inference_geo region base_url cache_type cache_ttl pricing_period context_tier billing_product plan_generation account_type request_body)a

  @doc "Estimates the API equivalent of subscription usage with the backend's pricing context."
  @spec price(String.t(), String.t(), Pricing.usage()) :: map()
  def price(backend_id, model, usage), do: price(backend_id, model, usage, nil)

  @doc "Computes a catalog comparison using the supplied request context, preserving unknown rates."
  @spec price(String.t(), String.t(), Pricing.usage(), map() | nil) :: map()
  def price(backend_id, model, usage, context) do
    case reference(backend_id, model) do
      {:ok, provider, rates, source} ->
        rates
        |> comparison(usage, context_for(backend_id, context), source)
        |> Map.put(:reference_provider, Atom.to_string(provider))
        |> Map.put(:reference_source, source)
        |> then(&Map.put_new(&1, :reference_error, if(&1.unpriced, do: :missing_api_rate)))

      {:error, reason} ->
        %{
          cost_usd: nil,
          unpriced: true,
          line_items: [],
          row_ids: [],
          reference_provider: nil,
          reference_source: nil,
          reference_error: reason
        }
    end
  end

  @doc "Resolves a paid API catalog reference for a subscription backend and model."
  @spec reference(String.t(), String.t()) ::
          {:ok, atom(), map() | {:conditional, LLMDB.Model.t()}, String.t()}
          | {:error, atom()}
  def reference(backend_id, model) do
    with {:ok, backend} <- Registry.backend(backend_id),
         provider when is_atom(provider) and not is_nil(provider) <- api_provider(backend),
         {:ok, catalog_model} <- LLMDB.model(provider, model),
         {:ok, pricing} <- reference_pricing(catalog_model),
         true <- paid?(pricing) do
      {:ok, provider, pricing, source(provider, model, pricing)}
    else
      nil -> {:error, :no_api_reference_provider}
      :error -> {:error, :unknown_subscription_backend}
      false -> {:error, :zero_api_catalog_rates}
      {:error, :not_found} -> {:error, :no_api_catalog_model}
      {:error, reason} -> {:error, reason}
    end
  end

  defp reference_pricing(model) do
    case CatalogRates.token_rates(model) do
      {:ok, rates} -> {:ok, rates}
      {:error, _} -> conditional_pricing(model)
    end
  end

  defp conditional_pricing(%LLMDB.Model{pricing: pricing} = model) when is_map(pricing) do
    components = field(pricing, :components)

    cond do
      field(pricing, :currency) != "USD" ->
        {:error, :unsupported_currency}

      field(pricing, :excluded_cost_components) not in [nil, []] ->
        {:error, :excluded_cost_components}

      not is_list(components) or components == [] ->
        {:error, :unsupported_pricing_metadata}

      Enum.any?(components, &unsupported_component?/1) ->
        {:error, :unsupported_component}

      LLMDB.Pricing.validate_components(components) != :ok ->
        {:error, :unsupported_pricing_metadata}

      true ->
        tokens = Enum.reject(components, &(field(&1, :kind) in ["tool", "storage"]))
        {:ok, {:conditional, %{model | pricing: Map.put(pricing, :components, tokens)}}}
    end
  end

  defp conditional_pricing(_), do: {:error, :unsupported_pricing_metadata}

  defp unsupported_component?(component) do
    kind = field(component, :kind)

    kind not in ["token", "other", "tool", "storage"] or
      (kind == "other" and
         (not is_number(field(component, :multiplier)) or
            not is_list(field(component, :applies_to))))
  end

  defp paid?({:conditional, model}) do
    model.pricing
    |> field(:components)
    |> Enum.any?(fn component ->
      field(component, :kind) == "token" and is_number(field(component, :rate)) and
        field(component, :rate) > 0
    end)
  end

  defp paid?(rates), do: Enum.any?(rates, fn {_tier, rate} -> Decimal.gt?(rate, 0) end)

  defp comparison(rates, usage, _context, source) when is_map(rates),
    do: Pricing.reference_cost(usage, rates, source)

  defp comparison({:conditional, _model}, _usage, nil, _source),
    do: unknown(:request_pricing_context_unknown)

  # Summed usage spans several requests, so no request size is offered to the
  # selection: a catalogue whose rates depend on size refuses, and one whose
  # rates do not prices the sum exactly as it would each request.
  defp comparison({:conditional, model}, usage, {:group, context}, source) do
    case conditional_usage(usage) do
      {:ok, normalized} ->
        if resolves?(model, context, normalized),
          do: conditional_cost(model, normalized, context, source),
          else: unknown(:request_pricing_context_unknown)

      _ ->
        unknown(:pricing_context_unknown)
    end
  end

  defp comparison({:conditional, model}, usage, context, source) do
    with {:ok, normalized} <- conditional_usage(usage),
         # The atom keys are ReqLLM's billing options, not usage counters;
         # total_input/1 reads the string-keyed usage only.
         prompt when is_integer(prompt) <-
           Pricing.total_input(Map.reject(normalized, fn {key, _} -> is_atom(key) end)),
         true <- resolves?(model, Map.put(context, :input_tokens, prompt), normalized) do
      conditional_cost(model, normalized, context, source)
    else
      _ -> unknown(:pricing_context_unknown)
    end
  end

  # A cache-write rate can depend on the write's lifetime. Selection must
  # resolve for every lifetime this usage wrote at; with no writes, for
  # either, since neither is charged.
  defp resolves?(model, context, normalized) do
    normalized
    |> cache_ttls()
    |> Enum.all?(fn ttl ->
      selection = if ttl, do: Map.put_new(context, :cache_ttl, ttl), else: context
      match?({:ok, _}, LLMDB.Pricing.select_components(model, selection))
    end)
  end

  defp cache_ttls(%{"cache_write_tokens" => 0}), do: ["5m", "1h"]

  defp cache_ttls(%{cache_write_tokens_by_ttl: groups}) when is_map(groups),
    do: for({ttl, tokens} <- groups, tokens > 0, do: ttl)

  defp cache_ttls(_untyped_writes), do: [nil]

  defp conditional_cost(model, normalized, context, source) do
    case ReqLLM.Billing.calculate(normalized, model, context) do
      {:ok, %{currency: "USD", line_items: items}} -> priced(items, source)
      _ -> unknown(:pricing_context_unknown)
    end
  end

  defp priced(items, source) do
    lines = Enum.filter(items, &(&1.kind == :tokens))
    total = Enum.reduce(lines, Decimal.new(0), &Decimal.add(&2, money(&1.cost)))

    %{
      cost_usd: total,
      unpriced: false,
      line_items: Enum.map(lines, &line(&1, source)),
      row_ids: []
    }
  end

  defp unknown(reason),
    do: %{
      cost_usd: nil,
      unpriced: true,
      line_items: [],
      row_ids: [],
      reference_error: reason
    }

  defp conditional_usage(%{"billing_iterations" => _}), do: {:error, :incomplete_usage}

  defp conditional_usage(%{"input_tokens" => input, "output_tokens" => output} = usage)
       when is_integer(input) and input >= 0 and is_integer(output) and output >= 0 do
    with :ok <- complete_usage?(usage),
         {:ok, read, writes, groups} <- cache_usage(usage) do
      {:ok,
       %{
         "input_tokens" => input,
         "output_tokens" => output,
         "input_includes_cached" => usage["input_includes_cached"],
         "cache_read_tokens" => read,
         "cache_write_tokens" => writes,
         :cache_write_tokens_by_ttl => groups,
         :billing_usage_complete => true
       }}
    end
  end

  defp conditional_usage(_), do: {:error, :incomplete_usage}

  defp complete_usage?(usage) do
    if usage["usage_complete"] != false and usage["billing_usage_complete"] != false and
         is_boolean(usage["input_includes_cached"]),
       do: :ok,
       else: {:error, :incomplete_usage}
  end

  defp cache_usage(usage) do
    read = usage["cache_read_tokens"] || 0
    write = usage["cache_write_tokens"] || 0
    five = usage["cache_write_5m_tokens"] || 0
    hour = usage["cache_write_1h_tokens"] || 0

    if valid_counts?([read, write, five, hour]) and
         (write == 0 or five + hour == 0) do
      groups = if five + hour > 0, do: %{"5m" => five, "1h" => hour}
      {:ok, read, write + five + hour, groups}
    else
      {:error, :incomplete_usage}
    end
  end

  defp valid_counts?(counts), do: Enum.all?(counts, &(is_integer(&1) and &1 >= 0))

  # A request's own context overrides the backend's standard request. With no
  # request (a group), only a backend with a standard request can be priced.
  defp context_for(backend_id, context) do
    standard =
      case Registry.backend(backend_id) do
        {:ok, backend} -> standard_request(backend)
        _ -> nil
      end

    case {context, standard} do
      {nil, nil} -> nil
      {nil, standard} -> {:group, standard}
      {context, nil} -> normalize_context(context)
      {context, standard} -> Map.merge(standard, normalize_context(context))
    end
  end

  # The API request each subscription is compared against (ADR-0133, ADR-0276).
  defp standard_request(%{codex_account_id: id}) when is_binary(id), do: codex_request()
  defp standard_request(%{provider: :openai_codex}), do: codex_request()

  defp standard_request(%{provider: :anthropic, subscription: subscription})
       when is_map(subscription),
       do: %{api: "messages", inference_geo: "global"}

  defp standard_request(_), do: nil

  defp codex_request,
    do: %{api: "responses", service_tier: "default", regional_processing: false}

  defp normalize_context(context) do
    Enum.reduce(context, %{}, fn {key, value}, acc ->
      case context_key(key) do
        nil -> acc
        known -> Map.put(acc, known, value)
      end
    end)
  end

  defp context_key(key) when is_atom(key), do: if(key in @context_fields, do: key)

  defp context_key(key) when is_binary(key),
    do: Enum.find(@context_fields, &(to_string(&1) == key))

  defp context_key(_), do: nil

  defp line(item, source) do
    rate = money(item.rate)

    %{
      usage_type: line_meter(item.component),
      tokens: item.quantity,
      usd: money(item.cost),
      usd_per_million: Decimal.div(Decimal.mult(rate, 1_000_000), money(item.per)),
      provenance: "catalog",
      row_id: "#{source}:#{item.component}"
    }
  end

  defp money(value) when is_integer(value), do: Decimal.new(value)
  defp money(value) when is_float(value), do: Decimal.from_float(value)

  defp line_meter("token." <> meter), do: meter |> String.split(".") |> hd()
  defp line_meter(meter), do: meter

  defp field(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp field(_, _), do: nil

  @doc """
  The provider whose API catalogue prices a subscription backend's API
  equivalent, or nil when none does: a subscription connection with no
  provider has no reference catalogue, and its estimates stay unpriced.
  """
  @spec api_provider(backend :: map()) :: atom() | nil
  def api_provider(%{codex_account_id: id}) when is_binary(id), do: :openai
  def api_provider(%{provider: :openai_codex}), do: :openai
  def api_provider(%{provider: :zhipuai_coding_plan}), do: :zhipuai

  def api_provider(%{provider: provider, subscription: subscription})
      when is_atom(provider) and not is_nil(provider) and is_map(subscription),
      do: provider

  def api_provider(backend), do: PassthroughBasis.reference_provider(backend)

  defp source(provider, model, rates) do
    digest =
      :crypto.hash(:sha256, :erlang.term_to_binary({provider, model, rates}))
      |> Base.encode16(case: :lower)

    "llm_db #{Application.spec(:llm_db, :vsn) || "unknown"} #{provider}/#{model} #{digest}"
  end

  @doc "A concise explanation for a missing API-equivalent figure."
  @spec error_label(reason :: term()) :: String.t()
  def error_label(:incomplete_usage), do: "Incomplete usage"
  def error_label(:unknown_subscription_backend), do: "Backend unavailable"
  def error_label(:no_api_reference_provider), do: "No API reference provider"
  def error_label(:no_api_catalog_model), do: "No API catalog model"
  def error_label(:missing_api_rate), do: "Missing API token rate"
  def error_label(:zero_api_catalog_rates), do: "No paid API rate in catalog"
  def error_label(:pricing_context_unknown), do: "API pricing context unknown"
  def error_label(:request_pricing_context_unknown), do: "Request pricing context unavailable"
  def error_label(_), do: "API catalog token price unsupported"
end
