defmodule Ixway.Dialect.OpenAIChatTest do
  use ExUnit.Case, async: true

  alias Ixway.Chat
  alias Ixway.Dialect.OpenAIChat
  alias Ixway.Dialect.SSE

  describe "normalize_usage/1" do
    test "prompt_tokens includes cached tokens — the input-includes-cached discriminator" do
      usage = %{
        "prompt_tokens" => 2048,
        "completion_tokens" => 503,
        "total_tokens" => 2551,
        "prompt_tokens_details" => %{"cached_tokens" => 1800, "audio_tokens" => 0},
        "completion_tokens_details" => %{"reasoning_tokens" => 300, "audio_tokens" => 0}
      }

      assert OpenAIChat.normalize_usage(usage) == %{
               "input_tokens" => 2048,
               "output_tokens" => 503,
               "cache_read_tokens" => 1800,
               "cache_write_tokens" => nil,
               "cache_write_5m_tokens" => nil,
               "cache_write_1h_tokens" => nil,
               "reasoning_tokens" => 300,
               "input_includes_cached" => true
             }
    end

    test "preserves reported cache writes, including an explicit zero in Chat details" do
      usage = %{
        "input_tokens_details" => %{"cache_write_tokens" => 9},
        "prompt_tokens_details" => %{"cache_write_tokens" => 0}
      }

      assert OpenAIChat.normalize_usage(usage)["cache_write_tokens"] == 0

      assert OpenAIChat.normalize_usage(Map.delete(usage, "prompt_tokens_details"))[
               "cache_write_tokens"
             ] == 9
    end

    test "DeepSeek prompt_cache_hit_tokens variant maps to cache_read" do
      # DeepSeek: prompt_tokens == hit + miss — still input-includes-cached.
      usage = %{
        "prompt_tokens" => 100,
        "completion_tokens" => 50,
        "total_tokens" => 150,
        "prompt_cache_hit_tokens" => 80,
        "prompt_cache_miss_tokens" => 20
      }

      normalized = OpenAIChat.normalize_usage(usage)

      assert normalized["cache_read_tokens"] == 80
      assert normalized["input_tokens"] == 100
      assert normalized["input_includes_cached"] == true
    end

    test "thinking counted only in total_tokens settles as output and reasoning" do
      # Gemini's OpenAI-compatible endpoint, recorded 2026-11-29 (gemma-4-31b-it
      # and gemini-3.5-flash-lite at high effort): no reasoning detail at all.
      for {usage, output} <- [
            {%{"completion_tokens" => 0, "prompt_tokens" => 7, "total_tokens" => 36}, 29},
            {%{"completion_tokens" => 2, "prompt_tokens" => 11, "total_tokens" => 394}, 383}
          ] do
        normalized = OpenAIChat.normalize_usage(usage)
        assert normalized["input_tokens"] == usage["prompt_tokens"]
        assert normalized["output_tokens"] == output

        assert normalized["reasoning_tokens"] ==
                 usage["total_tokens"] - usage["prompt_tokens"] - usage["completion_tokens"]
      end
    end

    test "reasoning reported beside a completion count that excludes it is added once" do
      usage = %{
        "prompt_tokens" => 10,
        "completion_tokens" => 4,
        "total_tokens" => 314,
        "completion_tokens_details" => %{"reasoning_tokens" => 300}
      }

      normalized = OpenAIChat.normalize_usage(usage)
      assert normalized["output_tokens"] == 304
      assert normalized["reasoning_tokens"] == 300
    end

    test "preserves absent fields as nil, never 0" do
      usage = %{"prompt_tokens" => 8, "completion_tokens" => 7, "total_tokens" => 15}

      assert OpenAIChat.normalize_usage(usage) == %{
               "input_tokens" => 8,
               "output_tokens" => 7,
               "cache_read_tokens" => nil,
               "cache_write_tokens" => nil,
               "cache_write_5m_tokens" => nil,
               "cache_write_1h_tokens" => nil,
               "reasoning_tokens" => nil,
               "input_includes_cached" => true
             }
    end
  end

  describe "extract_usage/3 stream" do
    test "extracts usage from the final empty-choices chunk, ignoring usage:null chunks" do
      # The streaming shape: with stream_options.include_usage, every content chunk
      # carries "usage": null and the final chunk has empty choices + usage.
      stream = ~S"""
      data: {"id":"chatcmpl-123","object":"chat.completion.chunk","created":1694268190,"model":"gpt-4o-mini","choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":null}],"usage":null}

      data: {"id":"chatcmpl-123","object":"chat.completion.chunk","created":1694268190,"model":"gpt-4o-mini","choices":[{"index":0,"delta":{"content":"Hello"},"finish_reason":null}],"usage":null}

      data: {"id":"chatcmpl-123","object":"chat.completion.chunk","created":1694268190,"model":"gpt-4o-mini","choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":null}

      data: {"id":"chatcmpl-123","object":"chat.completion.chunk","created":1694268190,"model":"gpt-4o-mini","choices":[],"usage":{"prompt_tokens":8,"completion_tokens":7,"total_tokens":15}}

      data: [DONE]
      """

      assert {normalized, verbatim} = OpenAIChat.extract_usage(true, 200, stream)

      assert normalized == %{
               "input_tokens" => 8,
               "output_tokens" => 7,
               "cache_read_tokens" => nil,
               "cache_write_tokens" => nil,
               "cache_write_5m_tokens" => nil,
               "cache_write_1h_tokens" => nil,
               "reasoning_tokens" => nil,
               "input_includes_cached" => true
             }

      assert verbatim == %{"prompt_tokens" => 8, "completion_tokens" => 7, "total_tokens" => 15}
    end

    test "a stream with no usage chunk yields {nil, nil}; [DONE] does not break parsing" do
      stream = ~S"""
      data: {"id":"chatcmpl-9","object":"chat.completion.chunk","created":1694268190,"model":"gpt-4o-mini","choices":[{"index":0,"delta":{"role":"assistant","content":"Hi"},"finish_reason":null}]}

      data: {"id":"chatcmpl-9","object":"chat.completion.chunk","created":1694268190,"model":"gpt-4o-mini","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

      data: [DONE]
      """

      assert OpenAIChat.extract_usage(true, 200, stream) == {nil, nil}
    end
  end

  describe "extract_usage_from_events/2" do
    @usage_chunk_stream ~S"""
    data: {"id":"chatcmpl-123","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"Hi"},"finish_reason":null}],"usage":null}

    data: {"id":"chatcmpl-123","object":"chat.completion.chunk","choices":[],"usage":{"prompt_tokens":8,"completion_tokens":7,"total_tokens":15}}

    data: [DONE]
    """

    test "extracts from parsed events exactly like the byte-taking entry point" do
      events = SSE.parse_json(@usage_chunk_stream)

      assert {normalized, verbatim} = OpenAIChat.extract_usage_from_events(200, events)
      assert normalized["input_tokens"] == 8
      assert normalized["output_tokens"] == 7
      assert {normalized, verbatim} == OpenAIChat.extract_usage(true, 200, @usage_chunk_stream)
    end

    test "an error status yields {nil, nil} even when the events carry usage" do
      events = SSE.parse_json(@usage_chunk_stream)

      assert OpenAIChat.extract_usage_from_events(429, events) == {nil, nil}
    end

    test "an event list without a usage chunk yields {nil, nil}" do
      events = SSE.parse_json("data: {\"choices\":[]}\n\ndata: [DONE]\n\n")

      assert OpenAIChat.extract_usage_from_events(200, events) == {nil, nil}
      assert OpenAIChat.extract_usage_from_events(nil, []) == {nil, nil}
    end
  end

  describe "extract_usage/3 non-stream and guards" do
    test "extracts usage from a complete chat.completion body" do
      body =
        ~S({"id":"chatcmpl-123","object":"chat.completion","model":"gpt-4o-mini",) <>
          ~S("choices":[{"index":0,"message":{"role":"assistant","content":"Hello"},"finish_reason":"stop"}],) <>
          ~S("usage":{"prompt_tokens":57,"completion_tokens":17,"total_tokens":74,) <>
          ~S("prompt_tokens_details":{"cached_tokens":0,"audio_tokens":0},) <>
          ~S("completion_tokens_details":{"reasoning_tokens":0,"audio_tokens":0}}})

      assert {normalized, _verbatim} = OpenAIChat.extract_usage(false, 200, body)

      assert normalized["input_tokens"] == 57
      assert normalized["output_tokens"] == 17
      # 0 was explicitly on the wire — kept as 0, not nil.
      assert normalized["cache_read_tokens"] == 0
      assert normalized["reasoning_tokens"] == 0
      assert normalized["input_includes_cached"] == true
    end

    test "returns {nil, nil} for error statuses, nil, and empty bodies" do
      error_body = ~S({"error":{"message":"boom","type":"api_error","param":null,"code":null}})

      assert OpenAIChat.extract_usage(false, 500, error_body) == {nil, nil}
      assert OpenAIChat.extract_usage(true, 429, "data: {}\n\n") == {nil, nil}
      assert OpenAIChat.extract_usage(false, 200, nil) == {nil, nil}
      assert OpenAIChat.extract_usage(true, 200, "") == {nil, nil}
    end
  end

  describe "parse_request/1" do
    test "hoists system and developer messages, joining them with blank lines" do
      body = %{
        "model" => "gpt-4o-mini",
        "messages" => [
          %{"role" => "system", "content" => "Be brief."},
          %{
            "role" => "developer",
            "content" => [
              %{"type" => "text", "text" => "Use "},
              %{"type" => "text", "text" => "tools."}
            ]
          },
          %{"role" => "user", "content" => "hi"},
          %{"role" => "assistant", "content" => "hello"}
        ]
      }

      assert {:ok, %Chat.Request{} = req} = OpenAIChat.parse_request(body)

      # Content-parts arrays are flattened; hoisted blocks join with "\n\n".
      assert req.system == "Be brief.\n\nUse tools."

      assert req.messages == [
               %{"role" => "user", "content" => "hi"},
               %{"role" => "assistant", "content" => "hello"}
             ]
    end

    test "no system messages leaves system nil" do
      assert {:ok, req} =
               OpenAIChat.parse_request(%{
                 "model" => "gpt-4o-mini",
                 "messages" => [%{"role" => "user", "content" => "hi"}]
               })

      assert req.system == nil
    end

    test "wraps a string stop into a list and passes a list through" do
      base = %{"model" => "gpt-4o-mini", "messages" => []}

      assert {:ok, req} = OpenAIChat.parse_request(Map.put(base, "stop", "END"))
      assert req.stop_sequences == ["END"]

      assert {:ok, req} = OpenAIChat.parse_request(Map.put(base, "stop", ["a", "b"]))
      assert req.stop_sequences == ["a", "b"]
    end

    test "prefers max_completion_tokens over deprecated max_tokens" do
      base = %{"model" => "gpt-4o-mini", "messages" => []}

      assert {:ok, req} =
               OpenAIChat.parse_request(
                 Map.merge(base, %{"max_completion_tokens" => 200, "max_tokens" => 100})
               )

      assert req.max_tokens == 200

      assert {:ok, req} = OpenAIChat.parse_request(Map.put(base, "max_tokens", 100))
      assert req.max_tokens == 100
    end

    test "carries unknown top-level fields verbatim in ext" do
      assert {:ok, req} =
               OpenAIChat.parse_request(%{
                 "model" => "gpt-4o-mini",
                 "messages" => [],
                 "seed" => 42,
                 "logit_bias" => %{"50256" => -100}
               })

      assert req.ext == %{"seed" => 42, "logit_bias" => %{"50256" => -100}}
    end

    test "rejects bodies missing required fields" do
      assert OpenAIChat.parse_request(%{"model" => "gpt-4o-mini"}) == {:error, :invalid_request}
      assert OpenAIChat.parse_request(%{"messages" => []}) == {:error, :invalid_request}

      assert OpenAIChat.parse_request(%{"model" => "gpt-4o-mini", "messages" => "nope"}) ==
               {:error, :invalid_request}
    end
  end

  describe "error_body/3" do
    test "shapes the OpenAI error envelope with param and code present-but-null" do
      assert {401, body} = OpenAIChat.error_body(:authentication_error, "bad key", "req_123")

      assert body == %{
               "error" => %{
                 "message" => "bad key",
                 "type" => "authentication_error",
                 "param" => nil,
                 "code" => nil
               }
             }
    end

    test "maps kinds to OpenAI statuses, including 503 for overloaded (not 529)" do
      expected = [
        invalid_request_error: 400,
        authentication_error: 401,
        permission_error: 403,
        not_found_error: 404,
        rate_limit_error: 429,
        api_error: 500,
        overloaded_error: 503
      ]

      for {kind, status} <- expected do
        assert {^status, %{"error" => %{"type" => type, "message" => "boom"}}} =
                 OpenAIChat.error_body(kind, "boom", nil)

        assert type == to_string(kind)
      end
    end
  end
end
