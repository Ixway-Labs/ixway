defmodule Ixway.Pricing.BilledMode do
  @moduledoc """
  The billed mode and fee usage of one settled request, read from facts
  settlement already holds (ADR-0277 decisions 2 to 5).

  A catalogue price row describes the *standard* request: the interactive API,
  global inference, the standard service tier, normal speed. Its modifiers for
  other modes are set aside when it is seeded (`CatalogRates.standard/1`), so
  settlement must know whether a request met that standard before it calls a
  price-table total a total. This module answers that, and counts the
  per-call fees the provider reported, so the `web_search` meter can price
  them.

  Sources, a returned fact beating a requested one:

    1. `egress_path` gives `api`: `:native_batch` is the batch API (its own
       basis prices it), everything else the interactive API.
    2. The provider's returned usage: Anthropic reports `inference_geo`,
       `service_tier`, `speed` and `server_tool_use.web_search_requests`; the
       translated path stores ReqLLM's `tool_usage`. `"not_available"` reads
       as not asserted.
    3. The captured request body: the same parameters when the client set
       them, and the hosted tools it declared, which say which fees the
       request *could* have incurred.
    4. The response, only for an Anthropic request that declared web search
       but reported no count: a complete response with no `web_search`
       `server_tool_use` block made no search.
    5. Otherwise the API's documented default: global inference, the standard
       tier, standard speed.

  Pure, and called only from `Ixway.Observe.Settlement` — never on the
  request path. Nothing here captures or stores anything new.
  """

  alias Ixway.Dialect.Responses
  alias Ixway.Observe.Envelope
  alias Ixway.Pricing.UndeclaredPrice

  @standard_tiers ~w(standard default auto standard_only)

  @type t :: %{
          api: String.t(),
          inference_geo: String.t(),
          service_tier: String.t(),
          speed: String.t(),
          fees: %{String.t() => non_neg_integer()},
          unmetered: [String.t()]
        }

  @doc """
  Reads the request's billed mode. `response_events` is settlement's parsed
  SSE list for a streamed response, or `nil`.
  """
  @spec read(
          envelope :: Envelope.t(),
          usage_json :: map() | nil,
          request :: map() | nil,
          response_events :: list() | nil
        ) :: t()
  def read(%Envelope{} = envelope, usage_json, request, response_events) do
    usage_json = if is_map(usage_json), do: usage_json, else: %{}
    request = if is_map(request), do: request, else: %{}

    declared = declared_fees(envelope.ingress_dialect, request)
    counted = counted_fees(envelope, usage_json)

    counted =
      envelope
      |> zero_counts(usage_json, declared, counted, response_events)
      |> Map.merge(counted)

    unmetered =
      declared
      |> Enum.reject(&Map.has_key?(counted, &1))
      |> Kernel.++(always_unmetered(envelope.ingress_dialect, request))
      |> Enum.uniq()
      |> Enum.sort()

    %{
      api: if(envelope.egress_path == :native_batch, do: "batch", else: "interactive"),
      inference_geo: fact(usage_json, request, "inference_geo", "global"),
      service_tier: fact(usage_json, request, "service_tier", "standard"),
      speed: fact(usage_json, request, "speed", "standard"),
      fees: counted,
      unmetered: unmetered
    }
  end

  @doc """
  Why the price table's standard rows cannot total this request, or `nil`
  when the request met the standard they describe. The batch API is not a
  reason: its own basis applies the batch multiplier.
  """
  @spec nonstandard_reason(mode :: t()) :: String.t() | nil
  def nonstandard_reason(%{inference_geo: geo}) when geo != "global",
    do: "inference_geo_#{slug(geo)}_unpriced"

  def nonstandard_reason(%{service_tier: tier}) when tier not in @standard_tiers,
    do: "service_tier_#{slug(tier)}_unpriced"

  def nonstandard_reason(%{speed: speed}) when speed != "standard",
    do: "speed_#{slug(speed)}_unpriced"

  def nonstandard_reason(_mode), do: nil

  @doc """
  The usage the price table prices: the stored usage plus the reported web
  search count on the `web_search` meter, when that fee is priced.
  """
  @spec priced_usage(usage :: map() | nil, mode :: t(), priced_fees :: [String.t()]) ::
          map() | nil
  def priced_usage(usage, %{fees: fees}, priced_fees) when is_map(usage) do
    case fees do
      %{"web_search" => count} when count > 0 ->
        if "web_search" in priced_fees,
          do: Map.put(usage, "web_search_requests", count),
          else: usage

      _ ->
        usage
    end
  end

  def priced_usage(usage, _mode, _priced_fees), do: usage

  @doc """
  The amount a settled row adds to its key's budget window: its total, or for
  a `catalog_partial` row the priced floor. Reads either a
  costing (`basis`, `breakdown`) or a ledger row (`cost_basis`,
  `cost_breakdown`). An `estimated_api_equivalent` total counts (ADR-0300).
  """
  @spec budget_usd(map()) :: Decimal.t() | nil
  # An estimate the subscription or local pricing policy supplied counts
  # unless `UndeclaredPrice.counts_toward_budget?/1` says otherwise (ADR-0300).
  def budget_usd(%{cost_usd: %Decimal{} = usd} = row) do
    if UndeclaredPrice.counts_toward_budget?(Map.get(row, :basis) || Map.get(row, :cost_basis)),
      do: usd
  end

  def budget_usd(row) do
    basis = Map.get(row, :basis) || Map.get(row, :cost_basis)
    breakdown = Map.get(row, :breakdown) || Map.get(row, :cost_breakdown) || %{}

    with "catalog_partial" <- basis,
         floor when is_binary(floor) <- breakdown["priced_usd"],
         {%Decimal{} = floor, ""} <- Decimal.parse(floor) do
      floor
    else
      _ -> nil
    end
  end

  ## Facts

  # A returned fact beats a requested one; "not_available" asserts nothing.
  defp fact(usage_json, request, key, default) do
    [usage_json[key], request[key]]
    |> Enum.find(&(is_binary(&1) and &1 not in ["", "not_available"]))
    |> Kernel.||(default)
  end

  ## Fees the request declared

  defp declared_fees(:anthropic, request), do: hosted(request["tools"])

  defp declared_fees(:responses, request) do
    hosted(Responses.block_sections(request)["tools"] ++ List.wrap(request["tools"]))
  end

  # OpenRouter turns search on with its `openrouter:web_search` server tool or
  # the deprecated `web` plugin. Its search price depends on the engine and
  # the result count, so its reported count is not priced: the fee stays
  # unmetered and the request records a floor.
  defp declared_fees(:openai_chat, request) do
    Enum.uniq(hosted(request["tools"]) ++ web_plugin(request["plugins"]))
  end

  defp declared_fees(_dialect, _request), do: []

  defp hosted(tools) when is_list(tools) do
    for %{"type" => type} when is_binary(type) <- tools,
        type not in ~w(function custom),
        uniq: true,
        do: type |> String.replace_prefix("openrouter:", "") |> undated()
  end

  defp hosted(_tools), do: []

  defp web_plugin(plugins) when is_list(plugins) do
    if Enum.any?(plugins, &match?(%{"id" => "web"}, &1)), do: ["web_search"], else: []
  end

  defp web_plugin(_plugins), do: []

  # `web_search_20250305`, `web_search_preview_2025_03_11` → the tool's name.
  defp undated(type), do: Regex.replace(~r/(_\d{8}|_\d{4}_\d{2}_\d{2})$/, type, "")

  # Chat Completions reports no search count anywhere.
  defp always_unmetered(:openai_chat, %{"web_search_options" => options})
       when not is_nil(options),
       do: ["web_search"]

  defp always_unmetered(_dialect, _request), do: []

  ## Fees the provider counted

  defp counted_fees(%Envelope{} = envelope, usage_json) do
    Map.merge(tool_usage(envelope, usage_json), server_tool_use(usage_json))
  end

  # Anthropic's own usage: `server_tool_use.web_search_requests` and siblings.
  defp server_tool_use(%{"server_tool_use" => %{} = used}) do
    for {"" <> key, count} <- used,
        String.ends_with?(key, "_requests"),
        is_integer(count) and count >= 0,
        into: %{},
        do: {String.replace_suffix(key, "_requests", ""), count}
  end

  defp server_tool_use(_usage_json), do: %{}

  # ReqLLM's `tool_usage` on the translated path.
  defp tool_usage(%Envelope{egress_path: :req_llm}, usage_json) do
    case get(usage_json, :tool_usage) do
      %{} = tools ->
        for {name, entry} <- tools,
            count = get(entry, :count),
            is_integer(count) and count >= 0,
            into: %{},
            do: {to_string(name), count}

      _ ->
        %{}
    end
  end

  defp tool_usage(_envelope, _usage_json), do: %{}

  # Declared fees a response proves were never used. ReqLLM's decoders add a
  # tool to a unary response's `tool_usage` only when its count is positive,
  # so there an absent declared tool made no call; a streamed response's
  # absence proves nothing. An Anthropic passthrough response that finished
  # with no `web_search` block made no search.
  defp zero_counts(
         %Envelope{egress_path: :req_llm, stream: false},
         usage_json,
         declared,
         counted,
         _events
       ) do
    if is_map(get(usage_json, :tool_usage)),
      do: for(name <- declared, not Map.has_key?(counted, name), into: %{}, do: {name, 0}),
      else: %{}
  end

  defp zero_counts(
         %Envelope{ingress_dialect: :anthropic, egress_path: path} = envelope,
         _usage_json,
         declared,
         counted,
         events
       )
       when path != :req_llm do
    if "web_search" in declared and not Map.has_key?(counted, "web_search") and
         no_search_blocks?(envelope, events),
       do: %{"web_search" => 0},
       else: %{}
  end

  defp zero_counts(_envelope, _usage_json, _declared, _counted, _events), do: %{}

  # Only a response that finished can prove a search did not happen.
  defp no_search_blocks?(%Envelope{status: :ok, interrupted: interrupted} = envelope, events)
       when interrupted != true do
    case response_content(envelope, events) do
      {:ok, blocks} -> not Enum.any?(blocks, &search_block?/1)
      :unknown -> false
    end
  end

  defp no_search_blocks?(_envelope, _events), do: false

  defp response_content(_envelope, events) when is_list(events) do
    if Enum.any?(events, &match?(%{json: %{"type" => "message_stop"}}, &1)) do
      {:ok,
       for(
         %{json: %{"type" => "content_block_start", "content_block" => block}} <- events,
         do: block
       )}
    else
      :unknown
    end
  end

  defp response_content(%Envelope{stream: false, response_body: body}, nil)
       when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"content" => content, "stop_reason" => stop}}
      when is_list(content) and is_binary(stop) ->
        {:ok, content}

      _ ->
        :unknown
    end
  end

  defp response_content(_envelope, _events), do: :unknown

  defp search_block?(%{"type" => "server_tool_use", "name" => "web_search"}), do: true
  defp search_block?(_block), do: false

  defp get(map, key) when is_map(map), do: Map.get(map, key) || Map.get(map, to_string(key))
  defp get(_map, _key), do: nil

  defp slug(value), do: value |> to_string() |> String.replace(~r/[^a-z0-9]+/i, "_")
end
