defmodule IxwayWeb.Plugs.GatewayGeminiTest do
  @moduledoc """
  Gemini API ingress (ADR-0294): `/v1beta/models/{model}:{method}`, as
  Gemini CLI and the Google GenAI SDKs send it.

  It has to prove four things. An Ixway key presented the Gemini way
  (`x-goog-api-key`, `?key=`) authenticates and never reaches a provider. A
  Gemini-wire backend gets the client's exact bytes at a URL naming the
  routed model, and the client gets Google's exact bytes back; the upstream
  bytes here are the recorded samples in `test/fixtures/gemini`. Settlement
  reads Google's usage in all three framings and threads the turn. And
  another backend serves the request translated, in Gemini's response shape,
  or is skipped where no translation exists.
  """

  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Bench.StubProvider
  alias Ixway.CompatibleStubProvider, as: CompatibleStub
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.GeminiWireStub
  alias Ixway.Observe
  alias Ixway.Observe.{CaptureBody, RawCapture, RequestRecord}
  alias Ixway.OpenAIStubProvider
  alias IxwayWeb.Plugs.Gateway

  @model "gemini-3.8-flash"
  @upstream_key "AIza-gemini-upstream-test-0123456789"
  @key_env "IXWAY_TEST_GEMINI_UPSTREAM_KEY"

  setup do
    on_exit(fn -> Observe.sync() end)

    gemini = GeminiWireStub.start(notify: self())
    gemini_versioned = GeminiWireStub.start(notify: self())
    gemini_down = GeminiWireStub.start(always: "error-503", notify: self())
    anthropic = StubProvider.start(notify: self())
    openai_tools = OpenAIStubProvider.start(always: "stream-tools", notify: self())
    original = Application.get_env(:ixway, Ixway.Gateway)
    System.put_env(@key_env, @upstream_key)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "gemini-down",
          provider: :google,
          engine: :cloud,
          base_url: gemini_down,
          auth: {:google_api_key, {:env, @key_env}},
          models: ["gemini-failover"],
          priority: 10
        },
        %{
          id: "gemini-wire",
          provider: :google,
          engine: :cloud,
          base_url: gemini,
          auth: {:google_api_key, {:env, @key_env}},
          models: [@model, "gemini-failover"],
          priority: 20
        },
        # ReqLLM's Google base carries the version; the relay strips it.
        %{
          id: "gemini-versioned",
          provider: :google,
          engine: :cloud,
          base_url: gemini_versioned <> "/v1beta",
          auth: {:google_api_key, {:env, @key_env}},
          models: ["gemini-versioned"]
        },
        %{
          id: "claude",
          dialect: :anthropic,
          engine: :cloud,
          base_url: anthropic,
          auth: :none,
          models: ["claude-haiku-4-5"]
        },
        %{
          id: "openai-tools",
          dialect: :openai_chat,
          engine: :cloud,
          base_url: openai_tools,
          auth: :none,
          models: ["gpt-tools"]
        }
      ],
      aliases: [
        %{name: "gemini-alias", targets: [%{backend: "gemini-wire", model: @model}]}
      ],
      baseline: nil,
      raw_capture: true
    )

    Registry.reload()

    on_exit(fn ->
      System.delete_env(@key_env)
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, _key, token} = Keys.create_key(%{name: "gemini-#{System.unique_integer([:positive])}"})
    %{token: token}
  end

  defp request_text, do: GeminiWireStub.fixture("request_text.json")
  defp request_tool, do: GeminiWireStub.fixture("request_tool.json")

  defp gemini(token, path, raw_body, opts \\ []) do
    method = Keyword.get(opts, :method, :post)

    conn(method, path, raw_body)
    |> put_req_header("content-type", "application/json")
    |> then(fn conn ->
      case Keyword.get(opts, :present, :header) do
        :header when is_binary(token) -> put_req_header(conn, "x-goog-api-key", token)
        _ -> conn
      end
    end)
    |> then(fn conn ->
      Enum.reduce(Keyword.get(opts, :headers, []), conn, fn {name, value}, conn ->
        put_req_header(conn, name, value)
      end)
    end)
    |> put_req_header("x-ixway-session-id", Keyword.get(opts, :session, session()))
    |> Gateway.call([])
  end

  defp session, do: "gemini-#{System.unique_integer([:positive])}"

  defp settled(session_id) do
    Observe.sync()
    Repo.one!(from r in RequestRecord, where: r.session_id == ^session_id)
  end

  defp header(headers, name), do: for({^name, value} <- headers, do: value)

  defp refute_token_anywhere(hit, token) do
    refute hit.query =~ token
    refute hit.body =~ token
    refute Enum.any?(hit.headers, fn {_name, value} -> String.contains?(value, token) end)
  end

  describe "passthrough to a Gemini-wire backend" do
    test "generateContent: the client's bytes up, Google's bytes back, the backend's key", %{
      token: token
    } do
      raw = request_text()
      session = session()
      conn = gemini(token, "/v1beta/models/#{@model}:generateContent", raw, session: session)

      assert conn.status == 200
      assert conn.resp_body == GeminiWireStub.fixture("generate_text.json")
      assert get_resp_header(conn, "x-ixway-request-id") != []

      assert_receive {:gemini_stub_hit, "generate-text", hit}
      assert hit.path == "/v1beta/models/#{@model}:generateContent"
      assert hit.body == raw
      assert header(hit.headers, "x-goog-api-key") == [@upstream_key]
      refute_token_anywhere(hit, token)

      row = settled(session)
      assert row.ingress_dialect == "gemini"
      assert row.egress_path == "passthrough"
      assert row.backend_id == "gemini-wire"
      assert row.status == "ok"
      assert row.usage["input_tokens"] == 17
      assert row.usage["output_tokens"] == 9
      assert row.usage["input_includes_cached"] == true
      assert row.usage_json["totalTokenCount"] == 26
    end

    test "streamGenerateContent?alt=sse relays every recorded byte; ?key= authenticates and is never forwarded",
         %{token: token} do
      session = session()

      conn =
        gemini(
          nil,
          "/v1beta/models/#{@model}:streamGenerateContent?alt=sse&key=#{token}",
          GeminiWireStub.fixture("request_thinking.json"),
          session: session,
          present: :query,
          headers: [{"x-stub-scenario", "stream-thinking"}]
        )

      assert conn.status == 200
      assert conn.resp_body == GeminiWireStub.fixture("stream_thinking.sse")

      assert_receive {:gemini_stub_hit, "stream-thinking", hit}
      assert hit.query == "alt=sse"
      refute_token_anywhere(hit, token)

      row = settled(session)
      assert row.status == "ok"
      assert row.interrupted == false
      # Recorded: 40 prompt, 5 candidates, 63 thoughts. Thoughts bill as output.
      assert row.usage["input_tokens"] == 40
      assert row.usage["output_tokens"] == 68
      assert row.usage["reasoning_tokens"] == 63
      # The captured path never carries the key either.
      capture = Repo.one!(from c in RawCapture, where: c.gateway_request_id == ^row.id)
      refute capture.path =~ token
      assert capture.path == "/v1beta/models/#{@model}:streamGenerateContent?alt=sse"
    end

    test "a stream without alt=sse is the JSON array, relayed and priced", %{token: token} do
      session = session()

      conn =
        gemini(token, "/v1beta/models/#{@model}:streamGenerateContent", request_text(),
          session: session
        )

      assert conn.status == 200
      assert conn.resp_body == GeminiWireStub.fixture("stream_text_array.json")
      assert_receive {:gemini_stub_hit, "stream-array", %{query: ""}}

      row = settled(session)
      assert row.status == "ok"
      assert row.interrupted == false
      assert row.usage["input_tokens"] == 17
      assert row.usage["output_tokens"] == 9
    end

    test "the v1 API version, a models/ prefix in the base and an encoded colon all route", %{
      token: token
    } do
      conn = gemini(token, "/v1/models/gemini-versioned%3AgenerateContent", request_text())
      assert conn.status == 200
      assert_receive {:gemini_stub_hit, "generate-text", hit}
      assert hit.path == "/v1/models/gemini-versioned:generateContent"
    end

    test "an alias reroutes by URL; the body is not touched", %{token: token} do
      raw = request_text()
      conn = gemini(token, "/v1beta/models/gemini-alias:generateContent", raw)
      assert conn.status == 200
      assert_receive {:gemini_stub_hit, "generate-text", hit}
      assert hit.path == "/v1beta/models/#{@model}:generateContent"
      assert hit.body == raw
    end

    test "a 503 fails over before the first byte", %{token: token} do
      session = session()

      conn =
        gemini(token, "/v1beta/models/gemini-failover:generateContent", request_text(),
          session: session
        )

      assert conn.status == 200
      assert_receive {:gemini_stub_hit, "error-503", _}
      assert_receive {:gemini_stub_hit, "generate-text", _}
      assert settled(session).backend_id == "gemini-wire"
    end

    test "an upstream error with nowhere left to go is relayed byte-exact", %{token: token} do
      session = session()

      conn =
        gemini(token, "/v1beta/models/#{@model}:generateContent", request_text(),
          session: session,
          headers: [{"x-stub-scenario", "error-400"}]
        )

      assert conn.status == 400
      assert conn.resp_body == GeminiWireStub.fixture("error_invalid_key.json")

      row = settled(session)
      assert row.status == "upstream_error"
      assert row.usage == nil
      assert row.unpriced
    end

    test "a stream the upstream ends before any finishReason gets Gemini's in-band error", %{
      token: token
    } do
      session = session()

      conn =
        gemini(token, "/v1beta/models/#{@model}:streamGenerateContent?alt=sse", request_text(),
          session: session,
          headers: [{"x-stub-scenario", "cut-stream"}]
        )

      assert conn.status == 200
      [_first, error] = String.split(conn.resp_body, "\r\n\r\n", trim: true)

      assert %{"error" => %{"code" => 500, "status" => "INTERNAL"}} =
               Jason.decode!(String.trim_leading(error, "data: "))

      assert settled(session).interrupted == true
    end

    test "countTokens is relayed to the Gemini backend and never priced as a turn", %{
      token: token
    } do
      session = session()

      conn =
        gemini(
          token,
          "/v1beta/models/#{@model}:countTokens",
          ~s({"contents":[{"parts":[{"text":"hi"}]}]}),
          session: session
        )

      assert conn.status == 200
      assert conn.resp_body == GeminiWireStub.fixture("count_tokens.json")

      assert_receive {:gemini_stub_hit, "count",
                      %{path: "/v1beta/models/gemini-3.8-flash:countTokens"}}

      assert settled(session).usage == nil
    end
  end

  describe "translation to other backends" do
    test "generateContent served by an Anthropic backend answers a GenerateContentResponse", %{
      token: token
    } do
      session = session()

      conn =
        gemini(token, "/v1beta/models/claude-haiku-4-5:generateContent", request_text(),
          session: session
        )

      assert conn.status == 200
      body = Jason.decode!(conn.resp_body)

      assert [%{"content" => %{"role" => "model", "parts" => parts}, "finishReason" => "STOP"}] =
               body["candidates"]

      assert Enum.any?(parts, &is_binary(&1["text"]))
      assert body["modelVersion"] == "claude-haiku-4-5"
      assert is_integer(body["usageMetadata"]["promptTokenCount"])

      assert_receive {:stub_hit, _scenario, upstream}
      upstream = Jason.decode!(upstream.body)
      # Projected: system instruction, output cap and thinking budget.
      assert upstream["system"] =~ "one short sentence" or
               Enum.any?(List.wrap(upstream["system"]), &(&1["text"] =~ "one short sentence"))

      assert [%{"role" => "user"}] = upstream["messages"]

      row = settled(session)
      assert row.ingress_dialect == "gemini"
      assert row.egress_path == "req_llm"
    end

    test "a streamed tool call is one functionCall part on the final chunk with finishReason", %{
      token: token
    } do
      conn =
        gemini(token, "/v1beta/models/gpt-tools:streamGenerateContent?alt=sse", request_tool())

      assert conn.status == 200
      assert ["text/event-stream" <> _] = get_resp_header(conn, "content-type")

      chunks =
        conn.resp_body
        |> String.split("\r\n\r\n", trim: true)
        |> Enum.map(&Jason.decode!(String.trim_leading(&1, "data: ")))

      final = List.last(chunks)
      assert [%{"finishReason" => "STOP", "content" => %{"parts" => parts}}] = final["candidates"]

      assert [
               %{
                 "functionCall" => %{
                   "name" => "get_weather",
                   "args" => %{"city" => "SF"},
                   "id" => "call_a"
                 }
               },
               %{
                 "functionCall" => %{
                   "name" => "get_time",
                   "args" => %{"tz" => "PST"},
                   "id" => "call_b"
                 }
               }
             ] = parts

      # The OpenAI upstream got the declaration as a JSON Schema function.
      assert_receive {:openai_stub_hit, "stream-tools", hit}
      upstream = Jason.decode!(hit.body)

      assert [%{"function" => %{"name" => "get_weather", "parameters" => schema}}] =
               upstream["tools"]

      assert schema["type"] == "object"
      assert schema["properties"]["city"]["type"] == "string"
    end

    test "a JSON-array stream and countTokens are passthrough-only", %{token: token} do
      conn =
        gemini(token, "/v1beta/models/claude-haiku-4-5:streamGenerateContent", request_text())

      assert conn.status == 404

      assert %{"error" => %{"status" => "NOT_FOUND", "message" => message}} =
               Jason.decode!(conn.resp_body)

      assert message =~ "passthrough-only"

      conn = gemini(token, "/v1beta/models/claude-haiku-4-5:countTokens", request_text())
      assert conn.status == 404
      refute_receive {:stub_hit, _, _}
    end

    test "a cachedContent reference never leaves Google", %{token: token} do
      raw =
        ~s({"cachedContent":"cachedContents/abc","contents":[{"role":"user","parts":[{"text":"hi"}]}]})

      conn = gemini(token, "/v1beta/models/claude-haiku-4-5:generateContent", raw)
      assert conn.status == 404
      refute_receive {:stub_hit, _, _}
    end
  end

  # Google's OpenAI layer is not the Gemini wire, so Gemini ingress reaches it
  # translated. Its usage counts thinking only in `total_tokens` (the
  # recorded `gemini_thinking` sample: prompt 7, completion 0, total 36).
  # The 29 thought tokens settle once as output, and the client's
  # `usageMetadata` states that same output with Google's own total; no
  # `thoughtsTokenCount` is invented for a re-read to add on top.
  describe "translation to Google's OpenAI layer" do
    setup do
      origin =
        CompatibleStub.start(
          notify: self(),
          chat: %{
            json: CompatibleStub.fixture("gemini_thinking.json"),
            stream: CompatibleStub.fixture("gemini_thinking.sse")
          }
        )

      config = Application.get_env(:ixway, Ixway.Gateway)

      layer = %{
        id: "gemini-openai-layer",
        provider: :google,
        transport_provider: :openai,
        api_prefix: "/v1beta/openai",
        dialect: :openai_chat,
        engine: :cloud,
        base_url: origin,
        auth: {:bearer, "fixture-openai-layer-key-0123456789"},
        models: ["gemma-4-31b-it"]
      }

      Application.put_env(
        :ixway,
        Ixway.Gateway,
        Keyword.update!(config, :backends, &(&1 ++ [layer]))
      )

      Registry.reload()
      :ok
    end

    test "thought tokens counted only in the total settle once as output", %{token: token} do
      for path <- [
            "/v1beta/models/gemma-4-31b-it:generateContent",
            "/v1beta/models/gemma-4-31b-it:streamGenerateContent?alt=sse"
          ] do
        session = session()
        conn = gemini(token, path, request_text(), session: session)

        assert conn.status == 200, "#{path}: #{conn.resp_body}"
        assert_receive {:compatible_hit, %{path: "/v1beta/openai/chat/completions"}}

        usage =
          conn.resp_body
          |> String.split("\r\n\r\n", trim: true)
          |> Enum.map(&Jason.decode!(String.trim_leading(&1, "data: ")))
          |> Enum.find_value(& &1["usageMetadata"])

        assert usage["promptTokenCount"] == 7
        assert usage["candidatesTokenCount"] == 29
        assert usage["totalTokenCount"] == 36
        refute Map.has_key?(usage, "thoughtsTokenCount")

        row = settled(session)
        assert row.ingress_dialect == "gemini"
        assert row.egress_path == "req_llm"

        assert %{"input_tokens" => 7, "output_tokens" => 29, "reasoning_tokens" => 29} =
                 Map.take(row.usage, ~w(input_tokens output_tokens reasoning_tokens))
      end
    end
  end

  describe "refusals speak Google's envelope" do
    test "no key is a 401 UNAUTHENTICATED and reaches no upstream" do
      conn = gemini(nil, "/v1beta/models/#{@model}:generateContent", request_text())

      assert conn.status == 401

      assert %{"error" => %{"code" => 401, "status" => "UNAUTHENTICATED"}} =
               Jason.decode!(conn.resp_body)

      refute_receive {:gemini_stub_hit, _, _}
    end

    test "a provider key in x-goog-api-key is not an Ixway key and is not forwarded" do
      conn =
        gemini(
          "AIza-someone-elses-google-key",
          "/v1beta/models/#{@model}:generateContent",
          request_text()
        )

      assert conn.status == 401
      refute_receive {:gemini_stub_hit, _, _}
    end

    test "an unserved model is Google's 404, and so is an unknown Gemini path", %{token: token} do
      conn = gemini(token, "/v1beta/models/gemini-nowhere:generateContent", request_text())
      assert conn.status == 404
      assert %{"error" => %{"status" => "NOT_FOUND"}} = Jason.decode!(conn.resp_body)

      conn = gemini(token, "/v1beta/files", "{}")
      assert conn.status == 404

      assert %{"error" => %{"code" => 404, "status" => "NOT_FOUND"}} =
               Jason.decode!(conn.resp_body)
    end

    test "invalid JSON is INVALID_ARGUMENT", %{token: token} do
      conn = gemini(token, "/v1beta/models/#{@model}:generateContent", "{not json")
      assert conn.status == 400
      assert %{"error" => %{"status" => "INVALID_ARGUMENT"}} = Jason.decode!(conn.resp_body)
    end
  end

  describe "model listing" do
    test "GET /v1beta/models lists what the key may use, in Google's shape", %{token: token} do
      conn = gemini(token, "/v1beta/models", "", method: :get)
      assert conn.status == 200
      names = Enum.map(Jason.decode!(conn.resp_body)["models"], & &1["name"])
      assert "models/#{@model}" in names
      assert "models/claude-haiku-4-5" in names

      conn = gemini(token, "/v1beta/models/#{@model}", "", method: :get)
      assert conn.status == 200

      assert %{"name" => "models/gemini-3.8-flash", "supportedGenerationMethods" => methods} =
               Jason.decode!(conn.resp_body)

      assert "streamGenerateContent" in methods

      conn = gemini(token, "/v1beta/models/not-served", "", method: :get)
      assert conn.status == 404
    end
  end

  describe "observation" do
    test "the turn is captured, walked and threaded through the projection", %{token: token} do
      session = session()
      leaked = "ixk_" <> String.duplicate("c3d4", 8)

      raw =
        Jason.encode!(%{
          "systemInstruction" => %{"parts" => [%{"text" => "Be brief."}]},
          "contents" => [
            %{"role" => "user", "parts" => [%{"text" => "my token is #{leaked}"}]},
            %{
              "role" => "model",
              "parts" => [
                %{
                  "functionCall" => %{
                    "id" => "c1",
                    "name" => "read_file",
                    "args" => %{"path" => "a"}
                  }
                }
              ]
            },
            %{
              "role" => "user",
              "parts" => [
                %{
                  "functionResponse" => %{
                    "id" => "c1",
                    "name" => "read_file",
                    "response" => %{"output" => "contents"}
                  }
                }
              ]
            }
          ],
          "tools" => [
            %{
              "functionDeclarations" => [
                %{"name" => "read_file", "parametersJsonSchema" => %{"type" => "object"}}
              ]
            }
          ]
        })

      assert gemini(token, "/v1beta/models/#{@model}:generateContent", raw, session: session).status ==
               200

      assert_receive {:gemini_stub_hit, "generate-text", %{body: ^raw}}

      row = settled(session)
      capture = Repo.one!(from c in RawCapture, where: c.gateway_request_id == ^row.id)
      stored = CaptureBody.request_body(capture)
      refute stored =~ leaked
      assert capture.request_sha256 == :crypto.hash(:sha256, stored)

      assert %{class: "main", in_thread: true} =
               Repo.one!(
                 from r in "gateway_requests",
                   where: r.id == type(^row.id, :binary_id),
                   select: %{class: r.request_class, in_thread: r.in_thread}
               )

      refute is_nil(row.first_block_hash)

      sections =
        Repo.all(
          from b in "request_blocks",
            where: b.gateway_request_id == type(^row.id, :binary_id) and b.direction == "input",
            order_by: b.position,
            select: b.section
        )

      # The declaration, the system instruction, then user text, the call and
      # its answer.
      assert sections == ~w(tools system messages messages messages)
    end
  end
end
