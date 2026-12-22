defmodule Ixway.SemanticCache.Request do
  @moduledoc """
  Exact response identity and the narrower domain safe for response replay.

  Identity retains the complete parsed request. Embedding text is a separate
  projection and cannot erase image bytes, tool payloads or unknown controls.
  Eligibility is deliberately conservative: references to external state,
  tools and provider continuation state have no qualified replay contract.
  """

  @state_keys ~w(previous_response_id conversation container file_id file_uri)
  @tool_types ~w(tool_use tool_result function_call function_call_output reasoning thinking redacted_thinking)

  @doc "Binds cache identity to the request body, authorization scope and deployment."
  @spec identity(map(), map(), map()) :: map()
  def identity(body, scope, deployment) do
    %{
      version: "request-v2:" <> scope.version,
      tenant: scope.tenant,
      backend: scope.backend,
      model: scope.model,
      dialect: scope.dialect,
      deployment: digest(deployment),
      treatment: scope.treatment,
      authority: Map.get(scope, :authority),
      protocol_headers: Map.get(scope, :protocol_headers, []),
      reuse: :exact,
      parameters: Map.drop(body, ["messages", "tools", "system"]),
      tools: Map.get(body, "tools", []),
      system: body["system"],
      input: Map.get(body, "messages", [])
    }
  end

  @doc "Text for the optional embedder; never used as exact compatibility identity."
  @spec embedding_text(body :: map()) :: String.t()
  def embedding_text(%{"messages" => messages}) when is_list(messages) do
    case List.last(messages) do
      %{"role" => "user", "content" => text} when is_binary(text) -> text
      %{"role" => "user", "content" => parts} when is_list(parts) -> text_parts(parts)
      _ -> ""
    end
  end

  def embedding_text(_body), do: ""

  defp text_parts(parts) do
    parts
    |> Enum.flat_map(fn
      %{"type" => "text", "text" => text} when is_binary(text) -> [text]
      _ -> []
    end)
    |> Enum.join("\n")
  end

  @doc "Checks the request structure for fields that make reuse unsafe."
  @spec cacheable?(body :: term()) :: boolean()
  def cacheable?(%{} = body), do: safe?(body, 0)
  def cacheable?(_body), do: false

  @doc "Checks whether the dialect's response body is safe to replay."
  @spec replayable?(body :: binary(), dialect :: atom()) :: boolean()
  def replayable?(body, dialect) when dialect in [:anthropic, :openai_chat] do
    with {:ok, %{} = response} <- Jason.decode(body),
         true <- safe?(response, 0) do
      replayable_payload?(response, dialect)
    else
      _ ->
        false
    end
  end

  def replayable?(_body, _dialect), do: false

  defp replayable_payload?(%{"choices" => choices}, :openai_chat)
       when is_list(choices) and choices != [], do: Enum.all?(choices, &text_choice?/1)

  defp replayable_payload?(%{"content" => content, "stop_reason" => reason}, :anthropic)
       when is_list(content) and content != [] and
              reason in ["end_turn", "max_tokens", "stop_sequence"],
       do: Enum.all?(content, &text_part?/1)

  defp replayable_payload?(_response, _dialect), do: false

  defp text_choice?(%{
         "message" => %{"role" => "assistant", "content" => content},
         "finish_reason" => reason
       })
       when reason in ["stop", "length"],
       do: is_binary(content)

  defp text_choice?(_choice), do: false
  defp text_part?(%{"type" => "text", "text" => text}), do: is_binary(text)
  defp text_part?(_part), do: false

  # Top-level Chat/message IDs are informational. Responses IDs and reasoning
  # items can be replayed as provider state, so Responses is excluded above.
  defp safe?(_value, depth) when depth > 32, do: false

  defp safe?(%{} = value, depth) do
    not Enum.any?(@state_keys, &Map.has_key?(value, &1)) and
      value["type"] not in @tool_types and
      not Map.has_key?(value, "tool_calls") and
      not Map.has_key?(value, "function_call") and
      not Map.has_key?(value, "reasoning_content") and
      not Map.has_key?(value, "encrypted_content") and
      value["role"] != "tool" and
      safe_reference?(value) and
      Enum.all?(value, fn
        {"tools", tools} -> tools in [nil, []]
        {_key, child} -> safe?(child, depth + 1)
      end)
  end

  defp safe?(values, depth) when is_list(values),
    do: Enum.all?(values, &safe?(&1, depth + 1))

  defp safe?(_value, _depth), do: true

  defp safe_reference?(%{"type" => type} = part) when type in ["image_url", "input_image"] do
    case part["image_url"] do
      %{"url" => "data:image/" <> _} -> true
      "data:image/" <> _ -> true
      _ -> false
    end
  end

  defp safe_reference?(%{"source" => %{"type" => type}}), do: type == "base64"

  defp safe_reference?(%{"type" => type}) when type in ["file", "input_file", "document"],
    do: false

  defp safe_reference?(_value), do: true

  defp digest(value),
    do: :crypto.hash(:sha256, :erlang.term_to_binary(value)) |> Base.encode16(case: :lower)
end
