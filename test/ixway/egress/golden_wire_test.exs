defmodule Ixway.Egress.GoldenWireTest do
  @moduledoc """
  Grades the translated path against **real bytes from a real Anthropic-dialect
  server** rather than against hand-written expectations.

  This matters more here than in most suites: `AnthropicSSEEncoder` invents
  structure that has no counterpart in an OpenAI delta stream — block
  boundaries and `index` values — so hand-written expectations only prove the
  encoder agrees with whoever wrote them. The fixtures are the independent
  oracle. See `test/support/fixtures/anthropic_wire/README.md` for provenance.
  """

  use ExUnit.Case, async: true

  alias Ixway.Dialect.Anthropic
  alias Ixway.Dialect.SSE
  alias Ixway.Egress.AnthropicSSEEncoder, as: Encoder

  @dir Path.join([__DIR__, "..", "..", "support", "fixtures", "anthropic_wire"])

  defp fixture(name), do: @dir |> Path.join(name) |> File.read!()

  defp events(binary), do: binary |> SSE.parse_json() |> Enum.reject(&is_nil(&1.json))

  describe "the captured stream is a faithful Anthropic stream" do
    setup do
      %{events: events(fixture("ollama_text_stream.sse"))}
    end

    test "every frame's event name matches its payload type", %{events: events} do
      # If these ever disagree, a client keying off either one sees a different
      # stream than a client keying off the other.
      for %{event: event, json: json} <- events do
        assert event == json["type"]
      end
    end

    test "blocks open and close in order with ascending indices", %{events: events} do
      transitions =
        for %{json: json} <- events,
            json["type"] in ~w(content_block_start content_block_stop),
            do: {json["type"], json["index"]}

      # Two blocks (thinking, then text), each opened and closed exactly once.
      assert transitions == [
               {"content_block_start", 0},
               {"content_block_stop", 0},
               {"content_block_start", 1},
               {"content_block_stop", 1}
             ]
    end

    test "deltas only ever arrive for an open block", %{events: events} do
      final =
        Enum.reduce(events, MapSet.new(), fn %{json: json}, open ->
          case json["type"] do
            "content_block_start" -> MapSet.put(open, json["index"])
            "content_block_stop" -> MapSet.delete(open, json["index"])
            "content_block_delta" -> assert(MapSet.member?(open, json["index"])) && open
            _other -> open
          end
        end)

      assert MapSet.size(final) == 0, "a block was left open at message_stop"
    end
  end

  describe "the encoder reproduces the captured grammar" do
    test "a two-block message emits the same event sequence as the real server" do
      real =
        fixture("ollama_text_stream.sse")
        |> events()
        |> Enum.map(& &1.event)
        |> Enum.dedup()

      # Drive the encoder through the same shape: one block of deltas, then a
      # second block, then finish.
      encoder = Encoder.new("msg_golden", "gemma4:12b")
      {start_frames, encoder} = Encoder.message_start(encoder)
      {a1, encoder} = Encoder.text_delta(encoder, "think")
      {a2, encoder} = Encoder.tool_call_start(encoder, 0, "toolu_1", "do_thing")
      {a3, encoder} = Encoder.tool_call_delta(encoder, 0, ~s({"x":1}))
      {fin, _encoder} = Encoder.finish(encoder, :end_turn, nil)

      ours =
        (start_frames ++ a1 ++ a2 ++ a3 ++ fin)
        |> Enum.join()
        |> events()
        |> Enum.map(& &1.event)
        |> Enum.dedup()

      assert ours == real
    end

    test "encoder frames parse under the same SSE reader as the real bytes" do
      # A frame the project's own reader cannot parse is not a frame.
      {frames, _encoder} = Encoder.message_start(Encoder.new("msg_1", "m"))

      assert [%{event: "message_start", json: %{"type" => "message_start"}}] =
               frames |> Enum.join() |> events()
    end
  end

  describe "usage extraction against real bytes" do
    test "last-wins picks the corrected input_tokens, not the first one" do
      stream = fixture("ollama_text_stream.sse")

      # The real capture reports input_tokens 10 in message_start and 23 in
      # message_delta. Taking the first would under-bill every request on this
      # engine; no hand-written fixture would have included the discrepancy.
      first =
        stream
        |> events()
        |> Enum.find_value(fn %{json: json} ->
          get_in(json, ["message", "usage", "input_tokens"])
        end)

      last =
        stream
        |> events()
        |> Enum.reverse()
        |> Enum.find_value(fn %{json: json} -> get_in(json, ["usage", "input_tokens"]) end)

      assert first != last, "fixture no longer exercises the mid-stream usage correction"

      {usage, verbatim} = Anthropic.extract_usage(true, 200, stream)

      # Pinned to the captured values: 10 in message_start, corrected to 23.
      assert first == 10
      assert last == 23
      assert usage["input_tokens"] == 23
      assert usage["output_tokens"] == 59
      # Anthropic excludes cached tokens from input_tokens.
      assert usage["input_includes_cached"] == false
      # The verbatim block is what is kept for re-derivation, so assert it
      # carries the provider's own field names rather than merely being a map.
      # Verbatim means the provider's own keys and values, untouched — this
      # engine reports no cache fields at all and that absence is itself data.
      assert verbatim == %{"input_tokens" => 23, "output_tokens" => 59}
    end

    test "a non-streaming capture yields the same normalized shape" do
      {usage, _verbatim} =
        Anthropic.extract_usage(false, 200, fixture("ollama_message.json"))

      assert usage["input_tokens"] == 23
      assert usage["output_tokens"] == 48
      assert usage["input_includes_cached"] == false
    end

    test "an error body carries no usage rather than zeros" do
      # Absence must stay distinguishable from a measured zero, or the
      # observation plane settles a trusted $0.
      assert {nil, nil} =
               Anthropic.extract_usage(
                 false,
                 404,
                 fixture("ollama_model_not_found.json")
               )
    end
  end
end
