defmodule Ixway.Dialect.Anthropic do
  @moduledoc """
  The Anthropic Messages dialect — first-class ingress, built
  against the first-party gateway protocol (docs/architecture.md#transport-and-dialects).

  Usage extraction implements the Anthropic SSE usage merge rule:
  last-wins across events with every field optional, `message_start` carrying
  input counts and cumulative `message_delta` carrying output. A stream must
  report output usage and finish before its counts can price the whole request.
  Opening/provisional output counts remain in raw usage, never normalized
  output totals (ADR-0109). NULLs stay NULL.
  """

  @behaviour Ixway.Dialect

  alias Ixway.Chat
  alias Ixway.Dialect.SSE

  @impl true
  def upstream_path(:chat), do: "/v1/messages"
  def upstream_path(:count_tokens), do: "/v1/messages/count_tokens"

  @impl true
  def parse_request(%{} = body) do
    case body do
      %{"model" => model, "messages" => messages} when is_binary(model) and is_list(messages) ->
        known = ~w(model max_tokens system messages tools tool_choice temperature top_p top_k
                   stop_sequences thinking metadata stream)

        {:ok,
         %Chat.Request{
           model: model,
           max_tokens: body["max_tokens"],
           system: body["system"],
           messages: messages,
           tools: body["tools"],
           tool_choice: body["tool_choice"],
           temperature: body["temperature"],
           top_p: body["top_p"],
           top_k: body["top_k"],
           stop_sequences: body["stop_sequences"],
           thinking: body["thinking"],
           metadata: body["metadata"],
           stream: body["stream"] == true,
           ext: Map.drop(body, known)
         }}

      _ ->
        {:error, :invalid_request}
    end
  end

  @error_statuses %{
    invalid_request_error: 400,
    # The body is over `gateway.max_body_bytes`; Anthropic's own wording.
    request_too_large: 413,
    authentication_error: 401,
    permission_error: 403,
    not_found_error: 404,
    # ADR-0083: ixway's own refusal, not a translated upstream one. It is
    # deliberately *not* a member of Anthropic's error union — an operator
    # running `known_only` asked for a refusal they can grep, and a bare
    # `not_found_error` would be indistinguishable from "no such model" for
    # a model that exists and is served. `Ixway.Egress.ErrorMap`'s
    # "absent beats wrong" rule is unaffected: nothing upstream maps here.
    unknown_model: 404,
    rate_limit_error: 429,
    api_error: 500,
    overloaded_error: 529
  }

  @impl true
  def error_body(kind, message, request_id) do
    status = Map.fetch!(@error_statuses, kind)

    body = %{
      "type" => "error",
      "error" => %{"type" => to_string(kind), "message" => message}
    }

    body = if request_id, do: Map.put(body, "request_id", request_id), else: body
    {status, body}
  end

  @impl true
  def extract_usage(stream?, http_status, body)

  def extract_usage(_stream, status, _body) when is_integer(status) and status >= 400,
    do: {nil, nil}

  def extract_usage(_stream, _status, nil), do: {nil, nil}
  def extract_usage(_stream, _status, ""), do: {nil, nil}

  def extract_usage(false, _status, body) do
    case Jason.decode(body) do
      {:ok, %{"usage" => usage}} when is_map(usage) -> {normalize_usage(usage), usage}
      _ -> {nil, nil}
    end
  end

  def extract_usage(_stream, status, body) do
    extract_usage_from_events(status, SSE.parse_json(body))
  end

  @impl true
  def extract_usage_from_events(http_status, events)

  def extract_usage_from_events(status, _events) when is_integer(status) and status >= 400,
    do: {nil, nil}

  def extract_usage_from_events(_status, events) do
    {merged, output_reported?, finished?} =
      Enum.reduce(events, {nil, false, false}, fn
        %{json: %{"type" => "message_start", "message" => %{"usage" => usage}}}, acc
        when is_map(usage) ->
          {previous, output?, finished?} = acc
          {merge_usage(previous, usage), output?, finished?}

        %{json: %{"type" => "message_delta", "usage" => usage}} = event, acc
        when is_map(usage) ->
          {previous, output?, finished?} = acc

          {merge_usage(previous, usage), output? or count?(usage["output_tokens"]),
           finished? or finished_event?(event)}

        event, {usage, output?, finished?} ->
          {usage, output?, finished? or finished_event?(event)}
      end)

    # A terminal delta can arrive before a client disconnects on message_stop.
    # Its final usage remains authoritative even though transport was interrupted.
    output_complete? =
      output_reported? and finished? and count?(merged && merged["output_tokens"])

    case merged do
      nil -> {nil, nil}
      usage -> {stream_usage(usage, output_complete?), usage}
    end
  end

  defp finished_event?(%{json: %{"type" => "message_stop"}}), do: true

  defp finished_event?(%{json: %{"type" => "message_delta", "delta" => delta}})
       when is_map(delta),
       do: is_binary(delta["stop_reason"])

  defp finished_event?(_event), do: false

  defp count?(count), do: is_integer(count) and count >= 0

  defp stream_usage(usage, output_complete?) do
    complete? = output_complete? and count?(usage["input_tokens"])
    normalized = Map.put(normalize_usage(usage), "usage_complete", complete?)

    if output_complete? do
      normalized
    else
      normalized
      |> Map.put("output_tokens", nil)
      |> Map.put("reasoning_tokens", nil)
    end
  end

  # Last-wins per counter; a later nil does not erase a count. Malformed
  # closing iteration evidence must not be hidden behind an earlier valid list.
  defp merge_usage(nil, usage), do: usage

  defp merge_usage(acc, usage) do
    Map.merge(acc, usage, fn
      "iterations", _old, new -> new
      _key, old, new -> if is_nil(new), do: old, else: new
    end)
  end

  @doc """
  Normalizes an Anthropic usage object. Anthropic's `input_tokens` excludes
  cached tokens (`input_includes_cached: false`), unlike OpenAI-family counts,
  so treating the two alike misprices cached input.
  """
  @spec normalize_usage(map()) :: Ixway.Pricing.usage()
  def normalize_usage(usage) do
    normalized = normalize_iteration(usage)

    case Map.fetch(usage, "iterations") do
      :error -> preserve_nested_completeness(normalized, usage)
      {:ok, _} -> billing_iterations(normalized, usage)
    end
  end

  defp preserve_nested_completeness(normalized, usage) do
    if valid_cache_creation?(usage["cache_creation"], usage) and valid_output_details?(usage),
      do: normalized,
      else: Map.put(normalized, "billing_usage_complete", false)
  end

  defp billing_iterations(normalized, %{"iterations" => iterations} = usage)
       when is_list(iterations) and length(iterations) in 1..128 do
    if valid_top_usage?(usage) and Enum.all?(iterations, &valid_iteration?/1) and
         main_usage_matches?(normalized, iterations) and cache_usage_covered?(usage, iterations) do
      Map.put(
        normalized,
        "billing_iterations",
        Enum.map(iterations, fn iteration ->
          normalize_iteration(iteration)
          |> Map.put("iteration_type", iteration["type"])
        end)
      )
    else
      Map.put(normalized, "billing_usage_complete", false)
    end
  end

  defp billing_iterations(normalized, _),
    do: Map.put(normalized, "billing_usage_complete", false)

  defp main_usage_matches?(normalized, iterations) do
    message = Enum.filter(iterations, &(&1["type"] == "message"))

    Enum.all?(~w(input_tokens output_tokens), fn key ->
      count?(normalized[key]) and normalized[key] == Enum.sum(Enum.map(message, & &1[key]))
    end)
  end

  # Whatever the provider includes in top-level cache counters, the complete
  # billed iteration list cannot contain fewer cache charges than it reports.
  # This lower bound avoids assuming whether those counters include compaction.
  defp cache_usage_covered?(usage, iterations) do
    normalized = normalize_iteration(usage)
    billed = Enum.map(iterations, &normalize_iteration/1)
    writes = ~w(cache_write_5m_tokens cache_write_1h_tokens)

    covered?(normalized, billed, ["cache_read_tokens"]) and
      covered?(normalized, billed, writes) and
      (not is_map(usage["cache_creation"]) or
         Enum.all?(writes, &covered?(normalized, billed, [&1])))
  end

  defp covered?(reported, billed, keys) do
    Enum.sum(Enum.map(keys, &(reported[&1] || 0))) <=
      Enum.sum(for iteration <- billed, key <- keys, do: iteration[key] || 0)
  end

  defp valid_iteration?(%{"type" => type} = iteration) when type in ["compaction", "message"],
    do: valid_usage?(iteration)

  defp valid_iteration?(_), do: false

  # Top-level cache counters and detail objects are nullable in Anthropic's
  # schema. Iteration counters, when present, still require nonnegative integers.
  defp valid_top_usage?(usage) do
    absent =
      for key <- ~w(cache_read_input_tokens cache_creation_input_tokens),
          is_nil(usage[key]),
          do: key

    valid_usage?(Map.drop(usage, absent))
  end

  defp valid_usage?(iteration) do
    cache = iteration["cache_creation"]

    count?(iteration["input_tokens"]) and count?(iteration["output_tokens"]) and
      Enum.all?(~w(cache_read_input_tokens cache_creation_input_tokens), fn key ->
        not Map.has_key?(iteration, key) or count?(iteration[key])
      end) and valid_cache_creation?(cache, iteration) and valid_output_details?(iteration)
  end

  defp valid_output_details?(%{"output_tokens_details" => nil}), do: true

  defp valid_output_details?(%{"output_tokens_details" => details}) when is_map(details),
    do: not Map.has_key?(details, "thinking_tokens") or count?(details["thinking_tokens"])

  defp valid_output_details?(iteration), do: not Map.has_key?(iteration, "output_tokens_details")

  defp valid_cache_creation?(nil, _iteration), do: true

  defp valid_cache_creation?(cache, iteration) when is_map(cache) do
    keys = ~w(ephemeral_5m_input_tokens ephemeral_1h_input_tokens)

    Map.keys(cache) -- keys == [] and Enum.all?(keys, &count?(cache[&1])) and
      (not Map.has_key?(iteration, "cache_creation_input_tokens") or
         iteration["cache_creation_input_tokens"] == Enum.sum(Enum.map(keys, &cache[&1])))
  end

  defp valid_cache_creation?(_, _), do: false

  defp normalize_iteration(usage) do
    cache_creation = usage_map(usage["cache_creation"])
    output_details = usage_map(usage["output_tokens_details"])

    {write_5m, write_1h} =
      case {cache_creation["ephemeral_5m_input_tokens"],
            cache_creation["ephemeral_1h_input_tokens"]} do
        {nil, nil} ->
          # Older shape: a single undifferentiated creation count → 5m tier.
          {usage["cache_creation_input_tokens"], nil}

        {five_m, one_h} ->
          {five_m, one_h}
      end

    %{
      "input_tokens" => usage["input_tokens"],
      "output_tokens" => usage["output_tokens"],
      "cache_read_tokens" => usage["cache_read_input_tokens"],
      "cache_write_5m_tokens" => write_5m,
      "cache_write_1h_tokens" => write_1h,
      "reasoning_tokens" => output_details["thinking_tokens"],
      "input_includes_cached" => false
    }
  end

  defp usage_map(%{} = value), do: value
  defp usage_map(_), do: %{}
end
