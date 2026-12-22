defmodule Ixway.Egress.ResponsesSSEEncoderTest do
  @moduledoc """
  The Responses stream grammar, which is a tree like Anthropic's rather than a
  flat delta list like OpenAI's — and stricter than either about ordering.

  The ordering assertions here are not style points. Codex discards every
  text delta and renders nothing, over a well-formed HTTP 200, if
  `response.content_part.added` is missing before the first delta. A test
  that only checked "the text is in there somewhere" would pass against a
  stream that shows the user an empty turn.
  """
  use ExUnit.Case, async: true

  alias Ixway.Dialect.SSE
  alias Ixway.Egress.ResponsesSSEEncoder, as: Encoder
  alias Ixway.Egress.TranslatedReasoning

  defp events(frames) do
    frames |> IO.iodata_to_binary() |> SSE.parse_json()
  end

  defp types(frames), do: frames |> events() |> Enum.map(& &1.event)

  defp run(fun) do
    encoder = Encoder.new("resp_test", "gemma4:12b")
    {frames, encoder} = Encoder.message_start(encoder)
    fun.(encoder, frames)
  end

  describe "the text sequence Codex requires" do
    test "emits the eight events in order, with content_part.added before the first delta" do
      run(fn encoder, start_frames ->
        {d1, encoder} = Encoder.text_delta(encoder, "Hel")
        {d2, encoder} = Encoder.text_delta(encoder, "lo")
        {fin, _encoder} = Encoder.finish(encoder, :end_turn, nil)

        assert types([start_frames, d1, d2, fin]) == [
                 "response.created",
                 "response.output_item.added",
                 "response.content_part.added",
                 "response.output_text.delta",
                 "response.output_text.delta",
                 "response.output_text.done",
                 "response.content_part.done",
                 "response.output_item.done",
                 "response.completed"
               ]
      end)
    end

    test "sequence_number is dense and ascending across every frame" do
      run(fn encoder, start_frames ->
        {d1, encoder} = Encoder.text_delta(encoder, "a")
        {fin, _encoder} = Encoder.finish(encoder, :end_turn, nil)

        numbers =
          [start_frames, d1, fin]
          |> events()
          |> Enum.map(& &1.json["sequence_number"])

        assert numbers == Enum.to_list(0..(length(numbers) - 1))
      end)
    end

    test "the accumulated text is reported whole on done, not just as deltas" do
      run(fn encoder, _start ->
        {_d1, encoder} = Encoder.text_delta(encoder, "Hel")
        {_d2, encoder} = Encoder.text_delta(encoder, "lo")
        {fin, _encoder} = Encoder.finish(encoder, :end_turn, nil)

        frames = events(fin)

        done = Enum.find(frames, &(&1.event == "response.output_text.done"))
        assert done.json["text"] == "Hello"

        part_done = Enum.find(frames, &(&1.event == "response.content_part.done"))
        assert part_done.json["part"]["text"] == "Hello"

        item_done = Enum.find(frames, &(&1.event == "response.output_item.done"))
        assert [%{"type" => "output_text", "text" => "Hello"}] = item_done.json["item"]["content"]
      end)
    end

    test "a turn with no content at all still terminates" do
      run(fn encoder, start_frames ->
        {fin, _encoder} = Encoder.finish(encoder, :end_turn, nil)
        assert types([start_frames, fin]) == ["response.created", "response.completed"]
      end)
    end
  end

  describe "tool calls" do
    test "a tool call closes an open text item before opening its own" do
      run(fn encoder, _start ->
        {_d, encoder} = Encoder.text_delta(encoder, "thinking")
        {open, encoder} = Encoder.tool_call_start(encoder, :k1, "call_1", "shell")
        {args, encoder} = Encoder.tool_call_delta(encoder, :k1, ~s({"cmd":"ls"}))
        {fin, _encoder} = Encoder.finish(encoder, :tool_use, nil)

        assert types([open, args, fin]) == [
                 # the text item is closed first — a tree, not a flat list
                 "response.output_text.done",
                 "response.content_part.done",
                 "response.output_item.done",
                 "response.output_item.added",
                 "response.function_call_arguments.delta",
                 "response.function_call_arguments.done",
                 "response.output_item.done",
                 "response.completed"
               ]
      end)
    end

    test "the finished call carries whole arguments and its call_id" do
      run(fn encoder, _start ->
        {_open, encoder} = Encoder.tool_call_start(encoder, :k1, "call_1", "shell")
        {_a, encoder} = Encoder.tool_call_delta(encoder, :k1, ~s({"cmd":))
        {_b, encoder} = Encoder.tool_call_delta(encoder, :k1, ~s("ls"}))
        {fin, _encoder} = Encoder.finish(encoder, :tool_use, nil)

        frames = events(fin)

        done = Enum.find(frames, &(&1.event == "response.function_call_arguments.done"))
        assert done.json["arguments"] == ~s({"cmd":"ls"})

        item = Enum.find(frames, &(&1.event == "response.output_item.done")).json["item"]
        assert item["type"] == "function_call"
        assert item["call_id"] == "call_1"
        assert item["name"] == "shell"
        assert item["arguments"] == ~s({"cmd":"ls"})
      end)
    end

    test "parallel calls get distinct output_index values and stay correlated" do
      run(fn encoder, _start ->
        {o1, encoder} = Encoder.tool_call_start(encoder, :a, "call_a", "get_weather")
        {o2, encoder} = Encoder.tool_call_start(encoder, :b, "call_b", "get_time")
        {d1, encoder} = Encoder.tool_call_delta(encoder, :a, ~s({"city":"SF"}))
        {d2, encoder} = Encoder.tool_call_delta(encoder, :b, ~s({"tz":"PST"}))
        {fin, _encoder} = Encoder.finish(encoder, :tool_use, nil)

        added = [o1, o2] |> events() |> Enum.map(& &1.json["output_index"])
        assert added == [0, 1]

        # Interleaved fragments must land on their own item, which
        # output_index is the only thing carrying.
        [f1, f2] = events([d1, d2])
        assert f1.json["output_index"] == 0
        assert f2.json["output_index"] == 1

        names =
          fin
          |> events()
          |> Enum.filter(&(&1.event == "response.output_item.done"))
          |> Enum.map(& &1.json["item"]["name"])

        assert names == ["get_weather", "get_time"]
      end)
    end

    test "an argument fragment for a call that was never opened is dropped" do
      run(fn encoder, _start ->
        {frames, _encoder} = Encoder.tool_call_delta(encoder, :ghost, "{}")
        assert frames == []
      end)
    end
  end

  describe "reasoning (ADR-0197)" do
    test "a reasoning item with one summary part opens, accumulates, and closes before text" do
      run(fn encoder, start_frames ->
        {r1, encoder} = Encoder.reasoning_delta(encoder, "Let me ")
        {r2, encoder} = Encoder.reasoning_delta(encoder, "think.")
        {t1, encoder} = Encoder.text_delta(encoder, "Hi")
        {fin, _encoder} = Encoder.finish(encoder, :end_turn, nil)

        assert types([start_frames, r1, r2, t1, fin]) == [
                 "response.created",
                 "response.output_item.added",
                 "response.reasoning_summary_part.added",
                 "response.reasoning_summary_text.delta",
                 "response.reasoning_summary_text.delta",
                 "response.reasoning_summary_text.done",
                 "response.reasoning_summary_part.done",
                 "response.output_item.done",
                 "response.output_item.added",
                 "response.content_part.added",
                 "response.output_text.delta",
                 "response.output_text.done",
                 "response.content_part.done",
                 "response.output_item.done",
                 "response.completed"
               ]

        frames = events([r1, r2, t1, fin])

        [reasoning_added, text_added] =
          Enum.filter(frames, &(&1.event == "response.output_item.added"))

        assert reasoning_added.json["output_index"] == 0
        assert text_added.json["output_index"] == 1

        # Codex replays the item without its id: the marker in
        # `encrypted_content` is how the passthrough relay recognizes it.
        reasoning =
          Enum.find(frames, &(&1.event == "response.output_item.done")).json["item"]

        assert reasoning == %{
                 "id" => reasoning_added.json["item"]["id"],
                 "type" => "reasoning",
                 "summary" => [%{"type" => "summary_text", "text" => "Let me think."}],
                 "encrypted_content" => TranslatedReasoning.marker()
               }

        completed = List.last(frames).json["response"]
        assert Enum.map(completed["output"], & &1["type"]) == ["reasoning", "message"]
      end)
    end

    test "a tool call closes an open reasoning item first" do
      run(fn encoder, _start ->
        {_r, encoder} = Encoder.reasoning_delta(encoder, "Need a shell.")
        {open, encoder} = Encoder.tool_call_start(encoder, :k1, "call_1", "shell")
        {fin, _encoder} = Encoder.finish(encoder, :tool_use, nil)

        assert types([open, fin]) == [
                 "response.reasoning_summary_text.done",
                 "response.reasoning_summary_part.done",
                 "response.output_item.done",
                 "response.output_item.added",
                 "response.function_call_arguments.done",
                 "response.output_item.done",
                 "response.completed"
               ]
      end)
    end

    test "sequence_number stays dense across reasoning frames" do
      run(fn encoder, start_frames ->
        {r1, encoder} = Encoder.reasoning_delta(encoder, "a")
        {t1, encoder} = Encoder.text_delta(encoder, "b")
        {fin, _encoder} = Encoder.finish(encoder, :end_turn, nil)

        numbers =
          [start_frames, r1, t1, fin]
          |> events()
          |> Enum.map(& &1.json["sequence_number"])

        assert numbers == Enum.to_list(0..(length(numbers) - 1))
      end)
    end
  end

  describe "usage and termination" do
    test "usage rides inside the terminal frame's response object" do
      usage = %{
        "input_tokens" => 100,
        "input_tokens_details" => %{"cached_tokens" => 60},
        "output_tokens" => 9,
        "total_tokens" => 109
      }

      run(fn encoder, _start ->
        {fin, _encoder} = Encoder.finish(encoder, :end_turn, usage)

        completed = fin |> events() |> List.last()
        assert completed.event == "response.completed"
        assert completed.json["response"]["usage"] == usage
        assert completed.json["response"]["status"] == "completed"
      end)
    end

    test "unknown usage omits the key rather than emitting zeros" do
      run(fn encoder, _start ->
        {fin, _encoder} = Encoder.finish(encoder, :end_turn, nil)

        response = fin |> events() |> List.last() |> Map.get(:json) |> Map.get("response")

        # A fabricated zero settles as a trusted $0.
        refute Map.has_key?(response, "usage")
      end)
    end

    test "hitting max_tokens terminates as response.incomplete, which is not a drop" do
      run(fn encoder, _start ->
        {_d, encoder} = Encoder.text_delta(encoder, "trunc")
        {fin, _encoder} = Encoder.finish(encoder, :max_tokens, nil)

        last = fin |> events() |> List.last()
        assert last.event == "response.incomplete"
        assert last.json["response"]["status"] == "incomplete"
        assert last.json["response"]["incomplete_details"]["reason"] == "max_output_tokens"
      end)
    end

    test "the terminal frame carries every output item it produced" do
      run(fn encoder, _start ->
        {_d, encoder} = Encoder.text_delta(encoder, "hi")
        {_o, encoder} = Encoder.tool_call_start(encoder, :k, "call_1", "shell")
        {_a, encoder} = Encoder.tool_call_delta(encoder, :k, "{}")
        {fin, _encoder} = Encoder.finish(encoder, :tool_use, nil)

        output =
          fin |> events() |> List.last() |> Map.get(:json) |> get_in(["response", "output"])

        assert [%{"type" => "message"}, %{"type" => "function_call"}] = output
      end)
    end

    test "terminal output follows output_index when items close out of order" do
      run(fn encoder, _start ->
        {_tool, encoder} = Encoder.tool_call_start(encoder, :k, "call_1", "shell")
        {_text, encoder} = Encoder.text_delta(encoder, "after the call")
        {fin, _encoder} = Encoder.finish(encoder, :tool_use, nil)

        output =
          fin |> events() |> List.last() |> Map.get(:json) |> get_in(["response", "output"])

        assert [
                 %{"type" => "function_call", "call_id" => "call_1"},
                 %{"type" => "message"}
               ] = output
      end)
    end
  end

  describe "in-band errors" do
    test "an error frame is a named error event and carries no terminator" do
      frame = Encoder.error_frame(%{"error" => %{"message" => "upstream exploded"}})

      assert frame =~ "event: error"
      assert frame =~ "upstream exploded"

      # The gateway's interruption check keys on the three terminal frames.
      # An errored stream must not look completed, or its truncated output is
      # priced as a normal turn instead of waste.
      refute frame =~ "response.completed"
      refute frame =~ "response.incomplete"
      refute frame =~ "response.failed"
    end
  end
end
