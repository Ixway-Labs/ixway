defmodule Ixway.Observe.Replay.Gemini do
  @moduledoc """
  Gemini `GenerateContentResponse` assembly, from a buffered body, an SSE
  event list, or a JSON-array stream (ADR-0294).

  Each chunk carries a slice of candidate 0's parts. The parts are
  concatenated in order and projected through
  `Ixway.Dialect.Gemini.response_blocks/1`, which is the projection the
  next request's history walks. A response block and its replayed copy
  therefore hash the same, which is what lets the next turn claim this
  turn's output (the ADR-0113 parity, on the Gemini wire). The last chunk
  carries the `finishReason`.
  """

  alias Ixway.Dialect.Gemini
  alias Ixway.Observe.Replay.{Response, Served}

  @doc "Assembles recorded Gemini chunks while preserving interruption and streaming state."
  @spec from_chunks(chunks :: [map()], streamed :: boolean()) :: Response.t()
  def from_chunks([], streamed), do: %Response{interrupted: true, streamed: streamed}

  def from_chunks(chunks, streamed) do
    candidates = Enum.map(chunks, &first_candidate/1)
    parts = Enum.flat_map(candidates, &candidate_parts/1)
    finish = candidates |> Enum.map(& &1["finishReason"]) |> Enum.reject(&is_nil/1) |> List.last()

    # Every chunk names `modelVersion` and `responseId`; the last chunk that
    # does wins, so a stream cut before its final chunk still says what
    # served it (ADR-0295).
    Enum.reduce(
      chunks,
      %Response{
        role: "assistant",
        stop_reason: finish,
        blocks: Gemini.response_blocks(parts),
        interrupted: is_nil(finish) and not blocked?(chunks),
        streamed: streamed
      },
      &Served.put_gemini(&2, &1)
    )
  end

  @doc "Reconstructs a streamed Gemini response from recorded events."
  @spec from_events(events :: [Ixway.Dialect.SSE.json_event()]) :: Response.t()
  def from_events(events) do
    events |> Enum.map(& &1.json) |> Enum.filter(&is_map/1) |> from_chunks(true)
  end

  @doc "Decodes a buffered Gemini body and assembles its response chunks."
  @spec from_body(body :: binary(), streamed :: boolean()) :: Response.t()
  def from_body(body, streamed), do: body |> Gemini.chunks() |> from_chunks(streamed)

  defp first_candidate(%{"candidates" => [%{} = candidate | _]}), do: candidate
  defp first_candidate(_chunk), do: %{}

  defp candidate_parts(%{"content" => %{"parts" => parts}}) when is_list(parts), do: parts
  defp candidate_parts(_candidate), do: []

  defp blocked?(chunks),
    do: Enum.any?(chunks, &is_binary(get_in(&1, ["promptFeedback", "blockReason"])))
end
