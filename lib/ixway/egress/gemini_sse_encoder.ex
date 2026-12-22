defmodule Ixway.Egress.GeminiSSEEncoder do
  @moduledoc """
  Synthesizes a Gemini `streamGenerateContent?alt=sse` response from the
  normalized event sequence, for a Gemini client served by a backend that
  does not speak the Gemini wire (ADR-0294).

  The grammar is the flattest of the dialects. Every frame is
  `data: <GenerateContentResponse>` with nothing to open or close: no
  `event:` lines, no opening frame and no terminal sentinel. The **last**
  chunk is the one with a candidate `finishReason` and the `usageMetadata`.
  Two details matter to real clients:

  - **Function calls arrive whole.** Gemini sends one `functionCall` part
    with parsed `args`, never argument fragments. Fragments are buffered per
    call and emitted, in call order, on the final chunk.
  - **The final chunk always carries `finishReason`.** Gemini CLI treats a
    stream that ends without one as invalid and retries it.

  Reasoning is a text part with `thought: true` and no `thoughtSignature`.
  Gemini clients replay thought parts only to Gemini, and no Gemini backend
  is behind this encoder.

  Usage is stated only when observed. The opening chunk and every content
  chunk carry none, and unknown usage is omitted rather than sent as zeros.
  """

  @behaviour Ixway.Egress.StreamEncoder

  alias Ixway.Dialect.Gemini

  defstruct [:id, :model, calls: %{}, order: []]

  @type t :: %__MODULE__{
          id: String.t(),
          model: String.t(),
          calls: %{optional(term()) => %{id: String.t(), name: String.t(), args: iodata()}},
          order: [term()]
        }

  @impl true
  def new(message_id, model) when is_binary(message_id) and is_binary(model),
    do: %__MODULE__{id: message_id, model: model}

  @impl true
  def message_start(%__MODULE__{} = encoder), do: {[], encoder}

  @impl true
  def text_delta(%__MODULE__{} = encoder, text) when is_binary(text) do
    {[chunk(encoder, [%{"text" => text}], %{})], encoder}
  end

  @impl true
  def reasoning_delta(%__MODULE__{} = encoder, text) when is_binary(text) do
    {[chunk(encoder, [%{"text" => text, "thought" => true}], %{})], encoder}
  end

  @impl true
  def tool_call_start(%__MODULE__{} = encoder, key, id, name) do
    if Map.has_key?(encoder.calls, key) do
      {[], encoder}
    else
      call = %{id: id, name: name, args: []}
      {[], %{encoder | calls: Map.put(encoder.calls, key, call), order: encoder.order ++ [key]}}
    end
  end

  @impl true
  def tool_call_delta(%__MODULE__{} = encoder, key, partial_json) when is_binary(partial_json) do
    case encoder.calls do
      %{^key => call} ->
        calls = Map.put(encoder.calls, key, %{call | args: [call.args, partial_json]})
        {[], %{encoder | calls: calls}}

      _unknown ->
        {[], encoder}
    end
  end

  @impl true
  def finish(%__MODULE__{} = encoder, finish_reason, usage) do
    parts = Enum.map(encoder.order, &function_call(Map.fetch!(encoder.calls, &1)))

    extra =
      %{"finishReason" => finish_reason(finish_reason)}
      |> Map.put(:usage, usage_metadata(usage))

    {[chunk(encoder, parts, extra)], %{encoder | calls: %{}, order: []}}
  end

  @impl true
  def error_frame(body), do: Gemini.error_frame(body)

  @doc "A function call as Gemini states it: one part, parsed arguments."
  @spec function_call(%{id: String.t() | nil, name: String.t(), args: iodata() | map()}) :: map()
  def function_call(%{name: name, args: args} = call) do
    %{"name" => name, "args" => decode_args(args)}
    |> then(fn part -> if is_binary(call[:id]), do: Map.put(part, "id", call.id), else: part end)
    |> then(&%{"functionCall" => &1})
  end

  defp decode_args(%{} = args), do: args

  defp decode_args(args) do
    case args |> IO.iodata_to_binary() |> String.trim() do
      "" ->
        %{}

      json ->
        case Jason.decode(json) do
          {:ok, %{} = decoded} -> decoded
          _ -> %{}
        end
    end
  end

  @doc """
  Gemini's `finishReason` for a normalized stop reason. A tool call stops
  with `STOP`, as on Gemini itself.
  """
  @spec finish_reason(atom() | String.t() | nil) :: String.t()
  def finish_reason(reason) when reason in [:length, "length", :max_tokens, "max_tokens"],
    do: "MAX_TOKENS"

  def finish_reason(reason)
      when reason in [:content_filter, "content_filter", :refusal, "refusal"],
      do: "SAFETY"

  def finish_reason(reason) when reason in [:error, "error"], do: "OTHER"
  def finish_reason(_reason), do: "STOP"

  @doc """
  `usageMetadata` from the Anthropic-shaped usage the translation path
  carries (`input_tokens` uncached, cache read and write beside it), or nil
  when nothing was observed. `promptTokenCount` includes cached tokens, as
  Gemini's does.
  """
  @spec usage_metadata(map() | nil) :: map() | nil
  def usage_metadata(nil), do: nil

  def usage_metadata(%{} = usage) do
    read = usage["cache_read_input_tokens"] || 0
    write = usage["cache_creation_input_tokens"] || 0
    prompt = sum([usage["input_tokens"], read, write])
    output = usage["output_tokens"]

    %{}
    |> put_count("promptTokenCount", prompt)
    |> put_count("candidatesTokenCount", output)
    |> put_count("totalTokenCount", sum([prompt, output]))
    |> then(fn map ->
      if read > 0, do: Map.put(map, "cachedContentTokenCount", read), else: map
    end)
  end

  defp sum(counts), do: if(Enum.all?(counts, &(is_integer(&1) and &1 >= 0)), do: Enum.sum(counts))

  defp put_count(map, _key, nil), do: map
  defp put_count(map, key, value), do: Map.put(map, key, value)

  @doc "One `GenerateContentResponse` for a candidate's parts."
  @spec response(t() | %{id: String.t(), model: String.t()}, [map()], map()) :: map()
  def response(%{id: id, model: model}, parts, extra) do
    {usage, candidate_extra} = Map.pop(extra, :usage)

    candidate =
      %{"index" => 0}
      |> Map.merge(candidate_extra)
      |> then(fn candidate ->
        if parts == [],
          do: candidate,
          else: Map.put(candidate, "content", %{"role" => "model", "parts" => parts})
      end)

    %{"candidates" => [candidate], "modelVersion" => model, "responseId" => id}
    |> then(fn body -> if usage, do: Map.put(body, "usageMetadata", usage), else: body end)
  end

  defp chunk(encoder, parts, extra),
    do: "data: " <> Jason.encode!(response(encoder, parts, extra)) <> "\r\n\r\n"
end
