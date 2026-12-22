defmodule Ixway.Dialect.GeminiTest do
  @moduledoc """
  The Gemini dialect's pure parts (ADR-0294), against the recorded wire
  samples in `test/fixtures/gemini` unless a test says it is constructed.
  """

  use ExUnit.Case, async: true

  alias Ixway.Dialect.Gemini
  alias Ixway.Egress.{GeminiSSEEncoder, StreamEnd}
  alias Ixway.Gateway.Backend
  alias Ixway.GeminiWireStub
  alias Ixway.Observe.{Blocks, Replay}
  alias IxwayWeb.MachineApi

  defp fixture(name), do: GeminiWireStub.fixture(name)

  describe "route/4" do
    test "reads model, method, version and SSE framing from the path" do
      assert {:chat,
              %{model: "gemini-3.8-flash", method: :generate, version: "v1beta", sse: false}} =
               Gemini.route(
                 "POST",
                 "/v1beta/models/gemini-3.8-flash:generateContent",
                 "/v1beta/models/gemini-3.8-flash:generateContent",
                 ""
               )

      assert {:chat, %{method: :stream, sse: true}} =
               Gemini.route(
                 "POST",
                 "/v1beta/models/m:streamGenerateContent",
                 "/v1beta/models/m:streamGenerateContent",
                 "alt=sse&key=k"
               )

      assert {:chat, %{method: :stream, sse: false}} =
               Gemini.route(
                 "POST",
                 "/v1beta/models/m:streamGenerateContent",
                 "/v1beta/models/m:streamGenerateContent",
                 ""
               )

      assert {:count_tokens, %{method: :count_tokens}} =
               Gemini.route(
                 "POST",
                 "/v1beta/models/m:countTokens",
                 "/v1beta/models/m:countTokens",
                 ""
               )

      # `/v1/models/...` normalizes to the bare form; the raw path keeps v1.
      assert {:chat, %{model: "m", version: "v1"}} =
               Gemini.route(
                 "POST",
                 "/models/m%3AgenerateContent",
                 "/v1/models/m%3AgenerateContent",
                 ""
               )
    end

    test "listing, and what is not a Gemini route" do
      assert {:models, nil} = Gemini.route("GET", "/v1beta/models", "/v1beta/models", "")
      assert {:models, "m"} = Gemini.route("GET", "/v1beta/models/m", "/v1beta/models/m", "")
      assert nil == Gemini.route("GET", "/models", "/v1/models", "")
      assert nil == Gemini.route("POST", "/v1beta/tunedModels/x:generateContent", "", "")
      assert nil == Gemini.route("POST", "/v1beta/models/m:embedContent", "", "")
      assert nil == Gemini.route("POST", "/messages", "/v1/messages", "")
    end
  end

  describe "the key query parameter" do
    test "is read for authentication and never forwarded" do
      assert Gemini.query_key("alt=sse&key=ixk_abc") == "ixk_abc"
      assert Gemini.query_key("alt=sse") == nil
      assert Gemini.forwardable_query("alt=sse&key=ixk_abc") == "alt=sse"
      assert Gemini.forwardable_query("key=ixk_abc&alt=sse") == "alt=sse"
      assert Gemini.forwardable_query("k%65y=ixk_abc&alt=sse") == "alt=sse"
      assert Gemini.forwardable_query("monkey=1&alt=sse") == "monkey=1&alt=sse"
      assert Gemini.forwardable_query("") == ""
    end
  end

  describe "the projection" do
    test "mixed media, code execution and unrecognized parts retain their order and kind" do
      parts = [
        %{"inline_data" => %{"mime_type" => "image/png", "data" => "YQ=="}},
        %{"fileData" => %{"mimeType" => "audio/wav", "fileUri" => "gs://bucket/intro"}},
        %{"file_data" => %{"file_uri" => "gs://bucket/document"}},
        %{"executableCode" => %{"language" => "PYTHON", "code" => "print(2)"}},
        %{"codeExecutionResult" => %{"output" => "2"}},
        %{"thoughtSignature" => "opaque"},
        %{"providerExtension" => %{"value" => 1}},
        nil
      ]

      body = %{"system_instruction" => "Keep order", "contents" => [nil, %{"parts" => parts}]}

      assert %{
               "system" => [%{"text" => "Keep order"}],
               "messages" => [
                 %{"role" => "user", "content" => [image, audio, file, code, result, extension]}
               ]
             } = Gemini.block_sections(body)

      assert %{"type" => "image", "source" => %{"type" => "base64", "data" => "YQ=="}} = image

      assert %{
               "type" => "document",
               "source" => %{"url" => "gs://bucket/intro", "media_type" => "audio/wav"}
             } = audio

      assert file["source"]["media_type"] == "application/octet-stream"
      assert code["text"] == "```python\nprint(2)\n```"
      assert result["text"] == "2"
      assert extension == %{"type" => "gemini_providerExtension"}
    end

    test "one forced declaration and generation settings survive the snake case envelope" do
      body = %{
        "contents" => [%{"parts" => [%{"text" => "weather"}]}],
        "tools" => [nil, %{"function_declarations" => [%{"name" => "forecast"}]}],
        "generation_config" => %{
          "temperature" => 0.1,
          "top_p" => 0.7,
          "stopSequences" => ["end", 42]
        }
      }

      assert %{
               "temperature" => 0.1,
               "top_p" => 0.7,
               "stop_sequences" => ["end"],
               "tools" => [%{"input_schema" => %{"type" => "object", "properties" => %{}}}]
             } = Gemini.project(body, nil)

      assert {:error, :invalid_request} = Gemini.parse_request(body)
      routed = Gemini.project(body, %{model: "gemini-local", method: :generate})
      assert {:ok, chat} = Gemini.parse_request(routed)
      assert chat.model == "gemini-local"
      assert chat.ext == %{}

      for {mode, expected} <- [
            {"NONE", %{"type" => "none"}},
            {"AUTO", %{"type" => "auto"}},
            {"ANY", %{"type" => "tool", "name" => "forecast"}},
            {"unknown", nil}
          ] do
        calling = %{"mode" => mode, "allowed_function_names" => "forecast"}
        config = %{"function_calling_config" => calling}

        assert Gemini.project(Map.put(body, "tool_config", config), nil)["tool_choice"] ==
                 expected
      end
    end

    test "thought fragments coalesce separately and unnamed replies consume pending IDs newest first" do
      call = fn id -> %{"functionCall" => %{"id" => id, "name" => "forecast"}} end
      answer = %{"functionResponse" => %{"name" => "forecast", "response" => %{"degrees" => 12}}}

      parts = [
        %{"thought" => true, "text" => "first "},
        %{"thought" => true, "text" => "second"},
        %{"text" => "visible"},
        call.("old"),
        call.("new"),
        answer,
        answer,
        answer
      ]

      assert [
               %{"thinking" => "first second"},
               %{"text" => "visible"},
               _,
               _,
               latest,
               prior,
               orphan
             ] =
               Gemini.response_blocks(parts)

      assert latest["tool_use_id"] == "new"
      assert prior["tool_use_id"] == "old"
      assert "gemini_call_" <> _ = orphan["tool_use_id"]
      assert Jason.decode!(latest["content"]) == %{"degrees" => 12}
    end

    test "recorded text request: system instruction, user turn, output cap and thinking" do
      projected =
        fixture("request_text.json")
        |> Jason.decode!()
        |> Gemini.project(%{model: "gemini-3.8-flash", method: :stream})

      assert projected["model"] == "gemini-3.8-flash"
      assert projected["stream"] == true

      assert projected["system"] == [
               %{"type" => "text", "text" => "Answer in one short sentence."}
             ]

      assert projected["messages"] == [
               %{
                 "role" => "user",
                 "content" => [
                   %{"type" => "text", "text" => "What colour is the sky on a clear day?"}
                 ]
               }
             ]

      assert projected["max_tokens"] == 200
      assert projected["thinking"] == %{"type" => "enabled", "budget_tokens" => 128}
      assert projected["include_thoughts"] == true
      assert {:ok, chat} = Gemini.parse_request(projected)
      assert chat.max_tokens == 200 and chat.stream
    end

    test "recorded tool request: OpenAPI types lowered, a forced call, thinking off" do
      projected = fixture("request_tool.json") |> Jason.decode!() |> Gemini.project(nil)

      assert projected["tools"] == [
               %{
                 "name" => "get_weather",
                 "description" => "Weather for a city",
                 "input_schema" => %{
                   "type" => "object",
                   "properties" => %{"city" => %{"type" => "string"}},
                   "required" => ["city"]
                 }
               }
             ]

      assert projected["tool_choice"] == %{"type" => "any"}
      assert projected["thinking"] == %{"type" => "disabled"}
    end

    test "constructed: id-less calls pair with their answers; media and built-ins keep their kind" do
      body = %{
        "contents" => [
          %{
            "role" => "user",
            "parts" => [%{"inlineData" => %{"mimeType" => "image/png", "data" => "AAAA"}}]
          },
          %{
            "role" => "model",
            "parts" => [
              %{"functionCall" => %{"name" => "ls", "args" => %{"d" => "."}}},
              %{"text" => "t", "thought" => true}
            ]
          },
          %{
            "role" => "user",
            "parts" => [
              %{"functionResponse" => %{"name" => "ls", "response" => %{"error" => "denied"}}}
            ]
          }
        ],
        "tools" => [%{"googleSearch" => %{}}]
      }

      %{"messages" => [image, call, answer], "tools" => tools} = Gemini.block_sections(body)

      assert [
               %{
                 "type" => "image",
                 "source" => %{"type" => "base64", "media_type" => "image/png"}
               }
             ] = image["content"]

      assert [%{"type" => "tool_use", "id" => id, "name" => "ls"}, %{"type" => "thinking"}] =
               call["content"]

      assert call["role"] == "assistant"

      assert [
               %{
                 "type" => "tool_result",
                 "tool_use_id" => ^id,
                 "content" => "denied",
                 "is_error" => true
               }
             ] = answer["content"]

      assert tools == [%{"type" => "gemini_builtin", "builtin" => "googleSearch"}]
      # Derived ids are stable: the same call hashes the same everywhere.
      assert Gemini.block_sections(body)["messages"] |> Enum.at(1) == call
    end

    test "a recorded model turn hashes the same as a response and as replayed history" do
      for {name, streamed} <- [{"generate_tool.json", false}, {"stream_tool.sse", true}] do
        body = fixture(name)
        {:ok, response} = Replay.response(body, :gemini, stream: streamed, http_status: 200)

        assert [%{"type" => "tool_use", "name" => "get_weather", "input" => %{"city" => "Paris"}}] =
                 response.blocks

        assert response.stop_reason == "STOP"
        refute response.interrupted

        # The client replays the candidate's parts exactly as received.
        parts =
          body
          |> Gemini.chunks()
          |> Enum.flat_map(&get_in(&1, ["candidates", Access.at(0), "content", "parts"]))

        next = %{
          "contents" => [
            %{"role" => "user", "parts" => [%{"text" => "weather?"}]},
            %{"role" => "model", "parts" => parts}
          ]
        }

        history =
          next |> Blocks.walk() |> Enum.filter(&(&1.role == "assistant")) |> Enum.map(& &1.hash)

        assert history == Enum.map(Blocks.walk_response(response.blocks), & &1.hash)
      end
    end
  end

  describe "usage" do
    test "thought-only usage, missing meters and provider errors stay distinguishable" do
      assert %{"input_tokens" => nil, "output_tokens" => 8} =
               Gemini.normalize_usage(%{"thoughtsTokenCount" => 8})

      assert %{"input_tokens" => 7, "output_tokens" => 0} =
               Gemini.normalize_usage(%{"promptTokenCount" => 7, "totalTokenCount" => 7})

      assert %{"input_tokens" => nil, "output_tokens" => nil} = Gemini.normalize_usage(%{})

      assert Gemini.extract_usage_from_events(429, [
               %{json: %{"usageMetadata" => %{"promptTokenCount" => 7}}}
             ]) == {nil, nil}

      for body <- [nil, "", "{broken", "[incomplete"], do: assert(Gemini.chunks(body) == [])
    end

    test "recorded buffered, SSE and array responses" do
      assert {%{"input_tokens" => 17, "output_tokens" => 9, "reasoning_tokens" => nil},
              %{"totalTokenCount" => 26}} =
               Gemini.extract_usage(false, 200, fixture("generate_text.json"))

      assert {%{"input_tokens" => 17, "output_tokens" => 9}, _} =
               Gemini.extract_usage(true, 200, fixture("stream_text.sse"))

      assert {%{"input_tokens" => 17, "output_tokens" => 9}, _} =
               Gemini.extract_usage(true, 200, fixture("stream_text_array.json"))

      # 5 candidates + 63 thoughts in the recorded final chunk.
      assert {%{"input_tokens" => 40, "output_tokens" => 68, "reasoning_tokens" => 63}, _} =
               Gemini.extract_usage(true, 200, fixture("stream_thinking.sse"))
    end

    test "errors and absent usage stay unknown, never zero" do
      assert {nil, nil} = Gemini.extract_usage(false, 400, fixture("error_invalid_key.json"))
      assert {nil, nil} = Gemini.extract_usage(false, 200, fixture("count_tokens.json"))
      assert {nil, nil} = Gemini.extract_usage(false, 200, "")
    end

    test "constructed: cached content and tool-use prompt tokens" do
      usage =
        Gemini.normalize_usage(%{
          "promptTokenCount" => 2157,
          "cachedContentTokenCount" => 2048,
          "toolUsePromptTokenCount" => 10,
          "candidatesTokenCount" => 1,
          "totalTokenCount" => 2168
        })

      assert usage["input_tokens"] == 2167
      assert usage["cache_read_tokens"] == 2048
      assert usage["input_includes_cached"] == true
      assert usage["output_tokens"] == 1
      assert usage["cache_write_tokens"] == nil
    end
  end

  describe "stream ends" do
    test "a dispatched safety block is terminal but an unfinished frame or echoed marker is not" do
      block = ~s(data: {"promptFeedback":{"blockReason":"SAFETY"}})
      assert Gemini.terminated?(block <> "\n\n")
      refute Gemini.terminated?(block)
      refute Gemini.terminated?("data: finishReason\n\n")
      refute Gemini.terminated?(~s(data: {"text":"finishReason"}\n\n))
      assert Gemini.terminated?(~s({"candidates":[]}))
    end

    test "recorded streams are terminated; a cut one is not" do
      assert StreamEnd.terminated?(:gemini, fixture("stream_text.sse"))
      assert StreamEnd.terminated?(:gemini, fixture("stream_tool.sse"))
      assert StreamEnd.terminated?(:gemini, fixture("stream_text_array.json"))

      [first | _] = String.split(fixture("stream_text.sse"), "\r\n\r\n", trim: true)
      refute StreamEnd.terminated?(:gemini, first <> "\r\n\r\n")

      refute StreamEnd.terminated?(
               :gemini,
               String.trim_trailing(fixture("stream_text_array.json"))
               |> String.trim_trailing("]")
             )
    end

    test "the in-band error frame is data-only and Google-shaped" do
      frame = StreamEnd.cut_frame(:gemini, "cut")
      assert "data: " <> json = frame

      assert %{"error" => %{"code" => 500, "message" => "cut", "status" => "INTERNAL"}} =
               Jason.decode!(json)

      assert String.ends_with?(frame, "\r\n\r\n")
      assert StreamEnd.error_event?(:gemini, frame)
    end
  end

  describe "error_body/3" do
    test "translated errors use Google's canonical status, including upstream timeouts and overload" do
      statuses = %{
        400 => "INVALID_ARGUMENT",
        401 => "UNAUTHENTICATED",
        403 => "PERMISSION_DENIED",
        404 => "NOT_FOUND",
        409 => "ABORTED",
        413 => "INVALID_ARGUMENT",
        429 => "RESOURCE_EXHAUSTED",
        499 => "CANCELLED",
        502 => "UNAVAILABLE",
        503 => "UNAVAILABLE",
        529 => "UNAVAILABLE",
        504 => "DEADLINE_EXCEEDED",
        422 => "FAILED_PRECONDITION",
        500 => "INTERNAL"
      }

      for {http, status} <- statuses, do: assert(Gemini.google_status(http) == status)
    end

    test "matches the recorded envelope's keys" do
      recorded = fixture("error_invalid_key.json") |> Jason.decode!()
      {400, ours} = Gemini.error_body(:invalid_request_error, "bad", nil)
      assert Map.keys(ours["error"]) -- Map.keys(recorded["error"]) == []

      assert {401, %{"error" => %{"status" => "UNAUTHENTICATED"}}} =
               Gemini.error_body(:authentication_error, "x", nil)

      assert {429, %{"error" => %{"status" => "RESOURCE_EXHAUSTED"}}} =
               Gemini.error_body(:rate_limit_error, "x", nil)

      assert {503, %{"error" => %{"status" => "UNAVAILABLE"}}} =
               Gemini.error_body(:overloaded_error, "x", nil)
    end
  end

  describe "machine API ownership" do
    test "Gemini paths are claimed and answer Google's envelope" do
      assert MachineApi.api_surface?("/v1beta/models/m:generateContent")
      assert MachineApi.api_surface?("/v1beta/files")

      assert %{"error" => %{"code" => 500, "status" => "INTERNAL", "message" => "boom"}} =
               MachineApi.error_body("/v1beta/models/m:generateContent", 500, "boom")

      assert %{"error" => %{"status" => "NOT_FOUND"}} =
               MachineApi.error_body("/v1/models/m:streamGenerateContent", 404, "x")

      # The OpenAI listing keeps OpenAI's shape.
      assert %{"error" => %{"type" => "not_found_error"}} =
               MachineApi.error_body("/v1/models", 404, "x")
    end

    test "a Gemini-wire backend is the provider-native Google one" do
      assert Backend.gemini_wire?(%{provider: :google, dialect: nil})
      refute Backend.gemini_wire?(%{provider: :google, dialect: :openai_chat})
      refute Backend.gemini_wire?(%{provider: :google_vertex, dialect: nil})
      refute Backend.gemini_wire?(%{provider: :google, transport_provider: :openai})

      assert Gemini.api_root("https://generativelanguage.googleapis.com/v1beta/") ==
               "https://generativelanguage.googleapis.com"

      assert Gemini.api_root(nil) == "https://generativelanguage.googleapis.com"
    end
  end

  describe "GeminiSSEEncoder" do
    test "text, thoughts and buffered calls end in one final chunk with usage" do
      encoder = GeminiSSEEncoder.new("ixway-1", "claude-haiku-4-5")
      {[], encoder} = GeminiSSEEncoder.message_start(encoder)
      {[text], encoder} = GeminiSSEEncoder.text_delta(encoder, "Hi")
      {[thought], encoder} = GeminiSSEEncoder.reasoning_delta(encoder, "hmm")
      {[], encoder} = GeminiSSEEncoder.tool_call_start(encoder, 0, "call_1", "ls")
      {[], encoder} = GeminiSSEEncoder.tool_call_delta(encoder, 0, ~s|{"d":|)
      {[], encoder} = GeminiSSEEncoder.tool_call_delta(encoder, 0, ~s|"."}|)
      {[], encoder} = GeminiSSEEncoder.tool_call_delta(encoder, 9, "ignored")

      usage = %{
        "input_tokens" => 5,
        "cache_read_input_tokens" => 3,
        "cache_creation_input_tokens" => 0,
        "output_tokens" => 4
      }

      {[final], _} = GeminiSSEEncoder.finish(encoder, :tool_calls, usage)

      decode = fn "data: " <> json -> Jason.decode!(String.trim_trailing(json)) end

      assert %{"candidates" => [%{"content" => %{"parts" => [%{"text" => "Hi"}]}}]} =
               decode.(text)

      refute Map.has_key?(decode.(text), "usageMetadata")

      assert %{"candidates" => [%{"content" => %{"parts" => [%{"thought" => true}]}}]} =
               decode.(thought)

      assert %{
               "candidates" => [
                 %{
                   "finishReason" => "STOP",
                   "content" => %{
                     "parts" => [
                       %{
                         "functionCall" => %{
                           "id" => "call_1",
                           "name" => "ls",
                           "args" => %{"d" => "."}
                         }
                       }
                     ]
                   }
                 }
               ],
               "usageMetadata" => %{
                 "promptTokenCount" => 8,
                 "cachedContentTokenCount" => 3,
                 "candidatesTokenCount" => 4,
                 "totalTokenCount" => 12
               },
               "modelVersion" => "claude-haiku-4-5"
             } = decode.(final)
    end

    test "unknown usage is omitted and a length stop is MAX_TOKENS" do
      {[final], _} = GeminiSSEEncoder.finish(GeminiSSEEncoder.new("i", "m"), :length, nil)
      body = Jason.decode!(String.trim_leading(final, "data: "))
      refute Map.has_key?(body, "usageMetadata")
      assert [%{"finishReason" => "MAX_TOKENS"}] = body["candidates"]
    end
  end
end
