defmodule Ixway.Dialect.AnthropicTest do
  use ExUnit.Case, async: true

  alias Ixway.Chat
  alias Ixway.Dialect.Anthropic
  alias Ixway.Dialect.SSE

  describe "extract_usage/3 non-stream" do
    test "normalizes a full response with the cache_creation TTL split" do
      # The usage shape: the ephemeral_5m/1h split inside cache_creation is
      # authoritative; the legacy top-level cache_creation_input_tokens (248)
      # must NOT leak into the write columns when the split is present.
      body =
        ~S({"id":"msg_013Zva2CMHLNnXjNJJKqJ2EF","type":"message","role":"assistant",) <>
          ~S("content":[{"type":"text","text":"Hello"}],"model":"claude-opus-5",) <>
          ~S("stop_reason":"end_turn","stop_sequence":null,) <>
          ~S("usage":{"input_tokens":2048,"cache_read_input_tokens":1800,) <>
          ~S("cache_creation_input_tokens":248,"output_tokens":503,) <>
          ~S("cache_creation":{"ephemeral_5m_input_tokens":148,"ephemeral_1h_input_tokens":100}}})

      assert {normalized, verbatim} = Anthropic.extract_usage(false, 200, body)

      assert normalized == %{
               "input_tokens" => 2048,
               "output_tokens" => 503,
               "cache_read_tokens" => 1800,
               "cache_write_5m_tokens" => 148,
               "cache_write_1h_tokens" => 100,
               "reasoning_tokens" => nil,
               "input_includes_cached" => false
             }

      assert verbatim == %{
               "input_tokens" => 2048,
               "cache_read_input_tokens" => 1800,
               "cache_creation_input_tokens" => 248,
               "output_tokens" => 503,
               "cache_creation" => %{
                 "ephemeral_5m_input_tokens" => 148,
                 "ephemeral_1h_input_tokens" => 100
               }
             }
    end

    test "preserves absent fields as nil, never 0" do
      body = ~S({"id":"msg_01","type":"message","usage":{"input_tokens":100,"output_tokens":50}})

      assert {normalized, _verbatim} = Anthropic.extract_usage(false, 200, body)

      assert normalized == %{
               "input_tokens" => 100,
               "output_tokens" => 50,
               "cache_read_tokens" => nil,
               "cache_write_5m_tokens" => nil,
               "cache_write_1h_tokens" => nil,
               "reasoning_tokens" => nil,
               "input_includes_cached" => false
             }
    end

    test "a JSON body without a usage object yields {nil, nil}" do
      # count_tokens responses are exactly {"input_tokens": N} — no usage key.
      assert Anthropic.extract_usage(false, 200, ~S({"input_tokens": 2095})) == {nil, nil}
    end
  end

  describe "extract_usage/3 stream" do
    test "merges message_start and message_delta usage, last-wins per field" do
      # message_start.usage.input_tokens is final; its output_tokens is
      # a 1–3 placeholder that the cumulative message_delta must overwrite.
      stream = ~S"""
      event: message_start
      data: {"type":"message_start","message":{"id":"msg_013Zva2CMHLNnXjNJJKqJ2EF","type":"message","role":"assistant","content":[],"model":"claude-opus-5","stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":472,"cache_creation_input_tokens":0,"cache_read_input_tokens":1800,"output_tokens":2}}}

      event: content_block_start
      data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_01T1x1fJ34qAmk2tNTrN7Up6","name":"get_weather","input":{}}}

      event: ping
      data: {"type": "ping"}

      event: content_block_delta
      data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"location\":"}}

      event: content_block_delta
      data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":" \"San Francisco, CA\"}"}}

      event: content_block_stop
      data: {"type":"content_block_stop","index":0}

      event: message_delta
      data: {"type":"message_delta","delta":{"stop_reason":"tool_use","stop_sequence":null},"usage":{"output_tokens":89}}

      event: message_stop
      data: {"type":"message_stop"}
      """

      assert {normalized, verbatim} = Anthropic.extract_usage(true, 200, stream)

      assert normalized == %{
               "usage_complete" => true,
               "input_tokens" => 472,
               "output_tokens" => 89,
               "cache_read_tokens" => 1800,
               # 0 was explicitly on the wire in message_start — kept, not nil.
               "cache_write_5m_tokens" => 0,
               "cache_write_1h_tokens" => nil,
               "reasoning_tokens" => nil,
               "input_includes_cached" => false
             }

      assert verbatim == %{
               "input_tokens" => 472,
               "cache_creation_input_tokens" => 0,
               "cache_read_input_tokens" => 1800,
               "output_tokens" => 89
             }
    end

    test "a later event with a nil field does not erase an earlier value" do
      stream = ~S"""
      event: message_start
      data: {"type":"message_start","message":{"usage":{"input_tokens":472,"cache_read_input_tokens":1800,"output_tokens":2}}}

      event: message_delta
      data: {"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":89,"cache_read_input_tokens":null}}
      """

      assert {normalized, _verbatim} = Anthropic.extract_usage(true, 200, stream)
      assert normalized["cache_read_tokens"] == 1800
      assert normalized["output_tokens"] == 89
    end

    test "a stream interrupted after message_start still yields the final input count" do
      # Truncated mid-delta, no blank-line terminator on the last block: the
      # input count remains observable; provisional output is not a final total.
      stream =
        "event: message_start\n" <>
          ~S(data: {"type":"message_start","message":{"usage":{"input_tokens":472,"output_tokens":2}}}) <>
          "\n\nevent: content_block_delta\ndata: {\"type\":\"content_block_del"

      assert {normalized, _verbatim} = Anthropic.extract_usage(true, 200, stream)
      assert normalized["input_tokens"] == 472
      assert normalized["output_tokens"] == nil
      refute normalized["usage_complete"]
    end

    test "a stream with no message_start (interrupted pre-start) yields {nil, nil}" do
      stream = ~S"""
      event: ping
      data: {"type": "ping"}

      event: error
      data: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}
      """

      assert Anthropic.extract_usage(true, 200, stream) == {nil, nil}
    end
  end

  describe "extract_usage_from_events/2" do
    test "opening zeros and provisional deltas are incomplete until terminal usage" do
      start = %{
        json: %{
          "type" => "message_start",
          "message" => %{"usage" => %{"input_tokens" => 0, "output_tokens" => 0}}
        }
      }

      partial = %{json: %{"type" => "message_delta", "usage" => %{"output_tokens" => 5}}}
      stop = %{json: %{"type" => "message_stop"}}

      for events <- [[start], [start, stop], [start, partial]] do
        assert {usage, raw} = Anthropic.extract_usage_from_events(200, events)
        refute usage["usage_complete"]
        assert usage["output_tokens"] == nil
        assert raw["output_tokens"] in [0, 5]
      end

      assert {usage, _} = Anthropic.extract_usage_from_events(200, [start, partial, stop])
      assert usage["usage_complete"]
      assert usage["output_tokens"] == 5
    end

    test "terminal output without input usage cannot price a full request" do
      events = [
        %{
          json: %{
            "type" => "message_delta",
            "delta" => %{"stop_reason" => "end_turn"},
            "usage" => %{"output_tokens" => 10}
          }
        }
      ]

      assert {usage, raw} = Anthropic.extract_usage_from_events(200, events)
      refute usage["usage_complete"]
      assert usage["input_tokens"] == nil
      assert usage["output_tokens"] == 10
      assert raw["output_tokens"] == 10
    end

    # The events entry point is what settlement calls after parsing a captured
    # body exactly once; the byte-taking extract_usage/3 delegates through it,
    # so the two must never disagree.

    @merge_stream ~S"""
    event: message_start
    data: {"type":"message_start","message":{"usage":{"input_tokens":472,"cache_read_input_tokens":1800,"output_tokens":2}}}

    event: message_delta
    data: {"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":89}}
    """

    test "merges parsed events exactly like the byte-taking entry point" do
      events = SSE.parse_json(@merge_stream)

      assert {normalized, verbatim} = Anthropic.extract_usage_from_events(200, events)
      assert normalized["input_tokens"] == 472
      assert normalized["output_tokens"] == 89
      assert normalized["cache_read_tokens"] == 1800
      assert {normalized, verbatim} == Anthropic.extract_usage(true, 200, @merge_stream)
    end

    test "an error status yields {nil, nil} even when the events carry usage" do
      events = SSE.parse_json(@merge_stream)

      assert Anthropic.extract_usage_from_events(429, events) == {nil, nil}
      assert Anthropic.extract_usage_from_events(529, events) == {nil, nil}
    end

    test "an event list without usage yields {nil, nil}, and an empty one too" do
      no_usage = SSE.parse_json(~s(event: ping\ndata: {"type": "ping"}\n\n))

      assert Anthropic.extract_usage_from_events(200, no_usage) == {nil, nil}
      assert Anthropic.extract_usage_from_events(nil, []) == {nil, nil}
    end
  end

  describe "extract_usage/3 guards" do
    test "returns {nil, nil} for error statuses regardless of body" do
      error_body = ~S({"type":"error","error":{"type":"rate_limit_error","message":"slow down"}})

      assert Anthropic.extract_usage(false, 429, error_body) == {nil, nil}
      assert Anthropic.extract_usage(true, 529, "event: error\ndata: {}\n\n") == {nil, nil}
      assert Anthropic.extract_usage(false, 400, error_body) == {nil, nil}
    end

    test "returns {nil, nil} for nil, empty, and non-JSON bodies" do
      assert Anthropic.extract_usage(false, 200, nil) == {nil, nil}
      assert Anthropic.extract_usage(true, 200, nil) == {nil, nil}
      assert Anthropic.extract_usage(false, 200, "") == {nil, nil}
      assert Anthropic.extract_usage(true, 200, "") == {nil, nil}
      assert Anthropic.extract_usage(false, 200, "<html></html>") == {nil, nil}
    end
  end

  describe "normalize_usage/1" do
    test "old-shape cache_creation_input_tokens (no cache_creation map) lands in the 5m tier" do
      usage = %{"input_tokens" => 10, "cache_creation_input_tokens" => 248, "output_tokens" => 5}

      normalized = Anthropic.normalize_usage(usage)

      assert normalized["cache_write_5m_tokens"] == 248
      assert normalized["cache_write_1h_tokens"] == nil
      assert normalized["input_includes_cached"] == false
    end

    test "maps output_tokens_details.thinking_tokens to reasoning_tokens" do
      usage = %{
        "input_tokens" => 10,
        "output_tokens" => 50,
        "output_tokens_details" => %{"thinking_tokens" => 30}
      }

      assert Anthropic.normalize_usage(usage)["reasoning_tokens"] == 30
    end
  end

  describe "error_body/3" do
    test "maps kinds to Anthropic statuses (envelope members)" do
      expected = [
        invalid_request_error: 400,
        authentication_error: 401,
        permission_error: 403,
        not_found_error: 404,
        rate_limit_error: 429,
        api_error: 500,
        overloaded_error: 529
      ]

      for {kind, status} <- expected do
        assert {^status, %{"type" => "error", "error" => %{"type" => type, "message" => "boom"}}} =
                 Anthropic.error_body(kind, "boom", nil)

        assert type == to_string(kind)
      end
    end

    test "includes request_id when present and omits the key entirely when nil" do
      assert {404, body} =
               Anthropic.error_body(
                 :not_found_error,
                 "no such model",
                 "req_011CSHoEeqs5C35K2UUqR7Fy"
               )

      assert body == %{
               "type" => "error",
               "error" => %{"type" => "not_found_error", "message" => "no such model"},
               "request_id" => "req_011CSHoEeqs5C35K2UUqR7Fy"
             }

      assert {404, body} = Anthropic.error_body(:not_found_error, "no such model", nil)
      refute Map.has_key?(body, "request_id")
    end
  end

  describe "parse_request/1" do
    test "maps known fields and carries unknown top-level fields verbatim in ext" do
      body = %{
        "model" => "claude-opus-5",
        "max_tokens" => 1024,
        "system" => [%{"type" => "text", "text" => "You are a router test."}],
        "messages" => [%{"role" => "user", "content" => "hi"}],
        "tools" => [%{"name" => "get_weather", "input_schema" => %{"type" => "object"}}],
        "tool_choice" => %{"type" => "auto"},
        "temperature" => 0.7,
        "top_p" => 0.9,
        "top_k" => 5,
        "stop_sequences" => ["END"],
        "thinking" => %{"type" => "enabled", "budget_tokens" => 2048},
        "metadata" => %{"user_id" => "u1"},
        "stream" => true,
        "context_management" => %{"edits" => []},
        "output_config" => %{"effort" => "high"}
      }

      assert {:ok, %Chat.Request{} = req} = Anthropic.parse_request(body)

      assert req.model == "claude-opus-5"
      assert req.max_tokens == 1024
      # `system` must survive as the array it arrived as.
      assert req.system == [%{"type" => "text", "text" => "You are a router test."}]
      assert req.messages == [%{"role" => "user", "content" => "hi"}]
      assert req.tools == [%{"name" => "get_weather", "input_schema" => %{"type" => "object"}}]
      assert req.tool_choice == %{"type" => "auto"}
      assert req.temperature == 0.7
      assert req.top_p == 0.9
      assert req.top_k == 5
      assert req.stop_sequences == ["END"]
      assert req.thinking == %{"type" => "enabled", "budget_tokens" => 2048}
      assert req.metadata == %{"user_id" => "u1"}
      assert req.stream == true

      # Unknown fields are accepted and ignored — they ride in ext.
      assert req.ext == %{
               "context_management" => %{"edits" => []},
               "output_config" => %{"effort" => "high"}
             }
    end

    test "stream defaults to false and ext to empty when only known fields arrive" do
      assert {:ok, req} =
               Anthropic.parse_request(%{
                 "model" => "claude-haiku-4",
                 "messages" => [%{"role" => "user", "content" => "hi"}]
               })

      assert req.stream == false
      assert req.ext == %{}
    end

    test "rejects bodies missing required fields or with wrong types" do
      assert Anthropic.parse_request(%{"model" => "claude-opus-5"}) ==
               {:error, :invalid_request}

      assert Anthropic.parse_request(%{"messages" => []}) == {:error, :invalid_request}

      assert Anthropic.parse_request(%{"model" => 42, "messages" => []}) ==
               {:error, :invalid_request}

      assert Anthropic.parse_request(%{"model" => "m", "messages" => "not a list"}) ==
               {:error, :invalid_request}
    end
  end
end
