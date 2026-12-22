defmodule Ixway.Egress.StreamEnd do
  @moduledoc """
  How a streamed response ends, per ingress dialect: the terminal frame each
  dialect promises, the in-band error that stands in for one, and the frame
  the gateway writes when the upstream delivered neither (ADR-0173).

  Two readers share this so they cannot disagree. Settlement asks
  `terminated?/2` to price a stream that ended short as interrupted
  (ADR-0025 is why the Responses check reads the whole body), and both
  egress paths ask it at the end of a relay to decide whether the client
  was ever told the turn is over. A stream that reached the client with a
  200 and then simply stopped — the upstream closed early, dropped the
  connection, or was cancelled — is indistinguishable, to the client, from
  a model that answered nothing. `cut_frame/2` is what the
  gateway writes in that case: the dialect's own in-band error shape,
  which every harness already parses, and no terminal sentinel after it.

  Where a dialect's terminator can sit is a property of the dialect.
  Anthropic's `message_stop` and OpenAI's `data: [DONE]` are the last few
  bytes, so a fixed tail suffices. Responses is not like that: its terminal
  frame echoes the *entire* assembled response, so `response.completed`
  routinely lands tens of kilobytes from the end and a tail sniff would price
  every completed Codex turn as waste.
  """

  alias Ixway.Dialect.{Gemini, SSE}
  alias Ixway.Egress.{AnthropicSSEEncoder, OpenAIChunkEncoder, ResponsesSSEEncoder}

  @type dialect :: :anthropic | :openai_chat | :openai_completions | :responses | :gemini

  @tail_bytes 2048

  @cut_message "the upstream ended the stream before its terminal event; the response is incomplete"

  @restart_message "the gateway is restarting and ended this response before it finished; " <>
                     "retry the request"

  @doc "Whether the body carries the dialect's terminal frame."
  @spec terminated?(dialect(), body :: binary()) :: boolean()
  # Gemini has no sentinel: its last chunk carries a `finishReason`
  # (ADR-0294), and an array stream ends with its `]`.
  def terminated?(:gemini, body) when is_binary(body), do: Gemini.terminated?(body)

  def terminated?(dialect, body) when is_binary(body) do
    names = terminal_values(dialect)
    SSE.any_complete?(window(dialect, body), names, &terminal?(dialect, &1, names))
  end

  defp terminal?(dialect, %{data: data}, _) when dialect in [:openai_chat, :openai_completions],
    do: data == "[DONE]"

  defp terminal?(:anthropic, %{event: nil, data: data}, _),
    do: match?({:ok, %{"type" => "message_stop"}}, Jason.decode(data))

  defp terminal?(_, %{event: event}, names), do: event in names

  defp terminal_values(:responses), do: ~w(response.completed response.incomplete response.failed)
  defp terminal_values(:anthropic), do: ["message_stop"]
  defp terminal_values(_openai), do: ["[DONE]"]

  @doc "Whether a complete SSE event carries the dialect's in-band error."
  @spec error_event?(dialect(), binary()) :: boolean()
  def error_event?(:gemini, body), do: Gemini.error_event?(body)

  def error_event?(dialect, body) when dialect in [:anthropic, :responses] do
    names = if dialect == :responses, do: ["error", "response.failed"], else: ["error"]
    SSE.any_complete?(window(dialect, body), names, &(&1.event in names))
  end

  def error_event?(dialect, body) when dialect in [:openai_chat, :openai_completions] do
    SSE.any_complete?(window(dialect, body), [~s("error")], fn event ->
      match?({:ok, %{"error" => _}}, Jason.decode(event.data))
    end)
  end

  @doc "The slice of the body in which the dialect's terminator can sit."
  @spec window(dialect(), body :: binary()) :: binary()
  def window(:responses, body), do: body
  def window(_dialect, body), do: SSE.event_tail(body, @tail_bytes)

  @doc "The sentence the cut frame carries."
  @spec cut_message() :: String.t()
  def cut_message, do: @cut_message

  @doc """
  The in-band frame for a stream the upstream ended without its terminal
  event: the dialect's `api_error` envelope, in the dialect's error frame,
  with no terminal sentinel after it.
  """
  @spec cut_frame(dialect(), message :: String.t()) :: binary()
  def cut_frame(dialect, message) when is_binary(message) do
    {_status, body} = Ixway.Dialect.module!(dialect).error_body(:api_error, message, nil)
    frame(dialect, body)
  end

  @doc "The sentence a drain-deadline refusal or frame carries."
  @spec restart_message() :: String.t()
  def restart_message, do: @restart_message

  @doc "The reason and envelope for a gateway-owned cancellation, without attributing it upstream."
  @spec cancellation_reason(reason :: term()) ::
          :authority_revoked | :request_deadline | :authority_unavailable | :gateway_draining
  def cancellation_reason(reason)
      when reason in [:authority_revoked, :request_deadline, :authority_unavailable],
      do: reason

  def cancellation_reason(_), do: :gateway_draining

  @doc "Maps a gateway cancellation to its client-visible error kind and message."
  @spec cancellation_error(reason :: term()) ::
          {:permission_error | :api_error | :overloaded_error, String.t()}
  def cancellation_error(:authority_revoked),
    do:
      {:permission_error,
       "Request authority was revoked. Sign in or obtain a currently authorized credential."}

  def cancellation_error(:request_deadline),
    do: {:api_error, "The request reached this installation's total execution deadline."}

  def cancellation_error(:authority_unavailable),
    do:
      {:overloaded_error,
       "Request authority restarted. Retry when current authority is available."}

  def cancellation_error(_), do: {:overloaded_error, restart_message()}

  @doc "Encodes the cancellation for the dialect of an already committed stream."
  @spec cancellation_frame(dialect :: dialect(), reason :: term()) :: binary()
  def cancellation_frame(dialect, reason) do
    {type, message} = cancellation_error(reason)
    {_status, body} = Ixway.Dialect.module!(dialect).error_body(type, message, nil)
    frame(dialect, body)
  end

  @doc "A dialect's error frame around an already-shaped error body."
  @spec frame(dialect(), body :: map()) :: binary()
  def frame(:anthropic, body), do: AnthropicSSEEncoder.error_frame(body)
  def frame(:responses, body), do: ResponsesSSEEncoder.error_frame(body)
  def frame(:gemini, body), do: Gemini.error_frame(body)

  def frame(dialect, body) when dialect in [:openai_chat, :openai_completions],
    do: OpenAIChunkEncoder.error_frame(body)
end
