defmodule Ixway.Egress.BillingUsage do
  @moduledoc "Preserves ReqLLM's reported usage and cache-duration evidence across translation."

  alias ReqLLM.StreamChunk

  @doc "Tracks closing usage before ReqLLM projects accumulated usage into a final event."
  @spec track_stream(Enumerable.t(), atom()) :: Enumerable.t()
  def track_stream(stream, semantics) do
    Stream.transform(
      stream,
      fn -> :opening end,
      fn chunk, phase -> {[with_decoded_usage(chunk, semantics)], usage_phase(chunk, phase)} end,
      fn phase ->
        {[StreamChunk.meta(%{ixway_closing_usage: phase == :closing_usage})], phase}
      end,
      fn _ -> :ok end
    )
  end

  # The final ReqLLM event can re-normalize usage and omit the provider's TTL
  # rows. Keep the counters from the Converse metadata event together.
  defp with_decoded_usage(
         %StreamChunk{type: :meta, metadata: %{usage: usage} = meta} = chunk,
         :bedrock_converse
       )
       when is_map(usage) do
    # Provider events redact nested keys named input/output. Pass only the
    # decoder's token counters; normalize them after event projection.
    counters =
      usage
      |> Map.take([
        :input_tokens,
        :output_tokens,
        :cache_read_tokens,
        :cache_write_tokens,
        :cached_tokens,
        :cache_creation_tokens,
        :input_includes_cached,
        :billing_usage_complete
      ])
      |> bedrock_cache_details(meta[:provider_meta])

    %{chunk | metadata: Map.put(meta, :ixway_bedrock_usage, counters)}
  end

  defp with_decoded_usage(chunk, _), do: chunk

  defp usage_phase(%StreamChunk{type: :meta, metadata: %{usage: usage}}, phase)
       when is_map(usage) and phase != :opening do
    output =
      usage[:output_tokens] || usage[:completion_tokens] || usage[:output] ||
        usage["output_tokens"] || usage["completion_tokens"]

    if positive_count?(output), do: :closing_usage, else: :output
  end

  defp usage_phase(%StreamChunk{type: :meta}, phase), do: phase
  defp usage_phase(%StreamChunk{}, _), do: :output
  defp usage_phase(_, phase), do: phase

  @doc """
  Normalize decoded ReqLLM usage while retaining its evidence. Some pinned
  provider decoders pad absent counters before Usage.normalize/1 sees them.
  Their zeroes cannot prove complete billing usage. Keep those requests
  incomplete until upstream preserves raw field presence through decoding.
  """
  @spec prepare(map() | nil, atom(), map() | nil) :: map() | nil
  def prepare(raw, semantics, provider_meta \\ nil)
  def prepare(nil, _, _), do: nil

  def prepare(raw, :bedrock_converse, provider_meta) do
    # Older decoders report only a combined cached_tokens counter. An
    # unambiguous split must survive before normalizing aliases and defaults.
    if split_converse_cache?(raw) or (raw[:cached_tokens] || raw["cached_tokens"] || 0) == 0 do
      raw
      |> Map.put(:input_includes_cached, false)
      |> bedrock_cache_details(provider_meta)
      |> checked_usage()
    end
  end

  def prepare(raw, _, _) when is_map(raw) do
    # Compatible DeepSeek responses retain this detail beside a generic
    # cached_tokens default; the explicit cache-hit counter takes precedence.
    raw =
      case raw[:prompt_cache_hit_tokens] || raw["prompt_cache_hit_tokens"] do
        nil -> raw
        read -> Map.put(raw, :cache_read_tokens, read)
      end

    raw |> uncounted_reasoning() |> checked_usage()
  end

  # The translated twin of `Ixway.Dialect.OpenAIChat.normalize_usage/1`'s
  # rule: an OpenAI-wire total above prompt + completion is thinking the
  # endpoint left out of `completion_tokens` (Gemini's OpenAI layer). Only an
  # explicit total on an input-includes-cached shape qualifies; a derived
  # total, tool-use prompt tokens or a decoder that already adds reasoning to
  # cost (Gemini native) leave the counts as reported.
  defp uncounted_reasoning(
         %{input_tokens: input, output_tokens: output, total_tokens: total} = raw
       )
       when is_integer(input) and is_integer(output) and is_integer(total) and
              total > input + output do
    if raw[:input_includes_cached] == false or raw[:add_reasoning_to_cost] == true or
         (raw[:tool_use_input_tokens] || 0) != 0 do
      raw
    else
      gap = total - input - output
      reasoning = raw[:reasoning_tokens]
      reasoning = if is_integer(reasoning), do: max(reasoning, gap), else: gap

      # Stream usage events also carry the `:output`/`:reasoning` aliases,
      # which normalization reads first.
      raw
      |> Map.put(:output_tokens, output + gap)
      |> Map.put(:reasoning_tokens, reasoning)
      |> put_present(:output, output + gap)
      |> put_present(:reasoning, reasoning)
    end
  end

  defp uncounted_reasoning(raw), do: raw

  defp put_present(map, key, value),
    do: if(Map.has_key?(map, key), do: Map.put(map, key, value), else: map)

  defp split_converse_cache?(%{
         input_includes_cached: false,
         cache_read_tokens: _,
         cache_write_tokens: _
       }),
       do: true

  defp split_converse_cache?(%{
         input_includes_cached: false,
         cached_tokens: _,
         cache_creation_tokens: _
       }),
       do: true

  defp split_converse_cache?(_), do: false

  defp bedrock_cache_details(raw, %{cache_details: details}) when is_list(details) do
    groups =
      Enum.reduce_while(details, %{}, fn
        %{"ttl" => ttl, "inputTokens" => count}, groups
        when ttl in ["5m", "1h"] and is_integer(count) and count >= 0 ->
          {:cont, Map.update(groups, ttl, count, &(&1 + count))}

        _, _groups ->
          {:halt, :invalid}
      end)

    Map.put(raw, :cache_write_tokens_by_ttl, groups)
  end

  defp bedrock_cache_details(raw, %{cache_details: _invalid}),
    do: Map.put(raw, :billing_usage_complete, false)

  defp bedrock_cache_details(raw, _), do: raw

  defp checked_usage(raw) do
    normalized = ReqLLM.Usage.normalize(raw)
    input = normalized[:input_tokens]
    output = normalized[:output_tokens]

    if positive_count?(input) and positive_count?(output) do
      normalized
    else
      normalized
      |> Map.put(:billing_usage_complete, false)
      |> Map.put(:usage_reported, %{
        input: positive_count?(input),
        output: positive_count?(output)
      })
    end
  end

  @doc "Projects reported counts into the client response, separating uncached input from cache activity."
  @spec wire(map()) :: map() | nil
  def wire(%{usage_reported: %{input: false, output: false}}), do: nil

  def wire(usage) do
    input = reported_count(usage, :input_tokens, :input)
    output = reported_count(usage, :output_tokens, :output)
    read = usage[:cache_read_tokens] || 0
    write = usage[:cache_write_tokens] || 0

    %{
      "input_tokens" => uncached(input, read, write, usage[:input_includes_cached]),
      "output_tokens" => output,
      "cache_read_input_tokens" => read,
      "cache_creation_input_tokens" => write
    }
  end

  @doc "Carries meter completeness and provider cache durations into ledger usage."
  @spec settlement(map() | nil, map() | nil) :: map() | nil
  def settlement(%{usage_reported: reported} = raw, normalized)
      when is_map(reported) and is_map(normalized) do
    groups = raw[:cache_write_tokens_by_ttl]

    complete =
      raw[:billing_usage_complete] != false and reported[:input] == true and
        reported[:output] == true

    normalized
    |> Map.put("usage_complete", complete)
    |> Map.put("billing_usage_complete", raw[:billing_usage_complete] != false)
    |> Map.put("reasoning_tokens", raw[:reasoning_tokens])
    |> Map.put("add_reasoning_to_cost", raw[:add_reasoning_to_cost] == true)
    |> Map.put("tool_usage", raw[:tool_usage])
    |> Map.put("image_usage", raw[:image_usage])
    |> Map.put(
      "cache_storage_token_hours",
      raw[:cache_storage_token_hours] || raw["cache_storage_token_hours"]
    )
    |> Map.put("cache_write_tokens", if(is_map(groups), do: nil, else: raw[:cache_write_tokens]))
    |> Map.put("cache_write_5m_tokens", group(groups, "5m"))
    |> Map.put("cache_write_1h_tokens", group(groups, "1h"))
    |> maybe_incomplete_groups(raw, groups)
  end

  def settlement(_, normalized), do: normalized

  defp maybe_incomplete_groups(normalized, raw, groups) when is_map(groups) do
    values = Map.values(groups)

    if Map.keys(groups) -- ["5m", "1h", :"5m", :"1h"] == [] and
         Enum.all?(values, &count?/1) and Enum.sum(values) == raw[:cache_write_tokens] do
      normalized
    else
      Map.put(normalized, "usage_complete", false)
    end
  end

  defp maybe_incomplete_groups(normalized, _, _), do: normalized
  defp group(groups, "5m") when is_map(groups), do: groups["5m"] || groups[:"5m"]
  defp group(groups, "1h") when is_map(groups), do: groups["1h"] || groups[:"1h"]
  defp group(_, _), do: nil

  defp reported_count(usage, key, reported) do
    if get_in(usage, [:usage_reported, reported]) == true and count?(usage[key]), do: usage[key]
  end

  defp uncached(input, read, write, true)
       when is_integer(input) and is_integer(read) and is_integer(write) and input >= read + write,
       do: input - read - write

  defp uncached(input, _, _, false), do: input
  defp uncached(_, _, _, _), do: nil
  defp positive_count?(n), do: is_integer(n) and n > 0
  defp count?(n), do: is_integer(n) and n >= 0
end
