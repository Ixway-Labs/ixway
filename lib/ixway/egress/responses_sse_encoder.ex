defmodule Ixway.Egress.ResponsesSSEEncoder do
  @moduledoc """
  Synthesizes an OpenAI **Responses** streaming response from the normalized
  event sequence — what lets a Codex CLI turn be served by an Anthropic- or
  OpenAI-dialect backend, Ollama included.

  Structurally this is the Anthropic encoder's sibling, not the OpenAI one's.
  Responses streams a *tree*: output items open and close, content parts open
  and close inside them, and the encoder has to invent every boundary and
  index because the normalized stream carries none. What it adds on top of
  Anthropic's grammar is a strict global ordering — `sequence_number` must be
  dense and ascending across every frame in the response, not per item.

  ## The ordering is load-bearing, not cosmetic

  Omitting `response.content_part.added` before the first
  `response.output_text.delta` makes Codex fail with *"OutputTextDelta
  without active item"* and **silently discard all text** — HTTP 200,
  well-formed SSE, zero output. There is no error to see; the user just gets
  an empty turn. That is why text items are opened lazily but *completely*,
  and why the test for this asserts the event sequence rather than the
  presence of the text.

  ## Two kinds of open item

  A text item is a single `message` that accumulates every delta, opened on
  the first one and closed when a tool call arrives or the message finishes.
  A tool call is its own `function_call` item at its own `output_index`, and
  several can be open at once — Responses correlates them by `output_index`,
  which is the only reason interleaved fragments from parallel calls can be
  told apart. Fragments for a key that was never opened are dropped rather
  than guessed at, exactly as in the OpenAI encoder.

  ## Reasoning (ADR-0197)

  A reasoning delta opens a `reasoning` item whose one summary part
  accumulates the text, closing an open message item first; the next text or
  tool call closes it. The item's `encrypted_content` is
  `Ixway.Egress.TranslatedReasoning.marker/0` rather than ciphertext: Codex
  replays the item without its id, and that field is what the passthrough
  relay recognizes it by before a provider sees it.

  ## Termination

  Three frames end a response, and which one is sent is a pricing decision as
  much as a wire one. `response.completed` is the normal end;
  `response.incomplete` is the truthful end for a turn cut off by
  `max_output_tokens`, and is a completion — the tokens were spent and
  reported. An in-band error deliberately uses none of the three (see
  `error_frame/1`).

  Usage rides *inside* the terminal frame's `response` object. When it was
  never observed the key is omitted entirely rather than sent as zeros, so
  absence stays distinguishable from a measured zero.
  """

  @behaviour Ixway.Egress.StreamEncoder

  alias Ixway.Egress.TranslatedReasoning

  defstruct [
    :id,
    :model,
    :created,
    seq: 0,
    next_index: 0,
    text: nil,
    reasoning: nil,
    tools: %{},
    items: %{}
  ]

  @typedoc "An open text item: its id, index, and the deltas so far (reversed)."
  @type text_item :: %{id: String.t(), index: non_neg_integer(), acc: [String.t()]}

  @typedoc "An open tool call, keyed by the normalized stream's correlation key."
  @type tool_item :: %{
          id: String.t(),
          index: non_neg_integer(),
          call_id: String.t(),
          name: String.t(),
          acc: [String.t()]
        }

  @type t :: %__MODULE__{
          id: String.t(),
          model: String.t(),
          created: integer(),
          seq: non_neg_integer(),
          next_index: non_neg_integer(),
          text: text_item() | nil,
          reasoning: text_item() | nil,
          tools: %{optional(term()) => tool_item()},
          items: %{optional(non_neg_integer()) => map()}
        }

  @impl true
  @spec new(message_id :: String.t(), model :: String.t()) :: t()
  def new(message_id, model) when is_binary(message_id) and is_binary(model) do
    %__MODULE__{id: message_id, model: model, created: System.system_time(:second)}
  end

  @doc """
  The opening frame. Only `response.created` — the first output item cannot
  be announced here because whether the turn opens with text or a tool call
  is not known until the first event arrives.
  """
  @impl true
  @spec message_start(t()) :: {[binary()], t()}
  def message_start(%__MODULE__{} = encoder) do
    emit(encoder, "response.created", %{"response" => response_object(encoder, "in_progress")})
  end

  @impl true
  @spec text_delta(t(), text :: String.t()) :: {[binary()], t()}
  def text_delta(%__MODULE__{} = encoder, text) when is_binary(text) do
    {open_frames, encoder} = open_text(encoder)
    item = encoder.text

    {frames, encoder} =
      emit(encoder, "response.output_text.delta", %{
        "item_id" => item.id,
        "output_index" => item.index,
        "content_index" => 0,
        "delta" => text
      })

    {open_frames ++ frames, %{encoder | text: %{item | acc: [text | item.acc]}}}
  end

  @impl true
  @spec reasoning_delta(t(), text :: String.t()) :: {[binary()], t()}
  def reasoning_delta(%__MODULE__{} = encoder, text) when is_binary(text) do
    {open_frames, encoder} = open_reasoning(encoder)
    item = encoder.reasoning

    {frames, encoder} =
      emit(encoder, "response.reasoning_summary_text.delta", %{
        "item_id" => item.id,
        "output_index" => item.index,
        "summary_index" => 0,
        "delta" => text
      })

    {open_frames ++ frames, %{encoder | reasoning: %{item | acc: [text | item.acc]}}}
  end

  @impl true
  @spec tool_call_start(t(), term(), id :: String.t(), name :: String.t()) :: {[binary()], t()}
  def tool_call_start(%__MODULE__{} = encoder, key, id, name)
      when is_binary(id) and is_binary(name) do
    # A tool call cannot begin inside an open message or reasoning item; close
    # whichever is open first.
    {closing_reasoning, encoder} = close_reasoning(encoder)
    {closing_text, encoder} = close_text(encoder)
    closing = closing_reasoning ++ closing_text

    index = encoder.next_index
    item_id = item_id(encoder, "fc", index)
    tool = %{id: item_id, index: index, call_id: id, name: name, acc: []}

    {frames, encoder} =
      emit(encoder, "response.output_item.added", %{
        "output_index" => index,
        "item" => %{
          "id" => item_id,
          "type" => "function_call",
          "status" => "in_progress",
          "name" => name,
          "call_id" => id,
          "arguments" => ""
        }
      })

    encoder = %{
      encoder
      | next_index: index + 1,
        tools: Map.put(encoder.tools, key, tool)
    }

    {closing ++ frames, encoder}
  end

  @impl true
  @spec tool_call_delta(t(), term(), partial_json :: String.t()) :: {[binary()], t()}
  def tool_call_delta(%__MODULE__{tools: tools} = encoder, key, partial_json)
      when is_binary(partial_json) do
    case tools do
      %{^key => tool} ->
        {frames, encoder} =
          emit(encoder, "response.function_call_arguments.delta", %{
            "item_id" => tool.id,
            "output_index" => tool.index,
            "delta" => partial_json
          })

        tools = Map.put(encoder.tools, key, %{tool | acc: [partial_json | tool.acc]})
        {frames, %{encoder | tools: tools}}

      _tools ->
        # An orphan fragment. Opening an item for it would put a tool call the
        # model never made in front of the client.
        {[], encoder}
    end
  end

  @doc """
  Closes everything still open, then terminates.

  Tool items close in the order they were opened, so `output_index` order and
  emission order agree — a client accumulating by index sees no gaps.
  """
  @impl true
  @spec finish(t(), finish_reason :: atom() | String.t() | nil, usage :: map() | nil) ::
          {[binary()], t()}
  def finish(%__MODULE__{} = encoder, finish_reason, usage)
      when is_map(usage) or is_nil(usage) do
    {reasoning_frames, encoder} = close_reasoning(encoder)
    {text_frames, encoder} = close_text(encoder)
    {tool_frames, encoder} = close_tools(encoder)

    {event, status} = terminal(finish_reason)

    response =
      encoder
      |> response_object(status)
      |> Map.put("output", ordered_items(encoder.items))
      |> put_usage(usage)
      |> put_incomplete_details(status, finish_reason)

    {frames, encoder} = emit(encoder, event, %{"response" => response})

    {reasoning_frames ++ text_frames ++ tool_frames ++ frames, encoder}
  end

  @doc """
  An in-band error, once a 200 and the first bytes have gone out.

  Deliberately the `error` event and **not** `response.failed`: the gateway's
  interruption check treats all three terminal frames as completions, so
  ending an upstream failure with one would price a truncated turn as a
  normal one instead of as waste. `error` carries the failure to the client
  without claiming the response ended properly.

  It carries no `sequence_number` because it is emitted outside the encoder's
  threading — the caller holds no updated encoder to thread back.
  """
  @impl true
  @spec error_frame(body :: map()) :: binary()
  def error_frame(%{} = body) do
    frame("error", Map.merge(%{"type" => "error"}, body))
  end

  ## Item lifecycle

  defp open_text(%__MODULE__{text: %{}} = encoder), do: {[], encoder}

  defp open_text(%__MODULE__{text: nil} = encoder) do
    {closing, encoder} = close_reasoning(encoder)
    index = encoder.next_index
    item_id = item_id(encoder, "msg", index)

    {added, encoder} =
      emit(encoder, "response.output_item.added", %{
        "output_index" => index,
        "item" => %{
          "id" => item_id,
          "type" => "message",
          "status" => "in_progress",
          "role" => "assistant",
          "content" => []
        }
      })

    # The frame whose absence makes Codex discard every delta that follows.
    {part, encoder} =
      emit(encoder, "response.content_part.added", %{
        "item_id" => item_id,
        "output_index" => index,
        "content_index" => 0,
        "part" => %{"type" => "output_text", "text" => "", "annotations" => []}
      })

    encoder = %{
      encoder
      | next_index: index + 1,
        text: %{id: item_id, index: index, acc: []}
    }

    {closing ++ added ++ part, encoder}
  end

  defp close_text(%__MODULE__{text: nil} = encoder), do: {[], encoder}

  defp close_text(%__MODULE__{text: item} = encoder) do
    text = item.acc |> Enum.reverse() |> IO.iodata_to_binary()
    part = %{"type" => "output_text", "text" => text, "annotations" => []}

    {text_done, encoder} =
      emit(encoder, "response.output_text.done", %{
        "item_id" => item.id,
        "output_index" => item.index,
        "content_index" => 0,
        "text" => text
      })

    {part_done, encoder} =
      emit(encoder, "response.content_part.done", %{
        "item_id" => item.id,
        "output_index" => item.index,
        "content_index" => 0,
        "part" => part
      })

    done_item = %{
      "id" => item.id,
      "type" => "message",
      "status" => "completed",
      "role" => "assistant",
      "content" => [part]
    }

    {item_done, encoder} =
      emit(encoder, "response.output_item.done", %{
        "output_index" => item.index,
        "item" => done_item
      })

    {text_done ++ part_done ++ item_done,
     %{encoder | text: nil, items: Map.put(encoder.items, item.index, done_item)}}
  end

  defp open_reasoning(%__MODULE__{reasoning: %{}} = encoder), do: {[], encoder}

  defp open_reasoning(%__MODULE__{reasoning: nil} = encoder) do
    {closing, encoder} = close_text(encoder)
    index = encoder.next_index
    item_id = item_id(encoder, "rs", index)

    {added, encoder} =
      emit(encoder, "response.output_item.added", %{
        "output_index" => index,
        "item" => %{"id" => item_id, "type" => "reasoning", "summary" => []}
      })

    {part, encoder} =
      emit(encoder, "response.reasoning_summary_part.added", %{
        "item_id" => item_id,
        "output_index" => index,
        "summary_index" => 0,
        "part" => %{"type" => "summary_text", "text" => ""}
      })

    encoder = %{
      encoder
      | next_index: index + 1,
        reasoning: %{id: item_id, index: index, acc: []}
    }

    {closing ++ added ++ part, encoder}
  end

  defp close_reasoning(%__MODULE__{reasoning: nil} = encoder), do: {[], encoder}

  defp close_reasoning(%__MODULE__{reasoning: item} = encoder) do
    text = item.acc |> Enum.reverse() |> IO.iodata_to_binary()
    part = %{"type" => "summary_text", "text" => text}

    {text_done, encoder} =
      emit(encoder, "response.reasoning_summary_text.done", %{
        "item_id" => item.id,
        "output_index" => item.index,
        "summary_index" => 0,
        "text" => text
      })

    {part_done, encoder} =
      emit(encoder, "response.reasoning_summary_part.done", %{
        "item_id" => item.id,
        "output_index" => item.index,
        "summary_index" => 0,
        "part" => part
      })

    done_item = %{
      "id" => item.id,
      "type" => "reasoning",
      "summary" => [part],
      "encrypted_content" => TranslatedReasoning.marker()
    }

    {item_done, encoder} =
      emit(encoder, "response.output_item.done", %{
        "output_index" => item.index,
        "item" => done_item
      })

    {text_done ++ part_done ++ item_done,
     %{encoder | reasoning: nil, items: Map.put(encoder.items, item.index, done_item)}}
  end

  defp close_tools(%__MODULE__{tools: tools} = encoder) when map_size(tools) == 0,
    do: {[], encoder}

  defp close_tools(%__MODULE__{} = encoder) do
    ordered = encoder.tools |> Map.values() |> Enum.sort_by(& &1.index)

    {frames, encoder} = Enum.flat_map_reduce(ordered, encoder, &close_tool(&2, &1))

    {frames, %{encoder | tools: %{}}}
  end

  defp close_tool(encoder, tool) do
    arguments = tool.acc |> Enum.reverse() |> IO.iodata_to_binary()

    {args_done, encoder} =
      emit(encoder, "response.function_call_arguments.done", %{
        "item_id" => tool.id,
        "output_index" => tool.index,
        "arguments" => arguments
      })

    done_item = %{
      "id" => tool.id,
      "type" => "function_call",
      "status" => "completed",
      "name" => tool.name,
      "call_id" => tool.call_id,
      "arguments" => arguments
    }

    {item_done, encoder} =
      emit(encoder, "response.output_item.done", %{
        "output_index" => tool.index,
        "item" => done_item
      })

    {args_done ++ item_done, %{encoder | items: Map.put(encoder.items, tool.index, done_item)}}
  end

  defp ordered_items(items) do
    items
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  ## Terminal frame

  # `max_tokens` really did end the turn, and `response.incomplete` is how the
  # Responses wire says so — the tokens were spent and are reported. Anything
  # else, including an unmapped reason, is a normal completion.
  defp terminal(reason) when reason in [:max_tokens, "max_tokens", :length, "length"],
    do: {"response.incomplete", "incomplete"}

  defp terminal(_reason), do: {"response.completed", "completed"}

  defp put_usage(response, nil), do: response
  defp put_usage(response, usage), do: Map.put(response, "usage", usage)

  defp put_incomplete_details(response, "incomplete", _reason),
    do: Map.put(response, "incomplete_details", %{"reason" => "max_output_tokens"})

  defp put_incomplete_details(response, _status, _reason), do: response

  defp response_object(encoder, status) do
    %{
      "id" => encoder.id,
      "object" => "response",
      "created_at" => encoder.created,
      "status" => status,
      # Translated, so no provider stored it: a client must not chain from it.
      "store" => false,
      "model" => encoder.model
    }
  end

  ## Framing

  # Every frame carries the next `sequence_number`, which is why emitting is
  # the only way to build one — a helper that formatted a frame without
  # advancing the counter would produce a stream that looks right and
  # violates the one ordering rule this dialect actually enforces.
  defp emit(%__MODULE__{seq: seq} = encoder, type, payload) do
    data =
      payload
      |> Map.put("type", type)
      |> Map.put("sequence_number", seq)

    {[frame(type, data)], %{encoder | seq: seq + 1}}
  end

  defp frame(type, data), do: "event: " <> type <> "\ndata: " <> Jason.encode!(data) <> "\n\n"

  defp item_id(encoder, prefix, index) do
    prefix <>
      "_" <> String.replace_prefix(encoder.id, "resp_", "") <> "_" <> Integer.to_string(index)
  end
end
