defmodule Ixway.Dialect.SSETest do
  use ExUnit.Case, async: true

  alias Ixway.Dialect.SSE

  describe "parse/1" do
    test "parses named events (event: + data:) in order" do
      stream = ~S"""
      event: message_start
      data: {"type":"message_start"}

      event: message_stop
      data: {"type":"message_stop"}
      """

      assert SSE.parse(stream) == [
               %{event: "message_start", data: ~S({"type":"message_start"})},
               %{event: "message_stop", data: ~S({"type":"message_stop"})}
             ]
    end

    test "parses bare data: events with a nil event name (OpenAI style)" do
      stream = ~S"""
      data: {"choices":[{"index":0,"delta":{"content":"Hello"}}]}

      data: [DONE]
      """

      assert SSE.parse(stream) == [
               %{event: nil, data: ~S({"choices":[{"index":0,"delta":{"content":"Hello"}}]})},
               %{event: nil, data: "[DONE]"}
             ]
    end

    test "joins multi-line data with a newline" do
      assert SSE.parse("data: first line\ndata: second line\n\n") ==
               [%{event: nil, data: "first line\nsecond line"}]
    end

    test "handles CRLF line endings" do
      stream = "event: ping\r\ndata: {\"type\": \"ping\"}\r\n\r\ndata: tail\r\n\r\n"

      assert SSE.parse(stream) == [
               %{event: "ping", data: ~S({"type": "ping"})},
               %{event: nil, data: "tail"}
             ]
    end

    test "keeps ping events wherever they appear in the stream" do
      stream = ~S"""
      event: message_start
      data: {"type":"message_start"}

      event: ping
      data: {"type": "ping"}

      event: content_block_delta
      data: {"type":"content_block_delta"}
      """

      assert [
               %{event: "message_start"},
               %{event: "ping", data: ~S({"type": "ping"})},
               %{event: "content_block_delta"}
             ] = SSE.parse(stream)
    end

    test "ignores comment lines and unknown fields; drops blocks with no data" do
      stream = ": keep-alive\nid: 7\nretry: 3000\ndata: payload\n\n: lone comment block\n\n"

      assert SSE.parse(stream) == [%{event: nil, data: "payload"}]
    end

    test "preserves unknown event names verbatim (open-list posture)" do
      stream = "event: context_window_notice\ndata: {}\n\n"

      assert SSE.parse(stream) == [%{event: "context_window_notice", data: "{}"}]
    end

    test "parses a trailing block without a blank-line terminator" do
      assert SSE.parse("data: complete\n\ndata: partial") == [
               %{event: nil, data: "complete"},
               %{event: nil, data: "partial"}
             ]
    end

    test "yields the same data with and without a leading space after the colon" do
      assert SSE.parse("data: x\n\ndata:x\n\n") == [
               %{event: nil, data: "x"},
               %{event: nil, data: "x"}
             ]
    end

    test "splits on every CR/LF spelling of a blank line, including mixed ones" do
      # LF+CRLF and CRLF+LF are what a proxy that re-chunks a capture can
      # produce; the old regex split (`\r?\n\r?\n`) accepted them and the
      # binary splitter must keep doing so.
      assert SSE.parse("data: a\n\r\ndata: b\r\n\ndata: c\r\n\r\ndata: d\n\n") == [
               %{event: nil, data: "a"},
               %{event: nil, data: "b"},
               %{event: nil, data: "c"},
               %{event: nil, data: "d"}
             ]
    end

    test "a lone CR splits neither a line nor an event" do
      assert SSE.parse("data: pay\rload\n\n") == [%{event: nil, data: "pay\rload"}]
    end
  end

  describe "parse_json/1" do
    test "decodes JSON-object data and keeps the raw bytes alongside" do
      stream = "event: message_delta\ndata: {\"usage\":{\"output_tokens\":89}}\n\n"

      assert SSE.parse_json(stream) == [
               %{
                 event: "message_delta",
                 json: %{"usage" => %{"output_tokens" => 89}},
                 data: ~S({"usage":{"output_tokens":89}})
               }
             ]
    end

    test "non-JSON-object data gets json nil with raw data preserved" do
      stream = "data: [DONE]\n\ndata: [1,2,3]\n\ndata: not json\n\n"

      assert SSE.parse_json(stream) == [
               %{event: nil, json: nil, data: "[DONE]"},
               %{event: nil, json: nil, data: "[1,2,3]"},
               %{event: nil, json: nil, data: "not json"}
             ]
    end
  end
end
