defmodule Ixway.Observe.Replay.OpenAIChat do
  @moduledoc """
  Chat Completions answer assembly, from a JSON body or an SSE event list.

  ## It is shared observation now, and what had to be true first

  ADR-0094 confined this to the routing answer projection, for a reason it
  stated precisely: publishing normalized output tool blocks "would give them
  no matching identity in subsequent history", because Chat history walked
  message content and never the sibling `tool_calls`. Its integration
  boundary named four conditions for widening — a common request/history
  projection, response-to-history hash parity, captured traffic, and an
  explicit rewalk decision. ADR-0113 supplies all four:
  `Ixway.Chat.Canonical` is the shared projection, `tool_use_block/1` below
  is the parity (this module and the history walk call the *same* function,
  so a call and its replayed copy cannot build different maps), recorded Lemieux
  sessions are the traffic, and `mix ixway.reingest` is the rewalk.

  Before that, `Ixway.Observe.Replay` fell through to a bare `%Response{}`
  for this dialect: 197 Chat requests over 55 sessions had walked 2,955 input
  blocks and **zero** output blocks, so no `outputs` row, no output-side
  attribution, and no wall-clock span for any tool call — `ToolCalls.for_session/1`
  finds when a call was issued through the output walk, and there was none.
  """
  alias Ixway.Chat.Canonical
  alias Ixway.Dialect.SSE
  alias Ixway.Observe.Replay.{Response, Served}

  @doc "Assembles one captured Chat response for routing, without ledger usage extraction."
  @spec response(binary(), keyword()) :: {:ok, Response.t()}
  def response(body, opts) do
    response =
      if Keyword.get(opts, :stream, false),
        do: body |> SSE.parse_json() |> from_events(),
        else: from_json(body)

    {:ok, response}
  end

  @doc "Reconstructs a Chat Completions response from buffered JSON."
  @spec from_json(body :: binary()) :: Response.t()
  def from_json(body) do
    case Jason.decode(body) do
      {:ok, %{} = object} -> object |> answer() |> Served.put(object)
      _ -> %Response{interrupted: true, streamed: false}
    end
  end

  # What served the body is read even when it carries no answer: an error
  # body or an empty choice list still says which model the provider named.
  defp answer(%{"choices" => choices} = response) when is_list(choices) do
    case Enum.find(choices, &match?(%{"index" => 0}, &1)) do
      %{"message" => message} = choice when is_map(message) ->
        response(
          response,
          message["content"],
          List.wrap(message["tool_calls"]),
          choice["finish_reason"],
          false
        )

      _ ->
        %Response{interrupted: true, streamed: false}
    end
  end

  defp answer(_object), do: %Response{interrupted: true, streamed: false}

  @doc "Combines streamed Chat Completions deltas into the replay response."
  @spec from_events(events :: [Ixway.Dialect.SSE.json_event()]) :: Response.t()
  def from_events(events) do
    state =
      Enum.reduce(events, %{id: nil, model: nil, text: [], tools: %{}, finish: nil}, &event/2)

    %{"id" => state.id, "model" => state.model}
    |> response(
      IO.iodata_to_binary(Enum.reverse(state.text)),
      state.tools
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {_index, tool} -> close_tool(tool) end),
      state.finish,
      true
    )
    |> Served.from_events(events)
  end

  defp event(%{json: %{"id" => id, "model" => model, "choices" => choices}}, state)
       when is_list(choices) do
    Enum.reduce(choices, %{state | id: id || state.id, model: model || state.model}, fn
      %{"index" => 0, "delta" => delta} = choice, acc when is_map(delta) ->
        text = if is_binary(delta["content"]), do: [delta["content"] | acc.text], else: acc.text
        tools = Enum.reduce(List.wrap(delta["tool_calls"]), acc.tools, &tool_delta/2)
        %{acc | text: text, tools: tools, finish: choice["finish_reason"] || acc.finish}

      %{"index" => 0} = choice, acc ->
        %{acc | finish: choice["finish_reason"] || acc.finish}

      _, acc ->
        acc
    end)
  end

  defp event(_, state), do: state

  defp tool_delta(%{"index" => index} = delta, tools) when is_integer(index) do
    tool = Map.get(tools, index, %{"id" => nil, "function" => %{"name" => [], "arguments" => []}})
    function = if is_map(delta["function"]), do: delta["function"], else: %{}

    fields =
      Enum.reduce(["name", "arguments"], tool["function"], fn key, acc ->
        case function[key] do
          fragment when is_binary(fragment) -> Map.update!(acc, key, &[fragment | &1])
          _ -> acc
        end
      end)

    Map.put(tools, index, %{"id" => delta["id"] || tool["id"], "function" => fields})
  end

  defp tool_delta(_delta, tools), do: tools

  defp close_tool(tool) do
    Map.update!(tool, "function", fn fields ->
      Map.new(fields, fn {key, fragments} ->
        {key, fragments |> Enum.reverse() |> IO.iodata_to_binary()}
      end)
    end)
  end

  # The history projection's own function, not a second spelling of it. The
  # block this returns is hashed `(:messages, "assistant", …)` by
  # `Blocks.walk_response/1` and the client's replay of the same call is
  # hashed the same way by `Blocks.walk/1`, so the two are one
  # `content_blocks` row — which is the parity ADR-0094 required before this
  # module could publish into shared observation at all.
  defp tool_block(tool), do: Canonical.tool_use_block(tool)

  defp response(meta, text, tools, finish, streamed) do
    blocks =
      if is_binary(text) and text != "", do: [%{"type" => "text", "text" => text}], else: []

    blocks = blocks ++ Enum.map(List.wrap(tools), &tool_block/1)

    %Response{
      id: meta["id"],
      model: meta["model"],
      role: "assistant",
      stop_reason: finish,
      blocks: blocks,
      interrupted: finish not in ["stop", "tool_calls"],
      streamed: streamed
    }
  end
end
