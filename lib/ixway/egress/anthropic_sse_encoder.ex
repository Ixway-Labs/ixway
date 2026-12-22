defmodule Ixway.Egress.AnthropicSSEEncoder do
  @moduledoc """
  The Anthropic-SSE response encoder (docs/architecture.md): a stateful —
  struct-carried, processless — encoder that synthesizes the Anthropic
  streaming grammar from a flat normalized event sequence. This is the
  deepest structural gap of the translation direction: block boundaries and
  `index` values do not exist in an OpenAI delta stream and have to be
  invented here.

  Every function returns `{frames, encoder}` where each frame is exactly
  `event: <type>\\ndata: <json>\\n\\n`. The caller relays frames as produced
  and keeps the returned encoder for the next event.

  Grammar produced: `message_start` → per block `content_block_start` /
  N × `content_block_delta` / `content_block_stop` → `message_delta` (mapped
  `stop_reason`, plus usage when known) → `message_stop`. Invented block
  indices increment monotonically from 0.

  ## Tool-call correlation

  OpenAI streams parallel tool calls interleaved, correlated only by their
  `index` field, so the encoder keeps one open block *per upstream tool-call
  key* (`tool_blocks`), each mapped to its own invented Anthropic block
  index. Interleaved `input_json_delta` fragments therefore route to the
  block they belong to instead of whichever block happened to be open.
  Starting a tool call closes the open text block (OpenAI text precedes tool
  calls); text arriving later simply opens a new text block. `finish/3`
  closes every block still open.

  ## Thinking (ADR-0197)

  A reasoning delta opens a `thinking` block, closing an open text block
  first, and the next text or tool call closes it. A real thinking block ends
  with a `signature_delta` the API verifies when the client replays the
  block; ixway cannot mint one, so it sends
  `Ixway.Egress.TranslatedReasoning.marker/0`, and the passthrough relay
  removes any block carrying it before a provider sees it.

  ## Usage timing (UNPRICED, never a silent $0)

  An OpenAI-dialect upstream reports usage only in its final chunk (and only
  because the egress wrapper injects `stream_options.include_usage`),
  so `message_start` necessarily goes out before any counts are known: it
  carries the usage *keys* clients dereference, with `null` values — never
  fabricated integer zeros, which the observation plane would settle as a
  trusted $0 row. The authoritative cumulative counts travel in
  `message_delta` when the upstream reported them; when it never did, the
  `usage` object is omitted from `message_delta` entirely so that absence
  stays distinguishable from a real zero and `extract_usage` in
  `Ixway.Dialect.Anthropic` (last-wins per field) yields NULLs.
  """

  @behaviour Ixway.Egress.StreamEncoder

  alias Ixway.Egress.TranslatedReasoning

  defstruct [
    :message_id,
    :model,
    next_index: 0,
    text_block: nil,
    thinking_block: nil,
    tool_blocks: %{}
  ]

  @typedoc "The upstream correlation key of a tool call: its index (or id)."
  @type tool_key :: term()

  @type t :: %__MODULE__{
          message_id: String.t(),
          model: String.t(),
          next_index: non_neg_integer(),
          text_block: nil | non_neg_integer(),
          thinking_block: nil | non_neg_integer(),
          tool_blocks: %{optional(tool_key()) => non_neg_integer()}
        }

  @doc "Builds an encoder for one message. `model` is echoed in `message_start`."
  @spec new(message_id :: String.t(), model :: String.t()) :: t()
  def new(message_id, model) when is_binary(message_id) and is_binary(model) do
    %__MODULE__{message_id: message_id, model: model}
  end

  @doc """
  The opening frame. Usage values are `null` by design — counts are unknown
  until the upstream's final chunk, and fabricated zeros would price as a
  trusted $0 (see the moduledoc). Real counts arrive in `message_delta`.
  """
  @spec message_start(encoder :: t()) :: {frames :: [binary()], t()}
  def message_start(%__MODULE__{} = encoder) do
    data = %{
      "type" => "message_start",
      "message" => %{
        "id" => encoder.message_id,
        "type" => "message",
        "role" => "assistant",
        "content" => [],
        "model" => encoder.model,
        "stop_reason" => nil,
        "stop_sequence" => nil,
        "usage" => %{"input_tokens" => nil, "output_tokens" => nil}
      }
    }

    {[frame("message_start", data)], encoder}
  end

  @doc """
  A text delta. Opens a text block when one is not already open; open
  tool_use blocks are left open — their fragments may still be in flight.
  """
  @spec text_delta(encoder :: t(), text :: String.t()) :: {frames :: [binary()], t()}
  def text_delta(%__MODULE__{thinking_block: index} = encoder, text)
      when is_integer(index) and is_binary(text) do
    {stop_frames, encoder} = close_thinking_block(encoder)
    {frames, encoder} = text_delta(encoder, text)
    {stop_frames ++ frames, encoder}
  end

  def text_delta(%__MODULE__{text_block: index} = encoder, text)
      when is_integer(index) and is_binary(text) do
    {[text_delta_frame(index, text)], encoder}
  end

  def text_delta(%__MODULE__{} = encoder, text) when is_binary(text) do
    index = encoder.next_index

    start_frame =
      frame("content_block_start", %{
        "type" => "content_block_start",
        "index" => index,
        "content_block" => %{"type" => "text", "text" => ""}
      })

    frames = [start_frame, text_delta_frame(index, text)]
    {frames, %{encoder | text_block: index, next_index: index + 1}}
  end

  @doc """
  A reasoning delta, as a `thinking_delta`. Opens a `thinking` block when one
  is not already open, closing an open text block first.
  """
  @spec reasoning_delta(encoder :: t(), text :: String.t()) :: {frames :: [binary()], t()}
  def reasoning_delta(%__MODULE__{thinking_block: index} = encoder, text)
      when is_integer(index) and is_binary(text) do
    {[thinking_delta_frame(index, text)], encoder}
  end

  def reasoning_delta(%__MODULE__{} = encoder, text) when is_binary(text) do
    {stop_frames, encoder} = close_text_block(encoder)
    index = encoder.next_index

    start_frame =
      frame("content_block_start", %{
        "type" => "content_block_start",
        "index" => index,
        "content_block" => %{"type" => "thinking", "thinking" => "", "signature" => ""}
      })

    frames = stop_frames ++ [start_frame, thinking_delta_frame(index, text)]
    {frames, %{encoder | thinking_block: index, next_index: index + 1}}
  end

  @doc """
  Opens a `tool_use` block for the upstream tool call identified by `key`
  (OpenAI's `index` — the only correlation key — or the call id).
  Closes the open text block; other tool blocks stay open so parallel calls
  keep their own `input_json_delta` streams. The block opens with an empty
  `input` — arguments stream separately, matching how Anthropic itself
  streams tool calls.
  """
  @spec tool_call_start(encoder :: t(), key :: tool_key(), id :: String.t(), name :: String.t()) ::
          {frames :: [binary()], t()}
  def tool_call_start(%__MODULE__{} = encoder, key, id, name)
      when is_binary(id) and is_binary(name) do
    {thinking_stop_frames, encoder} = close_thinking_block(encoder)
    {text_stop_frames, encoder} = close_text_block(encoder)
    # A duplicate start for the same key closes the stale block first.
    {stale_stop_frames, encoder} = close_tool_block(encoder, key)
    index = encoder.next_index

    start_frame =
      frame("content_block_start", %{
        "type" => "content_block_start",
        "index" => index,
        "content_block" => %{"type" => "tool_use", "id" => id, "name" => name, "input" => %{}}
      })

    frames = thinking_stop_frames ++ text_stop_frames ++ stale_stop_frames ++ [start_frame]

    {frames,
     %{
       encoder
       | tool_blocks: Map.put(encoder.tool_blocks, key, index),
         next_index: index + 1
     }}
  end

  @doc """
  An `input_json_delta` fragment for the tool block opened under `key`.
  Fragments whose key has no open block are dropped — the flat OpenAI stream
  can produce orphans and an invented index would corrupt the client's block
  bookkeeping.
  """
  @spec tool_call_delta(encoder :: t(), key :: tool_key(), partial_json :: String.t()) ::
          {frames :: [binary()], t()}
  def tool_call_delta(%__MODULE__{tool_blocks: tool_blocks} = encoder, key, partial_json)
      when is_binary(partial_json) do
    case tool_blocks do
      %{^key => index} ->
        data = %{
          "type" => "content_block_delta",
          "index" => index,
          "delta" => %{"type" => "input_json_delta", "partial_json" => partial_json}
        }

        {[frame("content_block_delta", data)], encoder}

      _tool_blocks ->
        {[], encoder}
    end
  end

  @doc """
  Closes every open block (ascending index order), then emits
  `message_delta` — the mapped `stop_reason`, plus the full cumulative usage
  when one was observed — and `message_stop`. A `nil` usage omits the
  `usage` object entirely: absence must stay distinguishable from a real
  zero.
  """
  @spec finish(encoder :: t(), finish_reason :: atom() | String.t() | nil, usage :: map() | nil) ::
          {frames :: [binary()], t()}
  def finish(%__MODULE__{} = encoder, finish_reason, usage)
      when is_map(usage) or is_nil(usage) do
    {stop_frames, encoder} = close_all_blocks(encoder)

    delta_data = %{
      "type" => "message_delta",
      "delta" => %{"stop_reason" => stop_reason(finish_reason), "stop_sequence" => nil}
    }

    delta_data = if usage, do: Map.put(delta_data, "usage", usage), else: delta_data
    delta_frame = frame("message_delta", delta_data)

    {stop_frames ++ [delta_frame, frame("message_stop", %{"type" => "message_stop"})], encoder}
  end

  @doc """
  An in-band error frame: once 200 + SSE has begun the status cannot
  change, so upstream failures travel as `event: error` — with no
  `message_stop` after, which is how the observation plane recognizes the
  interruption.
  """
  @spec error_frame(body :: map()) :: binary()
  def error_frame(%{} = body), do: frame("error", body)

  @doc """
  Maps an OpenAI/ReqLLM finish reason onto an Anthropic `stop_reason`:
  stop → end_turn, length → max_tokens, tool_calls → tool_use,
  content_filter → refusal. Unknown reasons degrade to end_turn.
  """
  @spec stop_reason(finish_reason :: atom() | String.t() | nil) :: String.t()
  def stop_reason(reason) when reason in [:stop, "stop"], do: "end_turn"
  def stop_reason(reason) when reason in [:length, "length"], do: "max_tokens"
  def stop_reason(reason) when reason in [:tool_calls, "tool_calls"], do: "tool_use"
  def stop_reason(reason) when reason in [:content_filter, "content_filter"], do: "refusal"
  def stop_reason(_reason), do: "end_turn"

  @doc "One SSE frame, exactly `event: <type>\\ndata: <json>\\n\\n`."
  @spec frame(event :: String.t(), data :: map()) :: binary()
  def frame(event, data) when is_binary(event) and is_map(data) do
    "event: " <> event <> "\ndata: " <> Jason.encode!(data) <> "\n\n"
  end

  defp text_delta_frame(index, text) do
    frame("content_block_delta", %{
      "type" => "content_block_delta",
      "index" => index,
      "delta" => %{"type" => "text_delta", "text" => text}
    })
  end

  defp thinking_delta_frame(index, text) do
    frame("content_block_delta", %{
      "type" => "content_block_delta",
      "index" => index,
      "delta" => %{"type" => "thinking_delta", "thinking" => text}
    })
  end

  defp block_stop_frame(index) do
    frame("content_block_stop", %{"type" => "content_block_stop", "index" => index})
  end

  defp close_text_block(%__MODULE__{text_block: nil} = encoder), do: {[], encoder}

  defp close_text_block(%__MODULE__{text_block: index} = encoder) do
    {[block_stop_frame(index)], %{encoder | text_block: nil}}
  end

  # A thinking block ends with its signature, as the API's own do.
  defp close_thinking_block(%__MODULE__{thinking_block: nil} = encoder), do: {[], encoder}

  defp close_thinking_block(%__MODULE__{thinking_block: index} = encoder) do
    signature =
      frame("content_block_delta", %{
        "type" => "content_block_delta",
        "index" => index,
        "delta" => %{"type" => "signature_delta", "signature" => TranslatedReasoning.marker()}
      })

    {[signature, block_stop_frame(index)], %{encoder | thinking_block: nil}}
  end

  defp close_tool_block(%__MODULE__{tool_blocks: tool_blocks} = encoder, key) do
    case tool_blocks do
      %{^key => index} ->
        {[block_stop_frame(index)], %{encoder | tool_blocks: Map.delete(tool_blocks, key)}}

      _tool_blocks ->
        {[], encoder}
    end
  end

  defp close_all_blocks(%__MODULE__{} = encoder) do
    {thinking_stop_frames, encoder} = close_thinking_block(encoder)

    indices =
      Enum.sort(List.wrap(encoder.text_block) ++ Map.values(encoder.tool_blocks))

    {thinking_stop_frames ++ Enum.map(indices, &block_stop_frame/1),
     %{encoder | text_block: nil, tool_blocks: %{}}}
  end
end
