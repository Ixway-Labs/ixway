defmodule Ixway.Observe.Replay.Responses do
  @moduledoc """
  Replays completed Responses output using the shared request-history identity.

  A populated terminal output is canonical. Codex can instead send an empty
  terminal output after `response.output_item.done` events; those complete
  items are ordered by output index and deduplicated by item identity. Added
  items and deltas cannot supply a complete item. A completed response is
  still required, and errors/incomplete terminals never become final answers.

  What served the response is read regardless (ADR-0295): `response.created`,
  `response.in_progress` and every terminal event, completed, failed or
  incomplete, carry the response object, and the last one seen wins. A failed
  response still names the model and the response id the provider minted.
  The same objects carry the conversation the provider says the response
  belonged to, when the request used one.
  """
  alias Ixway.Dialect.Responses, as: ResponsesDialect
  alias Ixway.Observe.Replay.{Response, Served}

  @spec from_json(body :: binary()) :: Response.t()

  @doc "Reconstructs completed Responses output from a buffered JSON body."
  def from_json(body) do
    case Jason.decode(body) do
      {:ok, %{} = response} ->
        response
        |> response(false)
        |> Served.put(response)
        |> Served.put_conversation(response)
        |> put_item_ids(response)

      _ ->
        %Response{interrupted: true, streamed: false}
    end
  end

  @doc "Replays completed Responses output from a sequence of captured stream events."
  @spec from_events(events :: [Ixway.Dialect.SSE.json_event()]) :: Response.t()
  def from_events(events) do
    {terminal, items, failed?} = Enum.reduce(events, {nil, %{}, false}, &event/2)

    assembled =
      case {terminal, failed?} do
        {%{"output" => []} = terminal, false} ->
          completed_items(terminal, items)

        {%{} = terminal, false} ->
          response(terminal, true)

        _ ->
          %Response{interrupted: true, streamed: true}
      end

    Enum.reduce(events, assembled, &served/2)
  end

  defp served(%{json: %{"type" => "response." <> _, "response" => %{} = object}}, response),
    do:
      response
      |> Served.put(object)
      |> Served.put_conversation(object)
      |> put_item_ids(object)

  defp served(_event, response), do: response

  # The ids of the response object's output items, whether or not it
  # completed: a response cut short by its output cap (`incomplete`) is
  # still stored, and a later request can reference its items. An object
  # with no output (Codex's empty terminal, the opening events) leaves the
  # ids the assembled output already gave.
  defp put_item_ids(response, %{"output" => [_ | _] = output}),
    do: %{response | item_ids: for(%{"id" => id} <- output, do: id)}

  defp put_item_ids(response, _object), do: response

  defp completed_items(terminal, items) do
    if Enum.any?(items, fn {_index, item} -> item == :pending end) do
      %Response{interrupted: true, streamed: true}
    else
      output =
        items
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.uniq_by(fn {index, item} -> item["id"] || item["call_id"] || index end)
        |> Enum.map(&elem(&1, 1))

      response(%{terminal | "output" => output}, true)
    end
  end

  defp event(%{json: %{"type" => type}}, {terminal, items, _failed?})
       when type in ["error", "response.failed", "response.incomplete"],
       do: {terminal, items, true}

  defp event(
         %{json: %{"type" => "response.completed", "response" => %{} = response}},
         {nil, items, failed?}
       ),
       do: {response, items, failed?}

  defp event(
         %{
           json: %{
             "type" => "response.output_item.done",
             "output_index" => index,
             "item" => %{} = item
           }
         },
         {nil, items, failed?}
       )
       when is_integer(index) and index >= 0 do
    # Repeated delivery is harmless; conflicting completions for one position
    # cannot provide trustworthy final output.
    conflict? = is_map(items[index]) and items[index] != item
    {nil, Map.put(items, index, item), failed? or conflict?}
  end

  defp event(
         %{json: %{"type" => "response.output_item.added", "output_index" => index}},
         {nil, items, failed?}
       )
       when is_integer(index) and index >= 0,
       do: {nil, Map.put_new(items, index, :pending), failed?}

  defp event(%{json: %{"type" => "response.output_item.done"}}, {nil, items, _failed?}),
    do: {nil, items, true}

  defp event(%{json: nil, data: data}, {terminal, items, failed?}),
    do: {terminal, items, failed? or data != "[DONE]"}

  defp event(_event, state), do: state

  defp response(%{"status" => "completed", "output" => output} = response, streamed)
       when is_list(output) do
    blocks = Enum.flat_map(output, &blocks/1)

    %Response{
      id: response["id"],
      model: response["model"],
      role: "assistant",
      stop_reason:
        if(Enum.all?(output, &final_item?/1), do: "completed", else: "non_final_output"),
      blocks: blocks,
      item_ids: for(%{"id" => id} <- output, do: id),
      streamed: streamed
    }
  end

  defp response(_response, streamed), do: %Response{interrupted: true, streamed: streamed}

  # A completed HTTP response can be a Codex commentary/tool step rather
  # than a final answer. Unknown output kinds remain observable, not gradeable.
  defp final_item?(%{"type" => "reasoning"} = item),
    do: item["status"] in [nil, "completed"]

  defp final_item?(%{"type" => "message", "role" => "assistant"} = item),
    do: item["phase"] in [nil, "final_answer"] and item["status"] in [nil, "completed"]

  defp final_item?(_item), do: false

  defp blocks(%{"type" => "message", "role" => "assistant", "content" => content})
       when is_list(content) do
    Enum.flat_map(content, fn
      %{"type" => "output_text", "text" => text} when is_binary(text) ->
        [%{"type" => "text", "text" => text}]

      _ ->
        []
    end)
  end

  defp blocks(%{"type" => type} = item)
       when type in [
              "function_call",
              "custom_tool_call",
              "function_call_output",
              "custom_tool_call_output"
            ] do
    # Use the request-history normalization so a replayed tool call keeps its
    # content identity (call_id, decoded arguments, no output-item metadata).
    %{"messages" => messages} = ResponsesDialect.block_sections(%{"input" => [item]})
    Enum.flat_map(messages, & &1["content"])
  end

  defp blocks(%{"type" => "reasoning"} = item), do: [item]
  defp blocks(%{} = item), do: [item]
  defp blocks(_item), do: []
end
