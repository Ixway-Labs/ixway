defmodule Ixway.Egress.OpenAIChunkEncoder do
  @moduledoc """
  Synthesizes an OpenAI Chat Completions **streaming** response from the flat
  normalized event sequence — the mirror of `Ixway.Egress.AnthropicSSEEncoder`,
  used when an OpenAI-dialect client is served by an Anthropic-dialect backend.

  Where the Anthropic encoder has the hard job (inventing block boundaries and
  indices that do not exist upstream), this one has the opposite job: it must
  *discard* structure. Anthropic streams a tree of content blocks; OpenAI
  expects a flat list of deltas on `choices[0].delta`, so block boundaries are
  simply not represented and only the content survives.

  Two details are easy to get wrong and both break real clients:

  - **The stream terminates with a literal `data: [DONE]` sentinel.** Unlike
    the Anthropic grammar, where `message_stop` is a normal typed event, every
    OpenAI SDK loops until it sees this exact line. Omitting it hangs the
    client until its own timeout rather than failing fast.
  - **Frames carry no `event:` line.** OpenAI SSE is `data:`-only; an `event:`
    line is tolerated by some parsers and rejected by others.

  ## Tool calls

  OpenAI correlates parallel tool calls by a `choices[0].delta.tool_calls[].index`
  that must be dense and ascending from 0 within the message. Upstream keys are
  whatever the normalized stream used, so `tool_slots` maps each key to the
  next free slot on first sight and reuses it for every later fragment. Only
  the first frame for a slot carries `id`, `type` and `name`; later ones carry
  `arguments` alone, which is what the OpenAI wire does and what clients that
  accumulate fragments expect.

  ## Usage (UNPRICED, never a silent $0)

  Usage is emitted, when known, in a final chunk with an **empty `choices`
  list** — the shape produced by `stream_options.include_usage`. When it was
  never observed the chunk is omitted entirely rather than sent with zeros, so
  that absence stays distinguishable from a measured zero and the observation
  plane records NULL instead of settling a trusted $0.
  """

  @behaviour Ixway.Egress.StreamEncoder

  defstruct [:id, :model, :created, next_slot: 0, tool_slots: %{}]

  @type t :: %__MODULE__{
          id: String.t(),
          model: String.t(),
          created: integer(),
          next_slot: non_neg_integer(),
          tool_slots: %{optional(term()) => non_neg_integer()}
        }

  @done "data: [DONE]\n\n"

  @doc "The literal terminator every OpenAI SDK loops until it sees."
  @spec done_sentinel() :: binary()
  def done_sentinel, do: @done

  @impl true
  @spec new(message_id :: String.t(), model :: String.t()) :: t()
  def new(message_id, model) when is_binary(message_id) and is_binary(model) do
    %__MODULE__{id: message_id, model: model, created: System.system_time(:second)}
  end

  @doc """
  The opening chunk, carrying `delta.role` and nothing else — the shape a real
  OpenAI stream opens with. No usage keys appear here at all (unlike the
  Anthropic grammar, which carries nulls), because the OpenAI wire simply has
  no usage field on a content chunk.
  """
  @impl true
  @spec message_start(t()) :: {[binary()], t()}
  def message_start(%__MODULE__{} = encoder) do
    {[chunk(encoder, %{"role" => "assistant"})], encoder}
  end

  @impl true
  @spec text_delta(t(), text :: String.t()) :: {[binary()], t()}
  def text_delta(%__MODULE__{} = encoder, text) when is_binary(text) do
    {[chunk(encoder, %{"content" => text})], encoder}
  end

  @doc """
  A reasoning delta as `delta.reasoning_content` — the field LiteLLM, vLLM
  and DeepSeek emit, and one a client that does not know it ignores.
  """
  @impl true
  @spec reasoning_delta(t(), text :: String.t()) :: {[binary()], t()}
  def reasoning_delta(%__MODULE__{} = encoder, text) when is_binary(text) do
    {[chunk(encoder, %{"reasoning_content" => text})], encoder}
  end

  @impl true
  @spec tool_call_start(t(), term(), id :: String.t(), name :: String.t()) :: {[binary()], t()}
  def tool_call_start(%__MODULE__{} = encoder, key, id, name)
      when is_binary(id) and is_binary(name) do
    {slot, encoder} = slot_for(encoder, key)

    delta = %{
      "tool_calls" => [
        %{
          "index" => slot,
          "id" => id,
          "type" => "function",
          "function" => %{"name" => name, "arguments" => ""}
        }
      ]
    }

    {[chunk(encoder, delta)], encoder}
  end

  @impl true
  @spec tool_call_delta(t(), term(), partial_json :: String.t()) :: {[binary()], t()}
  def tool_call_delta(%__MODULE__{tool_slots: slots} = encoder, key, partial_json)
      when is_binary(partial_json) do
    case slots do
      %{^key => slot} ->
        delta = %{
          "tool_calls" => [%{"index" => slot, "function" => %{"arguments" => partial_json}}]
        }

        {[chunk(encoder, delta)], encoder}

      _slots ->
        # An orphan fragment: inventing a slot would corrupt the client's
        # accumulation for a call it never saw opened.
        {[], encoder}
    end
  end

  @doc """
  The closing chunks: an empty delta carrying `finish_reason`, the usage chunk
  when usage was observed, and the `[DONE]` sentinel.

  There is nothing to close first — a flat delta list has no open containers,
  which is the whole structural difference from the Anthropic grammar.
  """
  @impl true
  @spec finish(t(), finish_reason :: atom() | String.t() | nil, usage :: map() | nil) ::
          {[binary()], t()}
  def finish(%__MODULE__{} = encoder, finish_reason, usage)
      when is_map(usage) or is_nil(usage) do
    final = chunk(encoder, %{}, finish_reason(finish_reason))

    usage_chunks =
      if usage do
        [
          frame(%{
            "id" => encoder.id,
            "object" => "chat.completion.chunk",
            "created" => encoder.created,
            "model" => encoder.model,
            "choices" => [],
            "usage" => usage
          })
        ]
      else
        []
      end

    {[final] ++ usage_chunks ++ [@done], encoder}
  end

  @doc """
  An in-band error. OpenAI has no typed error event mid-stream, so the error
  object rides in a `data:` frame and the stream ends **without** `[DONE]` —
  the absence of the sentinel is how a client tells a failed stream from a
  complete one.
  """
  @impl true
  @spec error_frame(body :: map()) :: binary()
  def error_frame(%{} = body), do: frame(body)

  @doc """
  Maps a normalized finish reason onto OpenAI's vocabulary: end_turn → stop,
  max_tokens → length, tool_use → tool_calls, refusal → content_filter.
  Accepts OpenAI's own spellings unchanged, since the normalized stream may
  already carry them. Unknown reasons degrade to `stop`.
  """
  @spec finish_reason(atom() | String.t() | nil) :: String.t()
  def finish_reason(reason) when reason in [:end_turn, "end_turn", :stop, "stop"], do: "stop"

  def finish_reason(reason) when reason in [:max_tokens, "max_tokens", :length, "length"],
    do: "length"

  def finish_reason(reason) when reason in [:tool_use, "tool_use", :tool_calls, "tool_calls"],
    do: "tool_calls"

  def finish_reason(reason)
      when reason in [:refusal, "refusal", :content_filter, "content_filter"],
      do: "content_filter"

  def finish_reason(_reason), do: "stop"

  defp slot_for(%__MODULE__{tool_slots: slots} = encoder, key) do
    case slots do
      %{^key => slot} ->
        {slot, encoder}

      _slots ->
        slot = encoder.next_slot
        {slot, %{encoder | tool_slots: Map.put(slots, key, slot), next_slot: slot + 1}}
    end
  end

  defp chunk(encoder, delta, finish_reason \\ nil) do
    frame(%{
      "id" => encoder.id,
      "object" => "chat.completion.chunk",
      "created" => encoder.created,
      "model" => encoder.model,
      "choices" => [%{"index" => 0, "delta" => delta, "finish_reason" => finish_reason}]
    })
  end

  defp frame(data), do: "data: " <> Jason.encode!(data) <> "\n\n"
end
