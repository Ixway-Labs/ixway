defmodule Ixway.Dialect.OpenAIChat do
  @moduledoc """
  OpenAI Chat Completions dialect — the second ingress dialect.
  Live end to end: the plug routes `/chat/completions` (and the `/v1` forms),
  errors go out in the OpenAI envelope, and the reverse egress path serves
  OpenAI clients from Anthropic backends behind `StreamEncoder.for_dialect/1`.

  OpenAI's `prompt_tokens` *includes* cached tokens
  (`input_includes_cached: true`) — the opposite of Anthropic.
  """

  @behaviour Ixway.Dialect

  alias Ixway.Chat
  alias Ixway.Chat.Canonical
  alias Ixway.Dialect.SSE

  @impl true
  def upstream_path(:chat), do: "/v1/chat/completions"
  def upstream_path(:count_tokens), do: "/v1/chat/completions"
  # Legacy text completions: passthrough-only — the
  # body is a pre-templated prompt, so cross-dialect translation would
  # re-template it; the plug refuses those candidates rather than let
  # this path near ReqLLM. Usage extraction is shared: completions
  # responses carry the same top-level `usage` object.
  def upstream_path(:completions), do: "/v1/completions"

  @impl true
  def parse_request(%{} = body) do
    case body do
      %{"model" => model, "messages" => messages} when is_binary(model) and is_list(messages) ->
        {system, chat_messages} = hoist_system(messages)

        known = ~w(model messages max_tokens max_completion_tokens temperature top_p stop
                   stream tools tool_choice metadata)

        {:ok,
         %Chat.Request{
           model: model,
           max_tokens: body["max_completion_tokens"] || body["max_tokens"],
           system: system,
           messages: Canonical.messages(chat_messages),
           tools: Canonical.tools(body["tools"]),
           tool_choice: normalize_tool_choice(body["tool_choice"]),
           temperature: body["temperature"],
           top_p: body["top_p"],
           stop_sequences: List.wrap(body["stop"]),
           metadata: body["metadata"],
           stream: body["stream"] == true,
           ext: Map.drop(body, known)
         }}

      _ ->
        {:error, :invalid_request}
    end
  end

  # ADR-0112 normalized tool definitions *up* to Anthropic's shape here, and
  # ADR-0113 moved the rewrite itself into `Ixway.Chat.Canonical` — messages
  # needed the same treatment (an assistant `tool_calls` sibling and a
  # `role: "tool"` answer are the Anthropic vocabulary's `tool_use` and
  # `tool_result`), and the observation plane reads the raw body rather than
  # this struct, so the projection could not stay private to a dialect.
  #
  # Anthropic's vocabulary is the canonical one: its `any` is OpenAI's
  # `required`, and it names a specific tool flat rather than wrapping it.
  # Anything else — `allowed_tools`, a hosted tool — resolves to nil and is
  # not forwarded, which leaves the backend on its own default rather than
  # sending it a directive from a dialect it does not speak.
  defp normalize_tool_choice("auto"), do: %{"type" => "auto"}
  defp normalize_tool_choice("required"), do: %{"type" => "any"}
  defp normalize_tool_choice("none"), do: %{"type" => "none"}

  defp normalize_tool_choice(%{"type" => "function", "function" => %{"name" => name}})
       when is_binary(name),
       do: %{"type" => "tool", "name" => name}

  defp normalize_tool_choice(_choice), do: nil

  defp hoist_system(messages) do
    {system_messages, rest} =
      Enum.split_with(messages, &(&1["role"] in ["system", "developer"]))

    system =
      case Enum.map(system_messages, &content_text/1) do
        [] -> nil
        parts -> Enum.join(parts, "\n\n")
      end

    {system, rest}
  end

  defp content_text(%{"content" => content}) when is_binary(content), do: content

  defp content_text(%{"content" => parts}) when is_list(parts) do
    Enum.map_join(parts, fn
      %{"text" => text} when is_binary(text) -> text
      _ -> ""
    end)
  end

  defp content_text(_message), do: ""

  @error_statuses %{
    invalid_request_error: 400,
    request_too_large: 413,
    authentication_error: 401,
    permission_error: 403,
    not_found_error: 404,
    # ADR-0083 — see the note in `Ixway.Dialect.Anthropic`.
    unknown_model: 404,
    rate_limit_error: 429,
    api_error: 500,
    overloaded_error: 503
  }

  @impl true
  def error_body(kind, message, _request_id) do
    status = Map.fetch!(@error_statuses, kind)

    {status,
     %{
       "error" => %{
         "message" => message,
         "type" => to_string(kind),
         "param" => nil,
         "code" => nil
       }
     }}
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
    # Usage arrives in a final chunk with empty choices, only when
    # stream_options.include_usage was set — which the egress wrapper injects
    # on every upstream OpenAI streaming call.
    events
    |> Enum.reduce(nil, fn
      %{json: %{"usage" => usage}}, acc when is_map(usage) ->
        merge_usage(acc, usage)

      %{json: %{"x_groq" => %{"usage" => usage}}}, acc when is_map(usage) ->
        merge_usage(acc, usage)

      _event, acc ->
        acc
    end)
    |> case do
      nil -> {nil, nil}
      usage -> {normalize_usage(usage), usage}
    end
  end

  defp merge_usage(nil, usage), do: usage

  defp merge_usage(acc, usage) do
    Map.merge(acc, usage, fn _key, old, new -> if is_nil(new), do: old, else: new end)
  end

  @doc "Normalizes an OpenAI-shaped usage object, including the DeepSeek cache variant."
  @spec normalize_usage(map()) :: Ixway.Pricing.usage()
  def normalize_usage(usage) do
    cache_read =
      get_in(usage, ["prompt_tokens_details", "cached_tokens"]) ||
        usage["prompt_cache_hit_tokens"]

    cache_write =
      get_in(usage, ["prompt_tokens_details", "cache_write_tokens"]) ||
        get_in(usage, ["input_tokens_details", "cache_write_tokens"])

    input = usage["prompt_tokens"] || usage["input_tokens"]
    output = usage["completion_tokens"] || usage["output_tokens"]
    reasoning = get_in(usage, ["completion_tokens_details", "reasoning_tokens"])
    {output, reasoning} = uncounted_reasoning(input, output, usage["total_tokens"], reasoning)

    %{
      "input_tokens" => input,
      "output_tokens" => output,
      "cache_read_tokens" => cache_read,
      "cache_write_tokens" => cache_write,
      "cache_write_5m_tokens" => nil,
      "cache_write_1h_tokens" => nil,
      "reasoning_tokens" => reasoning,
      "input_includes_cached" => true
    }
  end

  # OpenAI's `completion_tokens` includes reasoning, so `total_tokens` is
  # prompt + completion. Some compatible endpoints count thinking only in the
  # total: Gemini's OpenAI layer reports `completion_tokens: 2,
  # total_tokens: 394` for 381 thought tokens with no reasoning detail, and
  # bills them as output. The provider's own total is the evidence; the gap
  # is output, and reasoning when no reasoning count was given.
  defp uncounted_reasoning(input, output, total, reasoning)
       when is_integer(input) and is_integer(output) and is_integer(total) and
              total > input + output do
    gap = total - input - output
    {output + gap, if(is_integer(reasoning), do: max(reasoning, gap), else: gap)}
  end

  defp uncounted_reasoning(_input, output, _total, reasoning), do: {output, reasoning}
end
