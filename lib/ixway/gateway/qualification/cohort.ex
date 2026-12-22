defmodule Ixway.Gateway.Qualification.Cohort do
  @moduledoc """
  Bounded, self-contained tool-history projection for a frozen task cohort.

  Only paired tool identifiers and JSON argument spelling normalize. Task text,
  tools, argument values, results and unknown controls remain in the digest.
  Dangling, repeated or outstanding references refuse membership. This is not
  response-cache identity and never rewrites forwarded or captured bytes.
  """
  alias Jason.OrderedObject

  @doc "Decodes a size-bounded JSON object under the cohort's depth and node budgets."
  @spec decode(binary()) :: {:ok, map()} | {:error, atom()}
  def decode(json) when is_binary(json) and byte_size(json) <= 65_536 do
    with {:ok, value} <- Jason.decode(json, objects: :ordered_objects),
         {:ok, %{} = body, _remaining} <- object(value, 16_384, 0) do
      {:ok, body}
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :unqualified_json}
    end
  end

  def decode(_json), do: {:error, :unqualified_json}

  @doc "Project effective JSON while retaining object order outside normalized tool fields."
  @spec forwarded_project(binary()) :: {:ok, term()} | {:error, atom()}
  def forwarded_project(json) when is_binary(json) and byte_size(json) <= 65_536 do
    with {:ok, %OrderedObject{} = ordered} <- Jason.decode(json, objects: :ordered_objects),
         {:ok, %{} = body, _left} <- object(ordered, 16_384, 0),
         {:ok, projected} <- project(body) do
      {:ok, ordered_projection(ordered, projected)}
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :unqualified_json}
    end
  end

  def forwarded_project(_json), do: {:error, :unqualified_json}

  defp ordered_projection(%OrderedObject{values: pairs}, projected) when is_map(projected) do
    %OrderedObject{
      values:
        Enum.map(pairs, fn {key, original} ->
          {key, ordered_projection(original, Map.fetch!(projected, key))}
        end)
    }
  end

  defp ordered_projection(original, projected) when is_list(original) and is_list(projected),
    do: Enum.zip_with(original, projected, &ordered_projection/2)

  defp ordered_projection(_original, projected), do: projected

  @doc "Normalizes paired tool references and argument spelling, refusing ambiguous or incomplete histories."
  @spec project(map()) :: {:ok, map()} | {:error, atom()}
  def project(body) do
    with :ok <- root_references(body),
         :ok <- tools(body["tools"]),
         messages when is_list(messages) and length(messages) <= 256 <-
           Map.get(body, "messages", []),
         {:ok, projected, state} <- list(messages, %{ids: %{}, pending: MapSet.new()}, &message/2),
         true <- MapSet.size(state.pending) == 0 do
      result =
        if Map.has_key?(body, "messages"), do: Map.put(body, "messages", projected), else: body

      {:ok, result}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :outstanding_tool_exchange}
    end
  end

  defp root_references(body) do
    if Enum.any?(
         ~w(file_id file_ids file_uri container previous_response_id conversation),
         &Map.has_key?(body, &1)
       ), do: {:error, :external_state_unqualified}, else: :ok
  end

  defp tools(nil), do: :ok

  defp tools(values) when is_list(values) do
    if Enum.all?(values, &function_tool?/1), do: :ok, else: {:error, :hosted_tool_unqualified}
  end

  defp tools(_values), do: {:error, :unknown_tools}

  defp function_tool?(%{
         "type" => "function",
         "function" => %{"name" => name, "parameters" => schema}
       }),
       do: is_binary(name) and is_map(schema)

  defp function_tool?(%{"name" => name, "input_schema" => schema} = tool),
    do: is_binary(name) and is_map(schema) and tool["type"] in [nil, "custom"]

  defp function_tool?(_tool), do: false

  defp message(%{"role" => "assistant", "tool_calls" => calls} = msg, state)
       when is_list(calls) do
    with {:ok, calls, state} <- list(calls, state, &chat_call/2) do
      {:ok, Map.put(msg, "tool_calls", calls), state}
    end
  end

  defp message(%{"role" => "tool", "tool_call_id" => id} = msg, state) do
    with true <- result_content?(msg["content"]),
         {:ok, normalized, state} <- result_id(id, state) do
      {:ok, Map.put(msg, "tool_call_id", normalized), state}
    else
      false -> {:error, :tool_result_content_unqualified}
      error -> error
    end
  end

  defp message(%{"content" => content} = msg, state) when is_list(content) do
    with {:ok, content, state} <- list(content, state, &part/2) do
      {:ok, Map.put(msg, "content", content), state}
    end
  end

  defp message(%{"role" => role, "content" => content} = msg, state)
       when role in ["user", "system", "developer", "assistant"] and is_binary(content),
       do: {:ok, msg, state}

  defp message(_msg, _state), do: {:error, :unknown_message_shape}

  defp chat_call(%{"id" => id, "function" => function} = call, state) when is_map(function) do
    with true <- call["type"] in [nil, "function"] and is_binary(function["name"]),
         {:ok, input} <- arguments(function["arguments"]),
         {:ok, normalized, state} <- call_id(id, state) do
      function = Map.put(function, "arguments", input)
      {:ok, call |> Map.put("id", normalized) |> Map.put("function", function), state}
    else
      false -> {:error, :unknown_tool_call}
      error -> error
    end
  end

  defp chat_call(_call, _state), do: {:error, :unknown_tool_call}

  defp arguments(%{} = input), do: {:ok, input}
  defp arguments(input) when is_binary(input), do: decode(input)
  defp arguments(_input), do: {:error, :unknown_tool_arguments}

  defp part(%{"type" => "tool_use", "id" => id} = part, state) do
    with {:ok, normalized, state} <- call_id(id, state) do
      {:ok, Map.put(part, "id", normalized), state}
    end
  end

  defp part(%{"type" => "tool_result", "tool_use_id" => id} = part, state) do
    with true <- result_content?(part["content"]),
         {:ok, normalized, state} <- result_id(id, state) do
      {:ok, Map.put(part, "tool_use_id", normalized), state}
    else
      false -> {:error, :tool_result_content_unqualified}
      error -> error
    end
  end

  defp part(%{"type" => "text", "text" => text} = part, state) when is_binary(text),
    do: {:ok, part, state}

  defp part(_part, _state), do: {:error, :unknown_content_shape}

  defp result_content?(content) when is_binary(content), do: true
  defp result_content?(content) when is_list(content), do: Enum.all?(content, &text_part?/1)
  defp result_content?(_content), do: false
  defp text_part?(%{"type" => "text", "text" => text}), do: is_binary(text)
  defp text_part?(_part), do: false

  defp call_id(id, state) when is_binary(id) and byte_size(id) in 1..255 do
    if Map.has_key?(state.ids, id) or map_size(state.ids) >= 128 do
      {:error, :ambiguous_tool_history}
    else
      normalized = "qualified-call-#{map_size(state.ids) + 1}"

      {:ok, normalized,
       %{state | ids: Map.put(state.ids, id, normalized), pending: MapSet.put(state.pending, id)}}
    end
  end

  defp call_id(_id, _state), do: {:error, :unknown_tool_owner}

  defp result_id(id, state) do
    if MapSet.member?(state.pending, id),
      do: {:ok, state.ids[id], %{state | pending: MapSet.delete(state.pending, id)}},
      else: {:error, :unknown_tool_owner}
  end

  defp list(values, state, fun) do
    values
    |> Enum.reduce_while({:ok, [], state}, fn value, {:ok, acc, state} ->
      case fun.(value, state) do
        {:ok, projected, state} -> {:cont, {:ok, [projected | acc], state}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> finish_list()
  end

  defp finish_list({:ok, reversed, state}), do: {:ok, Enum.reverse(reversed), state}
  defp finish_list(error), do: error

  defp object(_value, remaining, depth) when remaining <= 0 or depth > 32,
    do: {:error, :json_projection_limit}

  defp object(%OrderedObject{values: pairs}, remaining, depth) do
    Enum.reduce_while(pairs, {:ok, %{}, remaining - 1}, fn {key, value}, acc ->
      object_pair(key, value, acc, depth)
    end)
  end

  defp object(values, remaining, depth) when is_list(values) do
    values
    |> Enum.reduce_while({:ok, [], remaining - 1}, fn value, {:ok, acc, left} ->
      case object(value, left, depth + 1) do
        {:ok, value, left} -> {:cont, {:ok, [value | acc], left}}
        error -> {:halt, error}
      end
    end)
    |> finish_object_list()
  end

  defp object(value, remaining, _depth), do: {:ok, value, remaining - 1}

  defp object_pair(key, value, {:ok, map, remaining}, depth) do
    if Map.has_key?(map, key) do
      {:halt, {:error, :ambiguous_json_keys}}
    else
      case object(value, remaining, depth + 1) do
        {:ok, value, left} -> {:cont, {:ok, Map.put(map, key, value), left}}
        error -> {:halt, error}
      end
    end
  end

  defp finish_object_list({:ok, values, remaining}), do: {:ok, Enum.reverse(values), remaining}
  defp finish_object_list(error), do: error
end
