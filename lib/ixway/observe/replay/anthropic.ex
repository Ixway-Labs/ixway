defmodule Ixway.Observe.Replay.Anthropic do
  @moduledoc """
  Reassembles an Anthropic-dialect response from captured bytes.

  This is the mirror of `Ixway.Egress.AnthropicSSEEncoder`: that one invents
  the event sequence, this one collapses it back into the message it described.

  Two rules govern the whole module:

    * **Deltas are matched on the field they carry, not on the delta `type`.**
      `thinking_delta` already ships an `estimated_tokens` companion that did
      not exist in the client build this format was first validated against,
      and dispatching on type means a renamed delta silently drops content
      instead of appending it.
    * **Unknown events are skipped, never raised on.** The format is verified
      against exactly one client build; an unrecognized event must not take
      down ingestion for every request queued behind it.
  """

  alias Ixway.Dialect.SSE
  alias Ixway.Observe.Replay.Response

  # Wire field → the block key it accumulates into. Order matters only in that
  # each delta carries exactly one of these.
  @delta_fields [
    {"text", "text"},
    {"thinking", "thinking"},
    {"signature", "signature"},
    {"partial_json", "partial_json"}
  ]

  @doc "Reassembles a streamed response from the SSE events already parsed by the caller."
  @spec from_events(events :: [SSE.json_event()]) :: Response.t()
  def from_events(events) when is_list(events) do
    events
    |> Enum.reduce(initial_state(), &apply_event/2)
    |> finalize()
  end

  @doc "Reassembles a non-streamed (JSON) response."
  @spec from_json(body :: binary()) :: Response.t()
  def from_json(body) do
    case Jason.decode(body) do
      {:ok, %{} = message} ->
        %Response{
          id: message["id"],
          model: message["model"],
          service_tier: service_tier(message),
          role: message["role"],
          stop_reason: message["stop_reason"],
          stop_sequence: message["stop_sequence"],
          blocks: List.wrap(message["content"]),
          interrupted: false,
          streamed: false
        }

      _undecodable ->
        %Response{interrupted: true, streamed: false}
    end
  end

  defp initial_state do
    %{
      id: nil,
      model: nil,
      service_tier: nil,
      role: nil,
      stop_reason: nil,
      stop_sequence: nil,
      stopped?: false,
      blocks: %{},
      accumulated: %{}
    }
  end

  defp apply_event(%{json: %{"type" => "message_start", "message" => message}}, state)
       when is_map(message) do
    %{
      state
      | id: message["id"],
        model: message["model"],
        service_tier: service_tier(message),
        role: message["role"]
    }
  end

  defp apply_event(
         %{json: %{"type" => "content_block_start", "index" => index, "content_block" => block}},
         state
       )
       when is_map(block) do
    put_in(state.blocks[index], block)
  end

  defp apply_event(
         %{json: %{"type" => "content_block_delta", "index" => index, "delta" => delta}},
         state
       )
       when is_map(delta) do
    Enum.reduce(@delta_fields, state, fn {wire_key, block_key}, acc ->
      case delta do
        %{^wire_key => fragment} when is_binary(fragment) ->
          accumulate(acc, index, block_key, fragment)

        _no_such_field ->
          acc
      end
    end)
  end

  defp apply_event(%{json: %{"type" => "message_delta", "delta" => delta}}, state)
       when is_map(delta) do
    %{
      state
      | stop_reason: delta["stop_reason"] || state.stop_reason,
        stop_sequence: delta["stop_sequence"] || state.stop_sequence
    }
  end

  defp apply_event(%{json: %{"type" => "message_stop"}}, state), do: %{state | stopped?: true}

  # `ping`, `content_block_stop`, unparseable frames, and anything a future
  # build introduces. Blocks are closed in finalize/1 rather than here, so a
  # stream cut before `content_block_stop` still yields its partial content.
  defp apply_event(_event, state), do: state

  defp accumulate(state, index, key, fragment) do
    fields = Map.get(state.accumulated, index, %{})
    fields = Map.update(fields, key, [fragment], &[fragment | &1])
    %{state | accumulated: Map.put(state.accumulated, index, fields)}
  end

  defp finalize(state) do
    blocks =
      state.blocks
      |> Enum.sort_by(fn {index, _block} -> index end)
      |> Enum.map(fn {index, block} ->
        close_block(block, Map.get(state.accumulated, index, %{}))
      end)

    %Response{
      id: state.id,
      model: state.model,
      service_tier: state.service_tier,
      role: state.role,
      stop_reason: state.stop_reason,
      stop_sequence: state.stop_sequence,
      blocks: blocks,
      # No `message_stop` means the stream did not terminate normally: the
      # client aborted or the upstream dropped. The waste report prices those
      # and the prefix graph refuses them as parents.
      interrupted: not state.stopped?,
      streamed: true
    }
  end

  # Anthropic reports the tier a message ran under inside its usage
  # (`standard`, `priority`, `batch`). Recorded as reported; never priced.
  defp service_tier(%{"usage" => %{"service_tier" => tier}}), do: tier
  defp service_tier(_message), do: nil

  defp close_block(block, fields) do
    Enum.reduce(fields, block, fn {key, fragments}, acc ->
      joined = fragments |> Enum.reverse() |> IO.iodata_to_binary()

      case key do
        # Tool inputs arrive as JSON string fragments. Left unjoined they are
        # unreadable to attribution and to the request inspector; left undecoded
        # they are a string where every consumer expects a map.
        "partial_json" -> Map.put(acc, "input", decode_input(joined, acc["input"]))
        _content -> Map.update(acc, key, joined, &(&1 <> joined))
      end
    end)
  end

  defp decode_input(joined, existing) do
    case Jason.decode(joined) do
      {:ok, %{} = decoded} -> decoded
      # A stream cut mid-argument leaves a JSON fragment. Keeping the raw text
      # loses less than discarding it, and the interrupted flag says why.
      _partial -> if joined == "", do: existing, else: joined
    end
  end
end
