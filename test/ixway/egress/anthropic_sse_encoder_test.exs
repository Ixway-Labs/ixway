defmodule Ixway.Egress.AnthropicSSEEncoderTest do
  # Pure struct-in, frames-out — safe async.
  use ExUnit.Case, async: true

  alias Ixway.Dialect.Anthropic
  alias Ixway.Egress.AnthropicSSEEncoder, as: Encoder
  alias Ixway.Egress.TranslatedReasoning

  @usage %{
    "input_tokens" => 40,
    "cache_read_input_tokens" => 60,
    "cache_creation_input_tokens" => 0,
    "output_tokens" => 9
  }

  defp decode(frame) do
    assert [_match, event, data] = Regex.run(~r/\Aevent: (\S+)\ndata: (.+)\n\n\z/s, frame)
    {event, Jason.decode!(data)}
  end

  defp run(encoder, steps) do
    {frames, encoder} =
      Enum.reduce(steps, {[], encoder}, fn step, {frames, encoder} ->
        {new_frames, encoder} = step.(encoder)
        {frames ++ new_frames, encoder}
      end)

    {Enum.map(frames, &decode/1), encoder}
  end

  describe "frame wire format" do
    test "frames are exactly `event: <type>\\ndata: <json>\\n\\n`" do
      {[frame], _encoder} = Encoder.message_start(Encoder.new("msg_1", "m"))

      assert String.starts_with?(frame, "event: message_start\ndata: {")
      assert String.ends_with?(frame, "}\n\n")
      # Exactly one event line, one data line, and the blank-line terminator.
      assert [_event_line, _data_line, "", ""] = String.split(frame, "\n")
    end

    test "message_stop is a complete minimal frame" do
      {frames, _encoder} = Encoder.finish(Encoder.new("msg_1", "m"), :stop, @usage)

      stop = List.last(frames)
      assert stop == ~s(event: message_stop\ndata: {"type":"message_stop"}\n\n)
    end
  end

  describe "text-only stream grammar" do
    test "message_start → content_block_start(0) → N deltas → stop → message_delta → message_stop" do
      {events, _encoder} =
        run(Encoder.new("msg_abc", "claude-haiku-4-5"), [
          &Encoder.message_start/1,
          &Encoder.text_delta(&1, "Hel"),
          &Encoder.text_delta(&1, "lo"),
          &Encoder.finish(&1, :stop, @usage)
        ])

      assert [
               {"message_start", start},
               {"content_block_start", block_start},
               {"content_block_delta", delta1},
               {"content_block_delta", delta2},
               {"content_block_stop", block_stop},
               {"message_delta", message_delta},
               {"message_stop", %{"type" => "message_stop"}}
             ] = events

      assert start["message"]["id"] == "msg_abc"
      assert start["message"]["model"] == "claude-haiku-4-5"
      assert start["message"]["role"] == "assistant"
      assert start["message"]["content"] == []

      assert block_start["index"] == 0
      assert block_start["content_block"] == %{"type" => "text", "text" => ""}

      assert delta1["index"] == 0
      assert delta1["delta"] == %{"type" => "text_delta", "text" => "Hel"}
      assert delta2["delta"] == %{"type" => "text_delta", "text" => "lo"}

      assert block_stop["index"] == 0
      assert message_delta["delta"]["stop_reason"] == "end_turn"
    end
  end

  describe "NULL-vs-0 usage" do
    test "message_start carries a null-valued usage object, never a fabricated zero" do
      {[frame], _encoder} = Encoder.message_start(Encoder.new("msg_1", "m"))
      {"message_start", start} = decode(frame)

      # The keys exist (SDK accumulators dereference message.usage) but the
      # values are null: input counts are unknown until the upstream's final
      # chunk, and integer zeros here would settle as a trusted $0 row.
      assert start["message"]["usage"] == %{"input_tokens" => nil, "output_tokens" => nil}
    end

    test "finish with nil usage omits the usage object from message_delta entirely" do
      {events, _encoder} =
        run(Encoder.new("msg_1", "m"), [
          &Encoder.message_start/1,
          &Encoder.text_delta(&1, "x"),
          &Encoder.finish(&1, :stop, nil)
        ])

      assert {_type, message_delta} = Enum.find(events, &match?({"message_delta", _data}, &1))
      refute Map.has_key?(message_delta, "usage")
      assert message_delta["delta"] == %{"stop_reason" => "end_turn", "stop_sequence" => nil}
    end

    test "a stream with no real usage extracts as nil fields, not zeros" do
      {frames, encoder} = Encoder.message_start(Encoder.new("msg_1", "m"))
      {delta_frames, encoder} = Encoder.text_delta(encoder, "hi")
      {finish_frames, _encoder} = Encoder.finish(encoder, :stop, nil)

      body = Enum.join(frames ++ delta_frames ++ finish_frames)

      {normalized, _raw} = Anthropic.extract_usage(true, 200, body)
      assert normalized["input_tokens"] == nil
      assert normalized["output_tokens"] == nil
      assert normalized["cache_read_tokens"] == nil
    end
  end

  describe "index bookkeeping with tool calls" do
    test "a tool call after text closes block 0 and opens tool_use at index 1" do
      {events, _encoder} =
        run(Encoder.new("msg_1", "m"), [
          &Encoder.message_start/1,
          &Encoder.text_delta(&1, "Let me check."),
          &Encoder.tool_call_start(&1, 0, "call_1", "get_weather"),
          &Encoder.tool_call_delta(&1, 0, ~s({"location":)),
          &Encoder.tool_call_delta(&1, 0, ~s( "SF"})),
          &Encoder.finish(&1, :tool_calls, @usage)
        ])

      types_and_indices = Enum.map(events, fn {type, data} -> {type, data["index"]} end)

      assert types_and_indices == [
               {"message_start", nil},
               {"content_block_start", 0},
               {"content_block_delta", 0},
               {"content_block_stop", 0},
               {"content_block_start", 1},
               {"content_block_delta", 1},
               {"content_block_delta", 1},
               {"content_block_stop", 1},
               {"message_delta", nil},
               {"message_stop", nil}
             ]

      {_type, tool_start} = Enum.at(events, 4)

      assert tool_start["content_block"] ==
               %{"type" => "tool_use", "id" => "call_1", "name" => "get_weather", "input" => %{}}

      {_type, fragment} = Enum.at(events, 5)

      assert fragment["delta"] == %{
               "type" => "input_json_delta",
               "partial_json" => ~s({"location":)
             }

      {_type, message_delta} = Enum.at(events, 8)
      assert message_delta["delta"]["stop_reason"] == "tool_use"
    end

    test "a second tool call increments the index again" do
      {events, _encoder} =
        run(Encoder.new("msg_1", "m"), [
          &Encoder.message_start/1,
          &Encoder.tool_call_start(&1, 0, "call_1", "a"),
          &Encoder.tool_call_start(&1, 1, "call_2", "b"),
          &Encoder.finish(&1, :tool_calls, @usage)
        ])

      indices =
        for {"content_block_start", data} <- events, do: data["index"]

      assert indices == [0, 1]
    end

    test "a tool-call fragment with no open tool block emits nothing" do
      encoder = Encoder.new("msg_1", "m")
      assert {[], ^encoder} = Encoder.tool_call_delta(encoder, 0, ~s({"a": 1}))
    end
  end

  describe "parallel tool calls (index is the only correlation key)" do
    test "interleaved fragments route to the block opened for their upstream index" do
      {events, _encoder} =
        run(Encoder.new("msg_1", "m"), [
          &Encoder.message_start/1,
          &Encoder.tool_call_start(&1, 0, "call_a", "get_weather"),
          &Encoder.tool_call_start(&1, 1, "call_b", "get_time"),
          &Encoder.tool_call_delta(&1, 0, ~s({"city":)),
          &Encoder.tool_call_delta(&1, 1, ~s({"tz":)),
          &Encoder.tool_call_delta(&1, 0, ~s("SF"})),
          &Encoder.tool_call_delta(&1, 1, ~s("PST"})),
          &Encoder.finish(&1, :tool_calls, @usage)
        ])

      # Each upstream tool call gets its own Anthropic block index.
      starts =
        for {"content_block_start", data} <- events,
            do: {data["index"], data["content_block"]["id"]}

      assert starts == [{0, "call_a"}, {1, "call_b"}]

      # Fragments reassemble into valid JSON per block — the corruption case
      # is fragments of both calls attached to whichever block was open.
      reassembled =
        events
        |> Enum.filter(&match?({"content_block_delta", _data}, &1))
        |> Enum.group_by(
          fn {_type, data} -> data["index"] end,
          fn {_type, data} -> data["delta"]["partial_json"] end
        )
        |> Map.new(fn {index, fragments} -> {index, Jason.decode!(Enum.join(fragments))} end)

      assert reassembled == %{0 => %{"city" => "SF"}, 1 => %{"tz" => "PST"}}

      # Both blocks close, each under its own index.
      stops = for {"content_block_stop", data} <- events, do: data["index"]
      assert Enum.sort(stops) == [0, 1]
    end
  end

  describe "usage and stop-reason placement" do
    test "message_delta carries the authoritative usage including cache_read_input_tokens" do
      {events, _encoder} =
        run(Encoder.new("msg_1", "m"), [
          &Encoder.message_start/1,
          &Encoder.text_delta(&1, "x"),
          &Encoder.finish(&1, :length, @usage)
        ])

      assert {_type, message_delta} = Enum.find(events, &match?({"message_delta", _data}, &1))
      assert message_delta["usage"] == @usage
      assert message_delta["delta"] == %{"stop_reason" => "max_tokens", "stop_sequence" => nil}
    end

    test "stop-reason mapping covers the table and degrades unknowns to end_turn" do
      assert Encoder.stop_reason(:stop) == "end_turn"
      assert Encoder.stop_reason(:length) == "max_tokens"
      assert Encoder.stop_reason(:tool_calls) == "tool_use"
      assert Encoder.stop_reason(:content_filter) == "refusal"
      assert Encoder.stop_reason("stop") == "end_turn"
      assert Encoder.stop_reason(:incomplete) == "end_turn"
      assert Encoder.stop_reason(nil) == "end_turn"
    end
  end

  describe "thinking (ADR-0197)" do
    @marker TranslatedReasoning.marker()

    test "reasoning opens a thinking block, which closes with its signature before text" do
      {events, _encoder} =
        run(Encoder.new("msg_1", "m"), [
          &Encoder.message_start/1,
          &Encoder.reasoning_delta(&1, "Let me "),
          &Encoder.reasoning_delta(&1, "think."),
          &Encoder.text_delta(&1, "Hi"),
          &Encoder.finish(&1, :stop, @usage)
        ])

      deltas =
        Enum.map(events, fn {type, data} -> {type, data["index"], data["delta"]["type"]} end)

      assert deltas == [
               {"message_start", nil, nil},
               {"content_block_start", 0, nil},
               {"content_block_delta", 0, "thinking_delta"},
               {"content_block_delta", 0, "thinking_delta"},
               {"content_block_delta", 0, "signature_delta"},
               {"content_block_stop", 0, nil},
               {"content_block_start", 1, nil},
               {"content_block_delta", 1, "text_delta"},
               {"content_block_stop", 1, nil},
               {"message_delta", nil, nil},
               {"message_stop", nil, nil}
             ]

      {_type, start} = Enum.at(events, 1)

      assert start["content_block"] == %{
               "type" => "thinking",
               "thinking" => "",
               "signature" => ""
             }

      {_type, thought} = Enum.at(events, 2)
      assert thought["delta"]["thinking"] == "Let me "

      # A credential ixway cannot mint, so the marker the passthrough strips.
      {_type, signature} = Enum.at(events, 4)
      assert signature["delta"]["signature"] == @marker
    end

    test "a tool call closes an open thinking block first" do
      {events, _encoder} =
        run(Encoder.new("msg_1", "m"), [
          &Encoder.message_start/1,
          &Encoder.reasoning_delta(&1, "Need the weather."),
          &Encoder.tool_call_start(&1, 0, "call_1", "get_weather"),
          &Encoder.finish(&1, :tool_calls, @usage)
        ])

      blocks =
        for {type, data} <- events, type != "content_block_delta", do: {type, data["index"]}

      assert blocks == [
               {"message_start", nil},
               {"content_block_start", 0},
               {"content_block_stop", 0},
               {"content_block_start", 1},
               {"content_block_stop", 1},
               {"message_delta", nil},
               {"message_stop", nil}
             ]
    end

    test "reasoning after text closes the text block and opens a new thinking block" do
      {events, _encoder} =
        run(Encoder.new("msg_1", "m"), [
          &Encoder.message_start/1,
          &Encoder.text_delta(&1, "First."),
          &Encoder.reasoning_delta(&1, "Hmm."),
          &Encoder.finish(&1, :stop, @usage)
        ])

      starts = for {"content_block_start", data} <- events, do: data["content_block"]["type"]
      assert starts == ["text", "thinking"]

      stops = for {"content_block_stop", data} <- events, do: data["index"]
      assert stops == [0, 1]
    end

    test "a turn that only reasoned still signs and closes its block" do
      {events, _encoder} =
        run(Encoder.new("msg_1", "m"), [
          &Encoder.message_start/1,
          &Encoder.reasoning_delta(&1, "..."),
          &Encoder.finish(&1, :stop, @usage)
        ])

      assert [{"content_block_delta", %{"delta" => %{"type" => "signature_delta"}}}] =
               Enum.filter(events, fn {_type, data} ->
                 get_in(data, ["delta", "type"]) == "signature_delta"
               end)

      assert Enum.any?(events, &match?({"content_block_stop", %{"index" => 0}}, &1))
    end
  end

  describe "mid-stream errors" do
    test "error_frame emits an in-band `event: error` frame" do
      body = %{
        "type" => "error",
        "error" => %{"type" => "overloaded_error", "message" => "Overloaded"}
      }

      frame = Encoder.error_frame(body)

      assert {"error", decoded} = decode(frame)
      assert decoded == body
    end
  end
end
