defmodule Ixway.Egress.StreamEndTest do
  use ExUnit.Case, async: true

  alias Ixway.Egress.StreamEnd

  describe "terminated?/2" do
    test "OpenAI ends on the [DONE] sentinel, in either ingress label" do
      body = ~s(data: {"choices":[{"delta":{"content":"hi"}}]}\n\ndata: [DONE]\n\n)
      assert StreamEnd.terminated?(:openai_chat, body)
      assert StreamEnd.terminated?(:openai_completions, body)
      refute StreamEnd.terminated?(:openai_chat, ~s(data: {"choices":[]}\n\n))
    end

    test "Anthropic ends on message_stop" do
      assert StreamEnd.terminated?(
               :anthropic,
               ~s(event: message_stop\ndata: {"type":"message_stop"}\n\n)
             )

      refute StreamEnd.terminated?(:anthropic, ~s(event: message_start\ndata: {}\n\n))
    end

    test "Responses ends on a named terminal event that may sit far from the end" do
      padding = String.duplicate("x", 8_192)

      body =
        ~s(event: response.completed\ndata: {"type":"response.completed","echo":"#{padding}"}\n\n)

      assert StreamEnd.terminated?(:responses, "event: response.created\ndata: {}\n\n" <> body)
      refute StreamEnd.terminated?(:responses, "event: response.created\ndata: {}\n\n")
    end

    @tag :regression
    test "model text, similarly named events and an unflushed final frame cannot complete a stream" do
      for {dialect, bytes} <- [
            {:openai_chat,
             ~s(data: {"choices":[{"delta":{"content":"print data: [DONE]"}}]}\n\n)},
            {:anthropic,
             ~s(event: content_block_delta\ndata: {"delta":{"text":"message_stop"}}\n\n)},
            {:responses, "event: response.completed_extra\ndata: {}\n\n"},
            {:responses, "event: response.completed\ndata: {\"partial\":"},
            {:openai_completions, "data: [DONE]\n"}
          ] do
        refute StreamEnd.terminated?(dialect, bytes)
      end

      assert StreamEnd.terminated?(:openai_chat, "data:[DONE]\r\n\r\n")
      assert StreamEnd.terminated?(:anthropic, "event:message_stop\r\ndata:{}\r\n\r\n")
    end

    test "a terminator beyond the tail window is not seen for tail dialects" do
      body = "data: [DONE]\n\n" <> String.duplicate("data: {}\n\n", 400)
      refute StreamEnd.terminated?(:openai_chat, body)
    end

    test "a tail starting inside a multiline event preserves its data boundaries" do
      for newline <- ["\n", "\r\n", "\r"] do
        first = "data: " <> String.duplicate("x", 3_000) <> newline
        sentinel = "data: [DONE]" <> newline <> newline

        refute StreamEnd.terminated?(:openai_chat, first <> sentinel)
        assert StreamEnd.terminated?(:openai_chat, first <> newline <> sentinel)
      end
    end
  end

  describe "error_event?/2" do
    test "Responses failures match complete event names at the start or after another event" do
      for prefix <- ["", "event: response.created\ndata: {}\n\n"], newline <- ["\n", "\r\n"] do
        body = prefix <> "event: response.failed" <> newline <> "data: {}" <> newline <> newline
        assert StreamEnd.error_event?(:responses, body)
        assert StreamEnd.terminated?(:responses, body)
      end

      refute StreamEnd.error_event?(:responses, "event: error_extra\ndata: {}\n\n")
      refute StreamEnd.error_event?(:responses, ~s(data: {"text":"event: response.failed"}\n\n))
    end

    test "recognises each dialect's in-band error" do
      assert StreamEnd.error_event?(:anthropic, ~s(event: error\ndata: {"type":"error"}\n\n))
      assert StreamEnd.error_event?(:responses, ~s(event: error\ndata: {"type":"error"}\n\n))

      assert StreamEnd.error_event?(
               :responses,
               ~s(event: response.created\ndata: {}\n\nevent: error\ndata: {}\n\n)
             )

      assert StreamEnd.error_event?(:openai_chat, ~s(data: {"error":{"message":"x"}}\n\n))
      refute StreamEnd.error_event?(:openai_chat, ~s(data: {"choices":[]}\n\n))
    end

    test "bare CR terminates an error event only after its blank line" do
      error = ~s(event: error\rdata: {"type":"error"}\r)
      refute StreamEnd.error_event?(:responses, error)
      assert StreamEnd.error_event?(:responses, error <> "\r")
    end
  end

  describe "cut_frame/2" do
    test "is the dialect's api_error envelope in its error frame, with no terminator" do
      openai = StreamEnd.cut_frame(:openai_chat, "cut")
      assert openai =~ ~r/^data: /
      assert Jason.decode!(String.trim_leading(openai, "data: "))["error"]["type"] == "api_error"
      refute openai =~ "[DONE]"
      assert StreamEnd.error_event?(:openai_chat, openai)

      anthropic = StreamEnd.cut_frame(:anthropic, "cut")
      assert anthropic =~ "event: error\n"
      assert StreamEnd.error_event?(:anthropic, anthropic)
      refute StreamEnd.terminated?(:anthropic, anthropic)

      responses = StreamEnd.cut_frame(:responses, "cut")
      assert responses =~ "event: error\n"
      assert StreamEnd.error_event?(:responses, responses)
      refute StreamEnd.terminated?(:responses, responses)
    end
  end
end
