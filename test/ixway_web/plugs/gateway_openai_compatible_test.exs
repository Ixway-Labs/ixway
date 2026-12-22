defmodule IxwayWeb.Plugs.GatewayOpenAICompatibleTest do
  @moduledoc """
  Contract tests for OpenAI- and Anthropic-compatible providers through the
  real gateway plug against a local stub upstream.

  Each provider's quirk profile is served from a fixture in
  `test/support/fixtures/openai_compatible/` (see its README for provenance:
  constructed from published documentation, not recorded). These establish
  what Ixway does with that shape: the exact upstream URL and credential
  header, the forwarded body, the relayed bytes and the usage settlement
  records. They do not establish that a provider still sends the shape; only
  the live suite (`mix test.live`) can.
  """
  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.CompatibleStubProvider, as: Stub
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias IxwayWeb.Plugs.Gateway

  @credential "fixture-compatible-key-0123456789"
  @anthropic_wire Path.expand("../../support/fixtures/anthropic_wire", __DIR__)
  @ollama_model "NitrAI/VibeThinker-3B:latest"

  setup do
    on_exit(fn -> Observe.sync() end)
    original = Application.get_env(:ixway, Ixway.Gateway)

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, _key, token} =
      Keys.create_key(%{name: "compatible-#{System.unique_integer([:positive])}"})

    Keys.warm_cache()
    %{token: token}
  end

  # {profile, backend fields beyond the stub origin, origin suffix, fixture,
  #  upstream path, settled usage}
  @passthrough [
    {"Hugging Face router: usage on a final empty-choices chunk",
     %{provider: :huggingface, models: ["openai/gpt-oss-20b"]}, "", "final_usage.sse",
     "/v1/chat/completions", %{"input_tokens" => 21, "output_tokens" => 2}},
    {"DeepInfra: usage on the finish chunk, API under /v1/openai",
     %{
       provider: :deepinfra,
       api_prefix: "/v1/openai",
       models: ["deepseek-ai/DeepSeek-V4-Flash-0731"]
     }, "", "finish_usage.sse", "/v1/openai/chat/completions",
     %{"input_tokens" => 30, "output_tokens" => 2, "cache_read_tokens" => 16}},
    {"DeepSeek: reasoning_content and prompt_cache_hit/miss tokens, API at the root",
     %{provider: :deepseek, api_prefix: "/", models: ["deepseek-flash"]}, "", "deepseek.sse",
     "/chat/completions",
     %{
       "input_tokens" => 100,
       "output_tokens" => 12,
       "cache_read_tokens" => 60,
       "reasoning_tokens" => 7
     }},
    {"Cerebras: delta.reasoning and time_info", %{provider: :cerebras, models: ["gpt-oss-120b"]},
     "", "cerebras.sse", "/v1/chat/completions",
     %{"input_tokens" => 40, "output_tokens" => 9, "reasoning_tokens" => 5}},
    {"OpenRouter: SSE comments, reasoning and usage.cost",
     %{provider: :openrouter, models: ["openai/gpt-oss-20b:free"]}, "/api", "openrouter.sse",
     "/api/v1/chat/completions",
     %{"input_tokens" => 18, "output_tokens" => 6, "reasoning_tokens" => 3}},
    {"Groq: x_groq and timing fields in usage, base pasted with /openai/v1",
     %{provider: :groq, models: ["openai/gpt-oss-20b"]}, "/openai/v1", "groq.sse",
     "/openai/v1/chat/completions", %{"input_tokens" => 25, "output_tokens" => 2}},
    {"Moonshot: usage inside the choice and on the include_usage chunk",
     %{provider: :moonshotai, models: ["kimi-k3"]}, "", "moonshot.sse", "/v1/chat/completions",
     %{"input_tokens" => 33, "output_tokens" => 2}},
    {"Z.ai: usage only on the finish chunk, API under /api/paas/v4",
     %{provider: :zai, api_prefix: "/api/paas/v4", models: ["glm-5.3"]}, "", "zai.sse",
     "/api/paas/v4/chat/completions", %{"input_tokens" => 12, "output_tokens" => 5}}
  ]

  for {profile, fields, suffix, fixture, path, usage} <- @passthrough do
    test "passthrough · #{profile}", %{token: token} do
      fixture = Stub.fixture(unquote(fixture))
      origin = Stub.start(notify: self(), chat: %{stream: fixture})
      backend(Map.put(unquote(Macro.escape(fields)), :base_url, origin <> unquote(suffix)))
      [model] = unquote(Macro.escape(fields)).models
      request = chat_body(model, true)

      {conn, session} = post(token, "/v1/chat/completions", request)

      assert conn.status == 200
      assert conn.resp_body == fixture
      hit = assert_hit(unquote(path), :bearer)
      assert hit.raw == Jason.encode!(request)
      row = settled(session)
      assert row.egress_path == "passthrough"
      assert row.status == "ok"
      assert_usage(row, unquote(Macro.escape(usage)))
    end
  end

  test "passthrough · Groq usage under x_groq settles the reported counts", %{token: token} do
    origin = Stub.start(notify: self(), chat: %{stream: Stub.fixture("groq_x_groq_only.sse")})
    backend(%{provider: :groq, base_url: origin <> "/openai", models: ["openai/gpt-oss-20b"]})

    {conn, session} = post(token, "/v1/chat/completions", chat_body("openai/gpt-oss-20b", true))

    assert conn.status == 200
    assert_hit("/openai/v1/chat/completions", :bearer)
    row = settled(session)
    assert row.status == "ok"
    assert_usage(row, %{"input_tokens" => 25, "output_tokens" => 2})
  end

  test "passthrough · DeepSeek buffered usage keeps the cache hit split", %{token: token} do
    fixture = Stub.fixture("deepseek.json")
    origin = Stub.start(notify: self(), chat: %{json: fixture})
    backend(%{provider: :deepseek, base_url: origin, api_prefix: "/", models: ["deepseek-flash"]})

    {conn, session} = post(token, "/v1/chat/completions", chat_body("deepseek-flash", false))

    assert conn.status == 200
    assert conn.resp_body == fixture
    assert_hit("/chat/completions", :bearer)

    assert_usage(settled(session), %{
      "input_tokens" => 100,
      "output_tokens" => 12,
      "cache_read_tokens" => 60
    })
  end

  test "translated · buffered DeepSeek keeps the cache hit split", %{token: token} do
    origin = Stub.start(notify: self(), chat: %{json: Stub.fixture("deepseek.json")})
    backend(%{provider: :deepseek, base_url: origin, api_prefix: "/", models: ["deepseek-flash"]})

    {conn, session} = post(token, "/v1/messages", messages_body("deepseek-flash", false))

    assert conn.status == 200
    assert_hit("/chat/completions", :bearer)

    assert_usage(settled(session), %{
      "input_tokens" => 40,
      "output_tokens" => 12,
      "cache_read_tokens" => 60
    })
  end

  test "passthrough · an OpenRouter error inside HTTP 200 is relayed and settles without usage",
       %{token: token} do
    fixture = Stub.fixture("openrouter_midstream_error.sse")
    origin = Stub.start(notify: self(), chat: %{stream: fixture})
    backend(%{provider: :openrouter, base_url: origin <> "/api", models: ["m"]})

    {conn, session} = post(token, "/v1/chat/completions", chat_body("m", true))

    assert conn.status == 200
    assert conn.resp_body == fixture
    assert_hit("/api/v1/chat/completions", :bearer)
    row = settled(session)
    assert row.status == "upstream_error"
    assert row.usage == nil or is_nil(row.usage["input_tokens"])
  end

  for {provider, model} <- [
        togetherai: "deepseek-ai/DeepSeek-R1",
        deepinfra: "openai/gpt-oss-120b",
        huggingface: "openai/gpt-oss-120b",
        baseten: "zai-org/GLM-5.3",
        sambanova: "MiniMax-M3.1-Flash",
        nebius: "openai/gpt-oss-120b",
        novita_ai: "openai/gpt-oss-120b",
        ollama_cloud: "gemma4:31b"
      ] do
    test "native #{provider} uses its catalogue contract at the configured endpoint", %{
      token: token
    } do
      origin = Stub.start(notify: self(), chat: %{json: Stub.fixture("answer.json")})
      model = unquote(model)

      backend(%{
        provider: unquote(provider),
        dialect: nil,
        base_url: origin <> "/native"
      })

      {conn, session} =
        post(token, "/v1/messages", messages_body(unquote("#{provider}:#{model}"), false))

      assert conn.status == 200
      assert assert_hit("/native/chat/completions", :bearer).body["model"] == model
      assert settled(session).status == "ok"
    end
  end

  # {profile, backend fields, origin suffix, fixture, upstream path, usage}
  @translated [
    {"Hugging Face router (catalogue identity)",
     %{provider: :huggingface, models: ["openai/gpt-oss-20b"]}, "", "final_usage.sse",
     "/v1/chat/completions", %{"input_tokens" => 21, "output_tokens" => 2}},
    {
      "DeepInfra (catalogue identity) under /v1/openai",
      %{
        provider: :deepinfra,
        api_prefix: "/v1/openai",
        models: ["deepseek-ai/DeepSeek-V4-Flash-0731"]
      },
      "",
      "finish_usage.sse",
      "/v1/openai/chat/completions",
      # Translation settles Anthropic-shaped usage: input excludes the cache read.
      %{"input_tokens" => 14, "output_tokens" => 2, "cache_read_tokens" => 16}
    },
    {"DeepSeek at the API root keeps the cache hit split",
     %{provider: :deepseek, api_prefix: "/", models: ["deepseek-flash"]}, "", "deepseek.sse",
     "/chat/completions",
     %{"input_tokens" => 40, "output_tokens" => 12, "cache_read_tokens" => 60}},
    {"Z.ai under /api/paas/v4",
     %{provider: :zai, api_prefix: "/api/paas/v4", models: ["glm-5.3"]}, "", "zai.sse",
     "/api/paas/v4/chat/completions", %{"input_tokens" => 12, "output_tokens" => 5}},
    {"Groq with a pasted /openai/v1 base", %{provider: :groq, models: ["openai/gpt-oss-20b"]},
     "/openai/v1", "groq.sse", "/openai/v1/chat/completions",
     %{"input_tokens" => 25, "output_tokens" => 2}}
  ]

  for {profile, fields, suffix, fixture, path, usage} <- @translated do
    test "translated · Anthropic Messages to #{profile}", %{token: token} do
      origin = Stub.start(notify: self(), chat: %{stream: Stub.fixture(unquote(fixture))})
      backend(Map.put(unquote(Macro.escape(fields)), :base_url, origin <> unquote(suffix)))
      [model] = unquote(Macro.escape(fields)).models

      {conn, session} = post(token, "/v1/messages", messages_body(model, true))

      assert conn.status == 200
      assert conn.resp_body =~ "event: message_stop"
      assert text(conn.resp_body) == "Paris"
      hit = assert_hit(unquote(path), :bearer)
      assert hit.body["model"] == model
      assert hit.body["stream"] == true
      assert hit.body["stream_options"] == %{"include_usage" => true}
      row = settled(session)
      assert row.egress_path == "req_llm"
      assert row.status == "ok"
      assert_usage(row, unquote(Macro.escape(usage)))
    end
  end

  for stream <- [false, true] do
    test "translated · a tool call round-trips through a catalogue identity (stream=#{stream})",
         %{token: token} do
      stream = unquote(stream)

      first =
        pick(stream, %{stream: Stub.fixture("tool_call.sse")}, %{
          json: Stub.fixture("tool_call.json")
        })

      origin =
        Stub.start(
          notify: self(),
          chat: first,
          replay: %{json: Stub.fixture("answer.json"), stream: Stub.fixture("final_usage.sse")}
        )

      backend(%{provider: :togetherai, base_url: origin, models: ["openai/gpt-oss-120b"]})
      request = messages_body("openai/gpt-oss-120b", stream) |> Map.put("tools", [tool()])

      {conn, _session} = post(token, "/v1/messages", request)
      assert conn.status == 200
      hit = assert_hit("/v1/chat/completions", :bearer)

      assert [%{"type" => "function", "function" => %{"name" => "lookup_capital"}}] =
               hit.body["tools"]

      call = tool_use(conn.resp_body, stream)
      assert call["id"] == "call_capital"
      assert call["name"] == "lookup_capital"
      assert call["input"] == %{"country" => "France"}

      replay =
        Map.update!(request, "messages", fn messages ->
          messages ++
            [
              %{"role" => "assistant", "content" => [Map.put(call, "type", "tool_use")]},
              %{
                "role" => "user",
                "content" => [
                  %{
                    "type" => "tool_result",
                    "tool_use_id" => "call_capital",
                    "content" => "Paris"
                  }
                ]
              }
            ]
        end)

      {second, _session} = post(token, "/v1/messages", replay)
      assert second.status == 200
      hit = assert_hit("/v1/chat/completions", :bearer)

      assert Enum.any?(
               hit.body["messages"],
               &match?(%{"role" => "tool", "tool_call_id" => "call_capital"}, &1)
             )

      assistant = Enum.find(hit.body["messages"], &(&1["role"] == "assistant"))
      [%{"function" => %{"arguments" => arguments}}] = assistant["tool_calls"]
      assert Jason.decode!(arguments) == %{"country" => "France"}
    end
  end

  # Recorded from the live suite on 2026-11-29 (fixtures README, "Recorded").
  describe "Gemini thinking counted only in total_tokens" do
    @gemini %{
      provider: :google,
      transport_provider: :openai,
      api_prefix: "/v1beta/openai",
      models: ["gemma-4-31b-it"]
    }

    # completion_tokens 0, prompt_tokens 7, total_tokens 36: 29 thought
    # tokens Google bills as output but leaves out of completion_tokens.
    @thinking %{"input_tokens" => 7, "output_tokens" => 29, "reasoning_tokens" => 29}

    for {stream, fixture} <- [{false, "gemini_thinking.json"}, {true, "gemini_thinking.sse"}] do
      test "passthrough settles the thought tokens as output (stream=#{stream})",
           %{token: token} do
        bytes = Stub.fixture(unquote(fixture))
        wire = if unquote(stream), do: %{stream: bytes}, else: %{json: bytes}
        origin = Stub.start(notify: self(), chat: wire)
        backend(Map.put(@gemini, :base_url, origin))

        {conn, session} =
          post(token, "/v1/chat/completions", chat_body("gemma-4-31b-it", unquote(stream)))

        assert conn.status == 200
        assert conn.resp_body == bytes
        assert_hit("/v1beta/openai/chat/completions", :bearer)
        row = settled(session)
        assert row.status == "ok"
        assert_usage(row, @thinking)
      end

      test "translation settles the thought tokens as output (stream=#{stream})",
           %{token: token} do
        origin =
          Stub.start(
            notify: self(),
            chat: %{
              json: Stub.fixture("gemini_thinking.json"),
              stream: Stub.fixture("gemini_thinking.sse")
            }
          )

        backend(Map.put(@gemini, :base_url, origin))

        {conn, session} =
          post(token, "/v1/messages", messages_body("gemma-4-31b-it", unquote(stream)))

        assert conn.status == 200
        assert_hit("/v1beta/openai/chat/completions", :bearer)
        row = settled(session)
        assert row.egress_path == "req_llm"
        assert_usage(row, %{"input_tokens" => 7, "output_tokens" => 29})
      end
    end
  end

  describe "recorded hosted error envelopes" do
    for {name, fixture, status, fields} <- [
          {"Cerebras's bare message/type 404", "cerebras_404.json", 404,
           %{provider: :cerebras, models: ["gpt-oss-120b"]}},
          {"Cloudflare Workers AI's errors list 400", "cloudflare_400.json", 400,
           %{models: ["@cf/ibm-granite/granite-4.0-h-micro"]}}
        ] do
      test "#{name} is relayed unchanged and settles as an upstream error", %{token: token} do
        fixture = Stub.fixture(unquote(fixture))
        origin = Stub.start(notify: self(), chat: %{status: unquote(status), json: fixture})
        fields = unquote(Macro.escape(fields))
        backend(Map.put(fields, :base_url, origin))
        [model] = fields.models

        {conn, session} = post(token, "/v1/chat/completions", chat_body(model, false))

        assert conn.status == unquote(status)
        assert conn.resp_body == fixture
        row = settled(session)
        assert row.status == "upstream_error"
        assert row.http_status == unquote(status)
        assert row.usage == nil
      end
    end
  end

  describe "non-OpenAI error envelopes" do
    test "Nebius {\"detail\": ...} 401 is relayed on passthrough and settles as an upstream error",
         %{token: token} do
      fixture = Stub.fixture("nebius_401.json")
      origin = Stub.start(notify: self(), chat: %{status: 401, json: fixture})
      backend(%{provider: :nebius, base_url: origin, models: ["m"]})

      {conn, session} = post(token, "/v1/chat/completions", chat_body("m", false))

      assert conn.status == 401
      assert conn.resp_body == fixture
      assert_hit("/v1/chat/completions", :bearer)
      row = settled(session)
      assert row.status == "upstream_error"
      assert row.usage == nil
    end

    test "Nebius {\"detail\": ...} 401 reaches an Anthropic client as an Anthropic error",
         %{token: token} do
      origin =
        Stub.start(notify: self(), chat: %{status: 401, json: Stub.fixture("nebius_401.json")})

      backend(%{provider: :nebius, base_url: origin, models: ["m"]})

      {conn, session} = post(token, "/v1/messages", messages_body("m", false))

      assert conn.status == 401
      assert %{"type" => "error", "error" => %{"type" => _}} = Jason.decode!(conn.resp_body)
      assert_hit("/v1/chat/completions", :bearer)
      assert settled(session).status == "upstream_error"
    end

    test "llama.cpp's integer error code is relayed and settles as an upstream error",
         %{token: token} do
      fixture = Stub.fixture("llamacpp_401.json")
      origin = Stub.start(notify: self(), chat: %{status: 401, json: fixture})
      backend(%{base_url: origin, engine: :llamacpp, models: ["local.gguf"]})

      {conn, session} = post(token, "/v1/chat/completions", chat_body("local.gguf", false))

      assert conn.status == 401
      assert conn.resp_body == fixture
      assert settled(session).status == "upstream_error"
    end

    test "MiniMax base_resp inside HTTP 200 is relayed and settles without usage",
         %{token: token} do
      fixture = Stub.fixture("minimax_base_resp.json")
      origin = Stub.start(notify: self(), chat: %{json: fixture})
      backend(%{provider: :minimax, base_url: origin, models: ["MiniMax-M3.1-Flash"]})

      {conn, session} =
        post(token, "/v1/chat/completions", chat_body("MiniMax-M3.1-Flash", false))

      assert conn.status == 200
      assert conn.resp_body == fixture
      row = settled(session)
      assert row.status == "upstream_error"
      assert row.error["code"] == 1004
      assert row.usage == nil
    end
  end

  describe "Anthropic-compatible endpoints" do
    test "passthrough sends a Bearer key to a non-/v1/messages base, without x-api-key",
         %{token: token} do
      fixture = File.read!(Path.join(@anthropic_wire, "ollama_text_stream.sse"))

      for suffix <- ["/anthropic", "/anthropic/v1"] do
        origin = Stub.start(notify: self(), messages: %{stream: fixture})

        backend(%{
          provider: :deepseek,
          dialect: :anthropic,
          base_url: origin <> suffix,
          models: ["deepseek-flash"]
        })

        request = messages_body("deepseek-flash", true)
        {conn, session} = post(token, "/v1/messages", request)

        assert conn.status == 200
        assert conn.resp_body == fixture
        hit = assert_hit("/anthropic/v1/messages", :bearer)
        assert hit.raw == Jason.encode!(request)
        assert {"anthropic-version", "2023-06-01"} in hit.headers
        row = settled(session)
        assert row.egress_path == "passthrough"
        assert_usage(row, %{"input_tokens" => 23, "output_tokens" => 59})
      end
    end

    test "passthrough sends x-api-key where the route wants it (Bedrock Messages)",
         %{token: token} do
      fixture = File.read!(Path.join(@anthropic_wire, "ollama_message.json"))
      origin = Stub.start(notify: self(), messages: %{json: fixture})

      backend(%{
        provider: :amazon_bedrock,
        transport_provider: :anthropic,
        dialect: :anthropic,
        base_url: origin <> "/anthropic",
        auth: {:api_key, @credential},
        models: ["anthropic.claude-haiku-4-5-20251001-v1:0"]
      })

      {conn, _session} =
        post(
          token,
          "/v1/messages",
          messages_body("anthropic.claude-haiku-4-5-20251001-v1:0", false)
        )

      assert conn.status == 200
      assert_hit("/anthropic/v1/messages", :api_key)
    end

    for stream <- [false, true] do
      test "translation from Chat speaks Anthropic with a plain Bearer key (stream=#{stream})",
           %{token: token} do
        stream = unquote(stream)
        message = File.read!(Path.join(@anthropic_wire, "ollama_message.json"))
        events = File.read!(Path.join(@anthropic_wire, "ollama_text_stream.sse"))
        origin = Stub.start(notify: self(), messages: %{json: message, stream: events})

        backend(%{
          provider: :ollama_cloud,
          dialect: :anthropic,
          base_url: origin,
          models: ["gemma4:31b"]
        })

        {conn, session} = post(token, "/v1/chat/completions", chat_body("gemma4:31b", stream))

        assert conn.status == 200
        hit = assert_hit("/v1/messages", :bearer)
        assert hit.body["model"] == "gemma4:31b"
        refute Enum.any?(hit.headers, &match?({"anthropic-beta", "oauth" <> _}, &1))
        refute List.keymember?(hit.headers, "x-app", 0)
        row = settled(session)
        assert row.egress_path == "req_llm"

        expected =
          pick(
            stream,
            %{"input_tokens" => 23, "output_tokens" => 59},
            %{"input_tokens" => 23, "output_tokens" => 48}
          )

        assert_usage(row, expected)
      end
    end

    test "translation honours an x-api-key scheme through the Anthropic transport",
         %{token: token} do
      origin =
        Stub.start(
          notify: self(),
          messages: %{json: File.read!(Path.join(@anthropic_wire, "ollama_message.json"))}
        )

      backend(%{
        provider: :amazon_bedrock,
        transport_provider: :anthropic,
        dialect: :anthropic,
        base_url: origin <> "/anthropic",
        auth: {:api_key, @credential},
        models: ["anthropic.claude-haiku-4-5-20251001-v1:0"]
      })

      {conn, _session} =
        post(
          token,
          "/v1/chat/completions",
          chat_body("anthropic.claude-haiku-4-5-20251001-v1:0", false)
        )

      assert conn.status == 200
      assert_hit("/anthropic/v1/messages", :api_key)
    end
  end

  describe "provider-less Responses servers" do
    for {prefix, path} <- [{nil, "/v1/responses"}, {"/v1/openai", "/v1/openai/responses"}] do
      test "Chat ingress is translated to OpenAI Responses at #{path}, not Codex",
           %{token: token} do
        origin =
          Stub.start(notify: self(), responses: %{json: Stub.fixture("responses.json")})

        backend(%{
          dialect: :responses,
          base_url: origin,
          api_prefix: unquote(prefix),
          models: ["qwen3-8b"]
        })

        {conn, session} = post(token, "/v1/chat/completions", chat_body("qwen3-8b", false))

        assert conn.status == 200
        assert hd(Jason.decode!(conn.resp_body)["choices"])["message"]["content"] == "Paris"
        hit = assert_hit(unquote(path), :bearer)
        assert hit.body["model"] == "qwen3-8b"
        assert is_list(hit.body["input"])
        refute Map.has_key?(hit.body, "messages")
        assert_usage(settled(session), %{"input_tokens" => 20, "output_tokens" => 2})
      end
    end
  end

  describe "recorded local Ollama bytes" do
    test "passthrough relays a recorded Chat stream and settles its usage", %{token: token} do
      fixture = Stub.fixture("ollama_chat_stream.sse")
      origin = Stub.start(notify: self(), chat: %{stream: fixture})
      backend(%{base_url: origin, engine: :ollama, auth: :none, models: [@ollama_model]})
      request = chat_body(@ollama_model, true)

      {conn, session} = post(token, "/v1/chat/completions", request)

      assert conn.status == 200
      assert conn.resp_body == fixture
      assert_receive {:compatible_hit, %{path: "/v1/chat/completions", raw: raw}}
      assert raw == Jason.encode!(request)
      assert_usage(settled(session), %{"input_tokens" => 25, "output_tokens" => 12})
    end

    test "Chat is translated to a recorded provider-less Responses answer", %{token: token} do
      origin =
        Stub.start(notify: self(), responses: %{json: Stub.fixture("ollama_responses.json")})

      backend(%{
        dialect: :responses,
        base_url: origin,
        engine: :ollama,
        auth: :none,
        models: [@ollama_model]
      })

      {conn, session} = post(token, "/v1/chat/completions", chat_body(@ollama_model, false))

      assert conn.status == 200
      assert hd(Jason.decode!(conn.resp_body)["choices"])["message"]["content"] =~ "ready"
      assert_receive {:compatible_hit, %{path: "/v1/responses"}}

      assert_usage(settled(session), %{
        "input_tokens" => 1,
        "cache_read_tokens" => 24,
        "output_tokens" => 16
      })
    end

    test "Chat is translated to a recorded Anthropic Messages answer", %{token: token} do
      origin = Stub.start(notify: self(), messages: %{json: Stub.fixture("ollama_message.json")})

      backend(%{
        dialect: :anthropic,
        base_url: origin,
        engine: :ollama,
        auth: :none,
        models: [@ollama_model]
      })

      {conn, session} = post(token, "/v1/chat/completions", chat_body(@ollama_model, false))

      assert conn.status == 200
      assert hd(Jason.decode!(conn.resp_body)["choices"])["message"]["content"] =~ "ready"
      assert_receive {:compatible_hit, %{path: "/v1/messages"}}

      assert_usage(settled(session), %{
        "input_tokens" => 1,
        "cache_read_tokens" => 24,
        "output_tokens" => 16
      })
    end
  end

  ## Helpers

  defp backend(fields) do
    backend =
      Map.merge(
        %{
          id: "compatible-#{System.unique_integer([:positive])}",
          dialect: :openai_chat,
          engine: :cloud,
          auth: {:bearer, @credential}
        },
        fields
      )

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [backend],
      aliases: [],
      baseline: nil,
      raw_capture: false
    )

    Registry.reload()
    backend
  end

  defp post(token, path, body) do
    session = "compatible-session-#{System.unique_integer([:positive])}"

    conn =
      conn(:post, path, Jason.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("anthropic-version", "2023-06-01")
      |> put_req_header("x-ixway-session-id", session)

    {Gateway.call(conn, []), session}
  end

  defp assert_hit(path, scheme) do
    assert_receive {:compatible_hit, hit}, 5_000
    assert hit.path == path

    case scheme do
      :bearer ->
        assert {"authorization", "Bearer " <> @credential} in hit.headers
        refute List.keymember?(hit.headers, "x-api-key", 0)

      :api_key ->
        assert {"x-api-key", @credential} in hit.headers
        refute List.keymember?(hit.headers, "authorization", 0)
    end

    hit
  end

  defp settled(session) do
    Observe.sync()
    Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
  end

  defp assert_usage(row, expected) do
    assert is_map(row.usage), "expected usage #{inspect(expected)}, settled none"
    assert Map.take(row.usage, Map.keys(expected)) == expected
  end

  defp chat_body(model, stream) do
    %{
      "model" => model,
      "stream" => stream,
      "max_tokens" => 32,
      "messages" => [%{"role" => "user", "content" => "Capital of France?"}]
    }
  end

  defp messages_body(model, stream) do
    %{
      "model" => model,
      "stream" => stream,
      "max_tokens" => 32,
      "messages" => [%{"role" => "user", "content" => "Capital of France?"}]
    }
  end

  defp tool do
    %{
      "name" => "lookup_capital",
      "description" => "Find a capital",
      "input_schema" => %{
        "type" => "object",
        "properties" => %{"country" => %{"type" => "string"}},
        "required" => ["country"]
      }
    }
  end

  # The visible text of an Anthropic SSE stream.
  defp text(sse) do
    sse
    |> String.split("\n")
    |> Enum.flat_map(fn
      "data: " <> json ->
        case Jason.decode(json) do
          {:ok, %{"delta" => %{"type" => "text_delta", "text" => text}}} -> [text]
          _ -> []
        end

      _ ->
        []
    end)
    |> Enum.join()
  end

  defp tool_use(body, false) do
    body |> Jason.decode!() |> Map.fetch!("content") |> Enum.find(&(&1["type"] == "tool_use"))
  end

  defp tool_use(sse, true) do
    events =
      sse
      |> String.split("\n")
      |> Enum.flat_map(fn
        "data: " <> json -> [Jason.decode!(json)]
        _ -> []
      end)

    start = Enum.find(events, &match?(%{"content_block" => %{"type" => "tool_use"}}, &1))

    json =
      events
      |> Enum.filter(&match?(%{"delta" => %{"type" => "input_json_delta"}}, &1))
      |> Enum.map_join(& &1["delta"]["partial_json"])

    start["content_block"]
    |> Map.take(["id", "name"])
    |> Map.put("input", Jason.decode!(json))
  end

  # The generated tests bind `stream` to a literal, so an `if` on it is a
  # branch the type checker can prove dead.
  defp pick(true, streamed, _buffered), do: streamed
  defp pick(false, _streamed, buffered), do: buffered
end
