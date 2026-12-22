defmodule Ixway.Egress.StreamEncoder do
  @moduledoc """
  What the translation path needs from a streaming response encoder, so the
  event loop in `Ixway.Egress.ReqLLM` can drive either wire format.

  The loop consumes one normalized event stream and must emit whichever
  dialect the *client* speaks, which is not necessarily the one the backend
  speaks. Without this seam every event clause names a concrete encoder, and
  adding a second output dialect means editing every clause — the shape that
  made the reverse translation direction unbuildable in the first place.

  Encoders are **processless and struct-carried**: every callback returns
  `{frames, encoder}` and the caller threads the encoder through. That keeps
  per-request stream state off the process dictionary and out of a GenServer,
  which matters on a hot path serving many concurrent streams.

  Implementations differ more than the shared callbacks suggest. Anthropic's
  grammar is a tree — blocks open, receive deltas, and close, with indices the
  encoder must invent — while OpenAI's is a flat delta list terminated by a
  `[DONE]` sentinel. `tool_call_start/4` therefore closes an open text block
  for one and is nearly free for the other.
  """

  @typedoc "Opaque per-message encoder state."
  @type t :: struct()

  @typedoc """
  The upstream correlation key for a tool call. OpenAI's `index` is the only
  key that survives interleaved parallel calls; the
  id rides only on the first fragment.
  """
  @type tool_key :: term()

  @typedoc "Ready-to-relay SSE bytes."
  @type frames :: [binary()]

  @doc "Builds an encoder for one message. `model` is echoed to the client."
  @callback new(message_id :: String.t(), model :: String.t()) :: t()

  @doc """
  The opening frame(s), emitted once before any content.

  Usage counts are unknown at this point and must not be fabricated as zeros —
  the observation plane would settle a fabricated zero as a trusted $0.
  """
  @callback message_start(t()) :: {frames(), t()}

  @doc "A text delta, opening whatever container the dialect requires."
  @callback text_delta(t(), text :: String.t()) :: {frames(), t()}

  @doc """
  A reasoning delta, in the dialect's own reasoning container. Whether the
  client sees reasoning at all is the caller's decision
  (`Ixway.Egress.TranslatedReasoning.visible?/2`); a container that carries a
  provider credential carries `TranslatedReasoning.marker/0` in its place.
  """
  @callback reasoning_delta(t(), text :: String.t()) :: {frames(), t()}

  @doc "Opens a tool call correlated by `key`."
  @callback tool_call_start(t(), tool_key(), id :: String.t(), name :: String.t()) ::
              {frames(), t()}

  @doc """
  A partial-JSON argument fragment for the tool call opened under `key`.
  Fragments whose key has no open call are dropped rather than guessed at.
  """
  @callback tool_call_delta(t(), tool_key(), partial_json :: String.t()) :: {frames(), t()}

  @doc """
  Closes the message: any open containers, the mapped stop reason, and usage
  when it was observed.

  A `nil` usage must omit the usage object rather than emit zeros, so that
  absence stays distinguishable from a measured zero.
  """
  @callback finish(t(), finish_reason :: atom() | String.t() | nil, usage :: map() | nil) ::
              {frames(), t()}

  @doc """
  An in-band error frame. Once a 200 and the first bytes have gone out the
  status cannot change, so upstream failures travel inside the stream.
  """
  @callback error_frame(body :: map()) :: binary()

  @doc "The encoder module for a given ingress dialect."
  @spec for_dialect(atom()) :: module()
  def for_dialect(:anthropic), do: Ixway.Egress.AnthropicSSEEncoder
  def for_dialect(:openai_chat), do: Ixway.Egress.OpenAIChunkEncoder
  def for_dialect(:responses), do: Ixway.Egress.ResponsesSSEEncoder
  def for_dialect(:gemini), do: Ixway.Egress.GeminiSSEEncoder
end
