defmodule Ixway.Egress.ReqLLMEgressTest do
  # Drives the real ReqLLM stack against a local OpenAI-dialect stub on an
  # ephemeral port. ReqLLM/Finch are shared pools, which are concurrency-safe;
  # this file only reads application config (`raw_capture` from test.exs),
  # and its sole mutator (timing_collection_test) is sync — so async is safe.
  use ExUnit.Case, async: true

  alias Ixway.Admin.Operations.ProviderAdd
  alias Ixway.Bench.StubProvider
  alias Ixway.Dialect.Anthropic
  alias Ixway.Dialect.SSE
  alias Ixway.Egress
  alias Ixway.Egress.Result
  alias Ixway.Gateway.Backend
  alias Ixway.OpenAIStubProvider

  @model "llama-3.1-8b"

  test "native Azure and Vertex adapters receive bearer tokens in their own credential option" do
    for {provider, id, extras} <- [
          {:azure, "gpt-4o", [base_url: "https://azure.example/openai", deployment: "test"]},
          {:google_vertex, "gemini-2.5-flash",
           [project_id: "synthetic-project", region: "global"]}
        ] do
      backend = %Backend{
        id: "native-token",
        provider: provider,
        auth: {:bearer, "synthetic-access-token"}
      }

      opts =
        Egress.ReqLLM.credential_options(backend, :bearer, "synthetic-access-token") ++ extras

      assert {:ok, model} = ReqLLM.model(%{provider: provider, id: id})
      assert {:ok, adapter} = ReqLLM.provider(provider)

      assert {:ok, request} =
               adapter.attach_stream(
                 model,
                 ReqLLM.Context.new([ReqLLM.Context.user("Hello")]),
                 opts,
                 Ixway.Finch
               )

      headers = Enum.map(request.headers, fn {name, value} -> {String.downcase(name), value} end)
      assert {"authorization", "Bearer synthetic-access-token"} in headers
      refute Enum.any?(headers, fn {name, _} -> name in ["api-key", "x-api-key"] end)
    end
  end

  test "Ollama Cloud bearer credentials reach translated streaming and non-streaming calls" do
    base_url = OpenAIStubProvider.start(notify: self())

    for {provider, transport} <- [{:ollama, nil}, {:openai, :ollama}], stream <- [false, true] do
      request = egress_request(base_url, anthropic_body(%{"stream" => stream}))

      cloud = %{
        request.backend
        | provider: provider,
          transport_provider: transport,
          auth: {:bearer, "synthetic-cloud-key"}
      }

      request = %{
        request
        | backend: cloud,
          stream: stream,
          headers: [{"authorization", "Bearer synthetic-cloud-key"}]
      }

      assert {:ok, conn, %Result{}} = Egress.ReqLLM.execute(request, client_conn())
      assert conn.status == 200
      assert_receive {:openai_stub_hit, _, %{headers: headers}}
      assert {"authorization", "Bearer synthetic-cloud-key"} in headers
      refute Enum.any?(headers, fn {name, _} -> name == "x-api-key" end)
    end
  end

  defp backend(base_url) do
    %Backend{
      id: "stub-openai",
      dialect: :openai_chat,
      base_url: base_url,
      auth: :none,
      models: [@model]
    }
  end

  defp egress_request(base_url, parsed_body) do
    %Egress.Request{
      method: "POST",
      url: base_url <> "/v1/chat/completions",
      headers: [],
      body: Jason.encode!(parsed_body),
      backend: backend(base_url),
      parsed_body: parsed_body,
      ingress_dialect: :anthropic,
      target_model: parsed_body["model"],
      stream: parsed_body["stream"] == true,
      receive_timeout: 15_000
    }
  end

  defp anthropic_body(overrides \\ %{}) do
    Map.merge(
      %{
        "model" => @model,
        "max_tokens" => 128,
        "system" => "You are terse.",
        "messages" => [%{"role" => "user", "content" => "Say hello"}]
      },
      overrides
    )
  end

  defp client_conn, do: Plug.Test.conn(:post, "/v1/messages", "")

  defp translated_body(:responses),
    do: %{"model" => @model, "stream" => true, "input" => "Say hello", "max_output_tokens" => 128}

  defp translated_body(:openai_chat),
    do: %{
      "model" => @model,
      "stream" => true,
      "messages" => [%{"role" => "user", "content" => "Say hello"}]
    }

  for dialect <- [:openai_chat, :responses] do
    test "a translated #{dialect} stream ends incompletely after an upstream error without a success terminator" do
      dialect = unquote(dialect)
      base_url = OpenAIStubProvider.start(always: "anthropic-content-then-error")

      body = translated_body(dialect)

      request = egress_request(base_url, body)

      request = %{
        request
        | ingress_dialect: dialect,
          backend: %{request.backend | provider: :anthropic, dialect: :anthropic}
      }

      assert {:ok, conn, %Result{} = result} = Egress.ReqLLM.execute(request, client_conn())
      assert conn.status == 200
      assert result.relayed and result.upstream_dropped
      refute result.client_closed
      assert result.usage["usage_complete"] == false
      assert conn.resp_body =~ "partial answer"
      events = SSE.parse_json(conn.resp_body)
      assert [%{json: error}] = Enum.filter(events, &is_map(&1.json["error"]))
      # ReqLLM 1.28's Anthropic decoder discards the provider error frame.
      # ADR-0173 still requires a concrete incomplete-stream refusal instead
      # of a successful terminal event; preserving the provider cause needs
      # upstream decoder support and remains a qualification gap.
      assert error["error"]["message"] ==
               "the upstream ended the stream before its terminal event; the response is incomplete"

      refute conn.resp_body =~ "data: [DONE]"
      refute conn.resp_body =~ "response.completed"
      refute conn.resp_body =~ "message_stop"
      assert List.last(events).json == error
    end
  end

  test "Anthropic parallel tool fragments translate to distinct OpenAI calls on the wire" do
    base_url = OpenAIStubProvider.start(always: "anthropic-parallel-tools")
    body = translated_body(:openai_chat)
    request = egress_request(base_url, body)

    request = %{
      request
      | ingress_dialect: :openai_chat,
        backend: %{request.backend | provider: :anthropic, dialect: :anthropic}
    }

    assert {:ok, conn, %Result{} = result} = Egress.ReqLLM.execute(request, client_conn())
    assert conn.status == 200
    refute result.upstream_dropped
    assert result.usage["usage_complete"]
    assert result.usage["input_tokens"] == 10
    assert result.usage["output_tokens"] == 9

    events = SSE.parse_json(conn.resp_body)

    calls =
      for %{json: %{"choices" => choices}} <- events,
          choice <- choices,
          call <- get_in(choice, ["delta", "tool_calls"]) || [],
          do: call

    starts = Enum.filter(calls, &is_binary(&1["id"]))

    assert Enum.map(starts, &{&1["index"], &1["id"], &1["function"]["name"]}) ==
             [{0, "tool-a", "get_weather"}, {1, "tool-b", "get_time"}]

    arguments = fn index ->
      calls
      |> Enum.filter(&(&1["index"] == index))
      |> Enum.map_join(& &1["function"]["arguments"])
      |> Jason.decode!()
    end

    assert arguments.(0) == %{"city" => "NYC"}
    assert arguments.(1) == %{"zone" => "UTC"}

    terminals =
      for %{json: %{"choices" => choices}} <- events,
          choice <- choices,
          choice["finish_reason"],
          do: choice["finish_reason"]

    assert terminals == ["tool_calls"]
    assert String.ends_with?(conn.resp_body, "data: [DONE]\n\n")
    refute conn.resp_body =~ "event: content_block"
  end

  describe "provider usage semantics" do
    test "an explicit Anthropic cache read is retained without a duplicate cached_tokens key" do
      assert Egress.ReqLLM.normalize_usage(%{
               input_tokens: 50,
               output_tokens: 5,
               cache_read_input_tokens: 900,
               cache_creation_input_tokens: 0
             })["cache_read_input_tokens"] == 900
    end

    test "native Anthropic input already excludes its explicit cache tiers" do
      assert Egress.ReqLLM.normalize_usage(%{
               input_tokens: 472,
               output_tokens: 89,
               cached_tokens: 1_800,
               cache_read_input_tokens: 1_800,
               cache_creation_input_tokens: 0
             }) == %{
               "input_tokens" => 472,
               "output_tokens" => 89,
               "cache_read_input_tokens" => 1_800,
               "cache_creation_input_tokens" => 0
             }
    end

    test "cached Bedrock Converse usage abstains while ReqLLM collapses read and write" do
      assert Egress.ReqLLM.normalize_usage(
               %{input_tokens: 3_000, output_tokens: 1_000, cached_tokens: 5_000},
               :bedrock_converse
             ) == nil

      assert Egress.ReqLLM.normalize_usage(
               %{input_tokens: 3_000, output_tokens: 1_000, cached_tokens: 0},
               :bedrock_converse
             )["input_tokens"] == 3_000
    end
  end

  describe "client_passthrough credentials" do
    # A translated call must hand ReqLLM an explicit credential. When
    # `auth: :client_passthrough` is reached with none — the shape a harness
    # that only ever sends its ixway virtual key produces, since the plug
    # strips that key rather than leak it upstream — the old dummy key sent
    # the attempt into the provider, which refused it as an opaque build
    # failure. That cooled the backend and answered with capacity language
    # for a configuration fault.
    test "no client credential names the missing credential instead of sending a dummy key" do
      base_url = OpenAIStubProvider.start(notify: self())

      request = %{
        egress_request(base_url, anthropic_body())
        | backend: %{backend(base_url) | auth: :client_passthrough},
          headers: []
      }

      assert {:error, _conn, {:missing_credential, "stub-openai", :client_passthrough}} =
               Egress.ReqLLM.execute(request, client_conn())
    end

    test "a forwarded client credential still reaches the provider" do
      base_url = OpenAIStubProvider.start(notify: self())

      request = %{
        egress_request(base_url, anthropic_body())
        | backend: %{backend(base_url) | auth: :client_passthrough},
          headers: [{"authorization", "Bearer sk-caller-owned"}]
      }

      assert {:ok, conn, %Result{}} = Egress.ReqLLM.execute(request, client_conn())
      assert conn.status == 200
    end

    # `auth: :none` declares that no credential is wanted, which is not the
    # same claim as a caller having forgotten one — it keeps the dummy key so
    # ReqLLM cannot borrow a host credential.
    test "auth: :none keeps the dummy key rather than failing" do
      base_url = OpenAIStubProvider.start(notify: self())
      request = %{egress_request(base_url, anthropic_body()) | headers: []}

      assert {:ok, conn, %Result{}} = Egress.ReqLLM.execute(request, client_conn())
      assert conn.status == 200
    end
  end

  describe "non-stream happy path" do
    test "translated OpenAI writes retain generic write accounting, without an inferred TTL" do
      base_url = OpenAIStubProvider.start(notify: self(), always: "happy-cache-write-json")
      request = egress_request(base_url, anthropic_body())
      request = %{request | backend: %{request.backend | provider: :openai}}

      assert {:ok, _conn, %Result{} = result} = Egress.ReqLLM.execute(request, client_conn())
      assert result.usage["input_tokens"] == 20
      assert result.usage["cache_read_tokens"] == 60
      assert result.usage["cache_write_tokens"] == 20
      assert result.usage["cache_write_5m_tokens"] == nil
    end

    test "relays an Anthropic-shaped message with mapped stop reason and usage" do
      base_url = OpenAIStubProvider.start(notify: self())
      request = egress_request(base_url, anthropic_body())

      assert {:ok, conn, %Result{} = result} = Egress.ReqLLM.execute(request, client_conn())

      assert conn.status == 200
      body = Jason.decode!(conn.resp_body)

      assert body["type"] == "message"
      assert body["role"] == "assistant"
      assert body["model"] == @model
      assert String.starts_with?(body["id"], "msg_ixway_")
      assert [%{"type" => "text", "text" => "Hello"}] = body["content"]
      assert body["stop_reason"] == "end_turn"

      # OpenAI prompt_tokens (100) includes the 60 cached tokens; the
      # Anthropic shape must exclude them from input_tokens.
      assert body["usage"] == %{
               "input_tokens" => 40,
               "cache_read_input_tokens" => 60,
               "cache_creation_input_tokens" => 0,
               "output_tokens" => 9
             }

      assert result.relayed
      assert result.http_status == 200
      assert result.body == conn.resp_body
      assert %DateTime{} = result.first_byte_at

      # Settlement reads usage off the Result, not re-derived from the bytes.
      assert result.usage["input_tokens"] == 40
      assert result.usage["cache_read_tokens"] == 60
      assert result.usage["output_tokens"] == 9
      assert result.usage["input_includes_cached"] == false

      assert_receive {:openai_stub_hit, "happy-json", %{path: path, headers: headers, body: raw}}
      assert path == "/v1/chat/completions"

      upstream = Jason.decode!(raw)
      assert upstream["model"] == @model
      assert raw =~ "Say hello"
      assert raw =~ "You are terse."

      # The dummy key proves no host-env fallback occurred (auth: :none).
      assert {"authorization", "Bearer unused"} in headers
    end

    test "uses the already-selected request credential on translated attempts" do
      base_url = OpenAIStubProvider.start(notify: self())

      request = %{
        egress_request(base_url, anthropic_body())
        | headers: [{"x-api-key", "selected-shard"}],
          backend: %{backend(base_url) | auth: {:api_key, "wrong-base-key"}}
      }

      assert {:ok, _conn, %Result{relayed: true}} =
               Egress.ReqLLM.execute(request, client_conn())

      assert_receive {:openai_stub_hit, "happy-json", %{headers: headers}}
      assert {"authorization", "Bearer selected-shard"} in headers
      refute Enum.any?(headers, fn {_name, value} -> value =~ "wrong-base-key" end)
    end

    test "keeps logical provider identity while using an explicit compatible transport" do
      base_url = OpenAIStubProvider.start(notify: self())

      translated_backend = %Backend{
        id: "zai-coding-plan",
        provider: :zai_coding_plan,
        transport_provider: :openai,
        base_url: base_url <> "/v1",
        auth: {:api_key, "zai-key"},
        models: ["glm-5.3"]
      }

      request = %{
        egress_request(base_url, anthropic_body(%{"model" => "zai_coding_plan:glm-5.3"}))
        | backend: translated_backend,
          target_model: "glm-5.3"
      }

      assert {:ok, _conn, %Result{relayed: true}} =
               Egress.ReqLLM.execute(request, client_conn())

      assert_receive {:openai_stub_hit, "happy-json", %{path: path, body: body}}
      assert path == "/v1/chat/completions"
      assert Jason.decode!(body)["model"] == "glm-5.3"
      assert Backend.logical_provider(translated_backend) == :zai_coding_plan
    end

    test "translates through an explicit OpenAI backend configured with the server root" do
      base_url = OpenAIStubProvider.start(notify: self())

      assert {:ok, planned} =
               ProviderAdd.cast(%{
                 "id" => "ask-chat",
                 "provider" => "openai",
                 "dialect" => "openai_chat",
                 "base_url" => base_url,
                 "models" => ["gpt-6-sol"],
                 "secret" => "provider.ask"
               })

      request = %{
        egress_request(base_url, anthropic_body(%{"model" => "gpt-6-sol"}))
        | backend: %{
            backend(planned["base_url"])
            | provider: :openai,
              auth: {:api_key, "operator-key"}
          }
      }

      assert {:ok, _conn, %Result{relayed: true}} =
               Egress.ReqLLM.execute(request, client_conn())

      assert_receive {:openai_stub_hit, "happy-json", %{path: "/v1/chat/completions", body: body}}

      decoded = Jason.decode!(body)
      assert decoded["max_completion_tokens"] == 128
      refute Map.has_key?(decoded, "max_tokens")
    end

    test "preserves OAuth Bearer semantics on a translated Anthropic backend" do
      base_url = StubProvider.start(notify: self())

      backend = %Backend{
        id: "anthropic-oauth",
        provider: :anthropic,
        base_url: base_url,
        auth: :client_passthrough,
        models: ["claude-test"]
      }

      parsed = %{
        "model" => "anthropic:claude-test",
        "messages" => [%{"role" => "user", "content" => "Say hello"}],
        "stream" => false
      }

      request = %Egress.Request{
        method: "POST",
        url: nil,
        headers: [{"authorization", "Bearer oauth-test-token"}],
        body: Jason.encode!(parsed),
        backend: backend,
        parsed_body: parsed,
        ingress_dialect: :openai_chat,
        target_model: "claude-test",
        stream: false,
        receive_timeout: 15_000
      }

      assert {:ok, _conn, %Result{relayed: true}} =
               Egress.ReqLLM.execute(request, client_conn())

      assert_receive {:stub_hit, "happy-json", %{headers: headers}}
      assert {"authorization", "Bearer oauth-test-token"} in headers
      refute Enum.any?(headers, fn {name, _value} -> name == "x-api-key" end)
    end
  end

  describe "sampling-parameter coercion" do
    test "integer temperature 0 reaches upstream instead of dying in option validation" do
      # `"temperature": 0` is valid JSON on both wires and clients routinely
      # send it. ReqLLM's option schema wants a float, and without coercion
      # the request never dialed — it synthesized "all candidate backends
      # failed" into a 529 (observed live: every extraction labeling call to
      # an openai_chat-dialect backend failed exactly this way).
      base_url = OpenAIStubProvider.start(notify: self())

      request =
        egress_request(base_url, anthropic_body(%{"temperature" => 0, "top_p" => 1}))

      assert {:ok, conn, %Result{relayed: true}} = Egress.ReqLLM.execute(request, client_conn())
      assert conn.status == 200

      assert_receive {:openai_stub_hit, "happy-json", %{body: raw}}
      upstream = Jason.decode!(raw)
      assert upstream["temperature"] == 0
      assert upstream["top_p"] == 1
    end
  end

  # A local thinking model reasons by default, so dropping the client's
  # "don't" is not a neutral omission — it is the opposite of the request,
  # and the tokens it spends are billed and then discarded by this module.
  # Measured: the same call label took 10-15s with reasoning on and 0.49s
  # with it off.
  describe "thinking, translated" do
    test "a disabled thinking block crosses the dialect as reasoning_effort none" do
      base_url = OpenAIStubProvider.start(notify: self())

      request =
        egress_request(base_url, anthropic_body(%{"thinking" => %{"type" => "disabled"}}))

      assert {:ok, conn, %Result{relayed: true}} = Egress.ReqLLM.execute(request, client_conn())
      assert conn.status == 200

      assert_receive {:openai_stub_hit, "happy-json", %{body: raw}}
      assert Jason.decode!(raw)["reasoning_effort"] == "none"
    end

    test "an enabled thinking block stays a loss — no rung is invented for it" do
      # Anthropic's budget-token semantics have no faithful equivalent on the
      # effort ladder, so this is still dropped. Asserting it keeps the fix
      # from quietly widening into "translate thinking", which it is not.
      base_url = OpenAIStubProvider.start(notify: self())

      request =
        egress_request(
          base_url,
          anthropic_body(%{"thinking" => %{"type" => "enabled", "budget_tokens" => 1_024}})
        )

      assert {:ok, conn, %Result{relayed: true}} = Egress.ReqLLM.execute(request, client_conn())
      assert conn.status == 200

      assert_receive {:openai_stub_hit, "happy-json", %{body: raw}}
      refute Map.has_key?(Jason.decode!(raw), "reasoning_effort")
    end

    test "saying nothing about thinking sends nothing" do
      base_url = OpenAIStubProvider.start(notify: self())
      request = egress_request(base_url, anthropic_body())

      assert {:ok, _conn, %Result{relayed: true}} = Egress.ReqLLM.execute(request, client_conn())

      assert_receive {:openai_stub_hit, "happy-json", %{body: raw}}
      refute Map.has_key?(Jason.decode!(raw), "reasoning_effort")
    end
  end

  describe "context projection" do
    # `build_context/1` accumulates the projected turns reversed and rights
    # them once, because appending per turn was quadratic in the conversation
    # length — and the conversation is the whole history an agent re-sends on
    # every request. A reversed conversation still produces a well-formed 200
    # with plausible usage, so nothing but the order itself catches a dropped
    # reverse; the model answering the *first* turn instead of the last is the
    # entire failure, and it is invisible to every other assertion here.
    test "a multi-turn conversation reaches upstream in the order it was sent" do
      base_url = OpenAIStubProvider.start(notify: self())

      body =
        anthropic_body(%{
          "messages" => [
            %{"role" => "user", "content" => "first"},
            %{"role" => "assistant", "content" => "second"},
            %{"role" => "user", "content" => "third"},
            %{"role" => "assistant", "content" => "fourth"},
            %{"role" => "user", "content" => "fifth"}
          ]
        })

      assert {:ok, _conn, %Result{}} =
               Egress.ReqLLM.execute(egress_request(base_url, body), client_conn())

      assert_receive {:openai_stub_hit, "happy-json", %{body: raw}}
      messages = Jason.decode!(raw)["messages"]

      # The flattened system message leads, then the turns in wire order.
      assert Enum.map(messages, & &1["role"]) ==
               ~w(system user assistant user assistant user)

      assert Enum.map(messages, & &1["content"]) ==
               ["You are terse.", "first", "second", "third", "fourth", "fifth"]
    end
  end

  describe "streaming happy path" do
    test "synthesizes a valid Anthropic SSE stream the observation plane can settle" do
      base_url = OpenAIStubProvider.start(notify: self())
      request = egress_request(base_url, anthropic_body(%{"stream" => true}))

      assert {:ok, conn, %Result{} = result} = Egress.ReqLLM.execute(request, client_conn())

      assert conn.state == :chunked
      assert conn.status == 200

      sse = conn.resp_body
      events = SSE.parse_json(sse)
      types = Enum.map(events, & &1.json["type"])

      assert List.first(types) == "message_start"
      assert List.last(types) == "message_stop"
      assert "content_block_start" in types
      assert "content_block_stop" in types

      text =
        for %{json: %{"type" => "content_block_delta", "delta" => %{"text" => text}}} <- events,
            into: "",
            do: text

      assert text == "Hello"

      assert %{json: message_delta} =
               Enum.find(events, &(&1.json["type"] == "message_delta"))

      assert message_delta["delta"]["stop_reason"] == "end_turn"

      assert message_delta["usage"] == %{
               "input_tokens" => 40,
               "cache_read_input_tokens" => 60,
               "cache_creation_input_tokens" => 0,
               "output_tokens" => 9
             }

      # The observation plane settles translated traffic through the same
      # extractor as passthrough traffic.
      {normalized, raw_usage} = Anthropic.extract_usage(true, 200, sse)
      assert normalized["input_tokens"] == 40
      assert normalized["cache_read_tokens"] == 60
      assert normalized["output_tokens"] == 9
      assert normalized["input_includes_cached"] == false
      assert raw_usage["cache_read_input_tokens"] == 60

      assert result.relayed
      assert result.http_status == 200
      assert result.body == sse
      assert %DateTime{} = result.first_byte_at
      refute result.client_closed

      # Settlement reads usage off the Result, not re-derived from the bytes.
      assert result.usage["input_tokens"] == 40
      assert result.usage["cache_read_tokens"] == 60
      assert result.usage["output_tokens"] == 9
      assert result.usage["input_includes_cached"] == false

      # Timing entries account at chunk-write granularity — one write per
      # upstream event carrying that event's full frame list,
      # not one per SSE frame: message_start, "Hel" (whose write also opens
      # the content block), "lo", and the finish flush (stop + delta + stop).
      assert length(result.chunk_timings) == 4
      assert length(result.chunk_timings) < length(events)
      offsets = Enum.map(result.chunk_timings, fn [offset, _ms] -> offset end)
      assert offsets == Enum.sort(offsets)
      assert List.first(offsets) == 0
      assert List.last(offsets) < byte_size(sse)

      # The usage trap: include_usage must be injected on every upstream
      # OpenAI streaming call.
      assert_receive {:openai_stub_hit, "happy-stream", %{body: raw}}
      upstream = Jason.decode!(raw)
      assert upstream["stream"] == true
      assert upstream["stream_options"] == %{"include_usage" => true}
    end
  end

  describe "tool translation (an agent loop must survive the translated path)" do
    @tag :regression
    test "tool definitions reach upstream instead of being dropped as a loss" do
      # These used to be discarded and merely counted as a `:tools` translation
      # loss. The client got a 200 of prose with no tool_use, priced and
      # billed, and its agent loop broke — while the capability gate passed,
      # because it asks whether the *backend* supports tools and the limit was
      # ours.
      base_url = OpenAIStubProvider.start(notify: self())

      body =
        anthropic_body(%{
          "tools" => [
            %{
              "name" => "get_weather",
              "description" => "Look up the weather",
              "input_schema" => %{
                "type" => "object",
                "properties" => %{"city" => %{"type" => "string"}},
                "required" => ["city"]
              }
            }
          ]
        })

      assert {:ok, _conn, %Result{}} =
               Egress.ReqLLM.execute(egress_request(base_url, body), client_conn())

      assert_receive {:openai_stub_hit, "happy-json", %{body: raw}}
      upstream = Jason.decode!(raw)

      assert [%{"type" => "function", "function" => function}] = upstream["tools"]
      assert function["name"] == "get_weather"
      assert function["description"] == "Look up the weather"

      # The JSON Schema rides through verbatim rather than round-tripping via
      # NimbleOptions, which would flatten nested and union types.
      assert function["parameters"]["properties"]["city"] == %{"type" => "string"}
      assert function["parameters"]["required"] == ["city"]
    end

    test "a prior tool call and its result survive as history" do
      # Without these the model is asked to continue a conversation whose tool
      # exchange has been erased, so it re-calls the tool it already called.
      base_url = OpenAIStubProvider.start(notify: self())

      body =
        anthropic_body(%{
          "messages" => [
            %{"role" => "user", "content" => "weather in SF?"},
            %{
              "role" => "assistant",
              "content" => [
                %{
                  "type" => "tool_use",
                  "id" => "toolu_01",
                  "name" => "get_weather",
                  "input" => %{"city" => "SF"}
                }
              ]
            },
            %{
              "role" => "user",
              "content" => [
                %{"type" => "tool_result", "tool_use_id" => "toolu_01", "content" => "17C, foggy"}
              ]
            }
          ]
        })

      assert {:ok, _conn, %Result{}} =
               Egress.ReqLLM.execute(egress_request(base_url, body), client_conn())

      assert_receive {:openai_stub_hit, "happy-json", %{body: raw}}
      upstream = Jason.decode!(raw)

      assistant = Enum.find(upstream["messages"], &(&1["role"] == "assistant"))
      assert [%{"id" => "toolu_01", "function" => call}] = assistant["tool_calls"]
      assert call["name"] == "get_weather"
      assert call["arguments"] =~ "SF"

      tool_message = Enum.find(upstream["messages"], &(&1["role"] == "tool"))
      assert tool_message["tool_call_id"] == "toolu_01"
      assert to_string(tool_message["content"]) =~ "17C, foggy"
    end

    test "a request with no tools sends no tools key" do
      base_url = OpenAIStubProvider.start(notify: self())

      assert {:ok, _conn, %Result{}} =
               Egress.ReqLLM.execute(egress_request(base_url, anthropic_body()), client_conn())

      assert_receive {:openai_stub_hit, "happy-json", %{body: raw}}
      refute Map.has_key?(Jason.decode!(raw), "tools")
    end
  end

  test "Gemini clients receive a native error and the connection stays available to fail over" do
    base_url = OpenAIStubProvider.start(notify: self(), always: "error-400-context")
    request = egress_request(base_url, anthropic_body())
    backend = %{request.backend | provider: :openai}

    translated = %{
      request
      | ingress_dialect: :gemini,
        target_model: "openai:" <> @model,
        backend: backend
    }

    assert {:upstream_error, conn, result} = Egress.ReqLLM.execute(translated, client_conn())
    assert conn.state == :unset
    refute result.relayed
    assert result.http_status == 400

    assert %{"error" => %{"code" => 400, "status" => "INVALID_ARGUMENT", "message" => reason}} =
             Jason.decode!(result.body)

    assert reason =~ "maximum context length"
    assert_receive {:openai_stub_hit, _, %{body: raw}}
    assert Jason.decode!(raw)["model"] == @model
  end

  test "unsupported translation, explicit counts, missing models and unavailable keys stop before generation" do
    base_url = OpenAIStubProvider.start(notify: self())
    request = egress_request(base_url, anthropic_body())
    conn = client_conn()
    missing = {:env, "IXWAY_MISSING_TRANSLATE_#{System.unique_integer([:positive])}"}

    for {attempt, reason} <- [
          {%{request | kind: :count_tokens}, :count_tokens_unsupported},
          {%{request | backend: %{request.backend | dialect: :gemini}},
           {:unsupported_translation, :anthropic, :gemini}},
          {%{request | target_model: nil}, :no_target_model},
          {%{request | backend: %{request.backend | auth: {:bearer, missing}}},
           {:missing_credential, "stub-openai", missing}}
        ] do
      assert {:error, ^conn, ^reason} = Egress.ReqLLM.execute(attempt, conn)
    end

    refute_received {:openai_stub_hit, _, _}
  end

  test "explicit Ollama API key authentication remains an API key on the HTTP transport" do
    opts = Egress.ReqLLM.credential_options(%{provider: :ollama}, :api_key, "fixture")
    assert opts[:req_http_options][:headers] == [{"x-api-key", "fixture"}]
  end

  describe "context-length 400" do
    test "non-stream: returns a translated invalid_request_error without touching the conn" do
      base_url = OpenAIStubProvider.start(notify: self(), always: "error-400-context")
      request = egress_request(base_url, anthropic_body())
      conn = client_conn()

      assert {:upstream_error, returned_conn, %Result{} = result} =
               Egress.ReqLLM.execute(request, conn)

      # Pre-first-byte contract: the caller can still fail over or relay.
      assert returned_conn.state == :unset
      refute result.relayed

      assert result.http_status == 400
      error = Jason.decode!(result.body)
      assert error["type"] == "error"
      assert error["error"]["type"] == "invalid_request_error"
      assert error["error"]["message"] =~ "prompt is too long"
      # The upstream wording rides behind the synthesized literal.
      assert error["error"]["message"] =~ "maximum context length"
    end

    test "stream: the pre-stream error also comes back buffered, conn untouched" do
      base_url = OpenAIStubProvider.start(notify: self(), always: "error-400-context")
      request = egress_request(base_url, anthropic_body(%{"stream" => true}))

      assert {:upstream_error, returned_conn, %Result{} = result} =
               Egress.ReqLLM.execute(request, client_conn())

      assert returned_conn.state == :unset
      assert result.http_status == 400

      error = Jason.decode!(result.body)
      assert error["error"]["type"] == "invalid_request_error"
      assert error["error"]["message"] =~ "prompt is too long"
    end
  end

  describe "authentication 401" do
    test "translates into the Anthropic authentication_error envelope" do
      base_url = OpenAIStubProvider.start(notify: self(), always: "error-401")
      request = egress_request(base_url, anthropic_body())

      assert {:upstream_error, returned_conn, %Result{} = result} =
               Egress.ReqLLM.execute(request, client_conn())

      assert returned_conn.state == :unset
      assert result.http_status == 401

      error = Jason.decode!(result.body)
      assert error["type"] == "error"
      assert error["error"]["type"] == "authentication_error"
      assert error["error"]["message"] =~ "Incorrect API key"
    end
  end

  describe "unknown usage stays NULL" do
    test "partial upstream usage stays unknown in every translated client dialect" do
      base_url = OpenAIStubProvider.start(always: "json-partial-usage")

      for {dialect, body, input_field, output_field} <- [
            {:anthropic, anthropic_body(), "input_tokens", "output_tokens"},
            {:openai_chat,
             %{"model" => @model, "messages" => [%{"role" => "user", "content" => "hi"}]},
             "prompt_tokens", "completion_tokens"},
            {:responses, %{"model" => @model, "input" => "hi"}, "input_tokens", "output_tokens"}
          ] do
        request = %{egress_request(base_url, body) | ingress_dialect: dialect}
        assert {:ok, conn, result} = Egress.ReqLLM.execute(request, client_conn())
        usage = Jason.decode!(conn.resp_body)["usage"]
        assert usage[input_field] == nil
        # The pinned decoder may discard the entire partial usage object.
        # Neither wire count may be replaced by a fabricated zero.
        assert usage[output_field] in [nil, 9]
        assert usage["total_tokens"] == nil

        assert is_nil(result.usage) or
                 (is_nil(result.usage["input_tokens"]) and result.usage["usage_complete"] == false)
      end
    end

    test "opening usage cannot price a stream that has no closing usage report" do
      base_url = OpenAIStubProvider.start(always: "stream-opening-usage")
      request = egress_request(base_url, anthropic_body(%{"stream" => true}))
      assert {:ok, conn, result} = Egress.ReqLLM.execute(request, client_conn())
      assert conn.status == 200
      assert result.usage["input_tokens"] == 40
      refute result.usage["usage_complete"]
      assert Ixway.Pricing.cost(@model, result.usage, DateTime.utc_now()).unpriced
    end

    test "a stream whose upstream never reports usage settles as UNPRICED, not $0" do
      base_url = OpenAIStubProvider.start(notify: self(), always: "stream-no-usage")
      request = egress_request(base_url, anthropic_body(%{"stream" => true}))

      assert {:ok, conn, %Result{} = result} = Egress.ReqLLM.execute(request, client_conn())

      sse = conn.resp_body
      events = SSE.parse_json(sse)

      # Absence must be distinguishable from a real zero: message_delta
      # carries no usage object at all.
      assert %{json: message_delta} = Enum.find(events, &(&1.json["type"] == "message_delta"))
      refute Map.has_key?(message_delta, "usage")

      # message_start keeps the usage keys clients dereference, but null.
      assert %{json: %{"message" => %{"usage" => start_usage}}} =
               Enum.find(events, &(&1.json["type"] == "message_start"))

      assert start_usage == %{"input_tokens" => nil, "output_tokens" => nil}

      # The observation plane's own extractor sees NULLs, never zeros …
      {normalized, _raw} = Anthropic.extract_usage(true, 200, sse)
      assert normalized["input_tokens"] == nil
      assert normalized["output_tokens"] == nil
      assert normalized["cache_read_tokens"] == nil

      # … so pricing lands on first-class UNPRICED instead of a trusted $0.
      costing = Ixway.Pricing.cost(@model, normalized, DateTime.utc_now())
      assert costing.unpriced
      assert costing.cost_usd == nil

      assert result.usage == nil
    end

    test "a non-stream response with no usage object yields NULL fields, not zeros" do
      base_url = OpenAIStubProvider.start(notify: self(), always: "json-no-usage")
      request = egress_request(base_url, anthropic_body())

      assert {:ok, conn, %Result{} = result} = Egress.ReqLLM.execute(request, client_conn())

      body = Jason.decode!(conn.resp_body)
      assert body["usage"] == %{"input_tokens" => nil, "output_tokens" => nil}

      {normalized, _raw} = Anthropic.extract_usage(false, 200, conn.resp_body)
      assert normalized["input_tokens"] == nil
      assert normalized["output_tokens"] == nil

      costing = Ixway.Pricing.cost(@model, normalized, DateTime.utc_now())
      assert costing.unpriced
      assert costing.cost_usd == nil

      assert result.usage == nil
    end
  end

  describe "DeepSeek cache accounting (the billing landmine)" do
    test "prompt_cache_hit_tokens moves to cache_read_input_tokens instead of over-counting input" do
      base_url = OpenAIStubProvider.start(notify: self(), always: "deepseek-json")
      request = egress_request(base_url, anthropic_body())

      assert {:ok, conn, %Result{} = result} = Egress.ReqLLM.execute(request, client_conn())

      body = Jason.decode!(conn.resp_body)

      # prompt_tokens (100) includes the 60 cache hits; the Anthropic shape
      # must report input_tokens = 40 (the cache misses), never 100.
      assert body["usage"] == %{
               "input_tokens" => 40,
               "cache_read_input_tokens" => 60,
               "cache_creation_input_tokens" => 0,
               "output_tokens" => 9
             }

      assert result.usage["input_tokens"] == 40
      assert result.usage["cache_read_tokens"] == 60
      assert result.usage["output_tokens"] == 9
      assert result.usage["input_includes_cached"] == false
    end
  end

  describe "parallel tool calls (index is the correlation key)" do
    test "interleaved argument fragments stay on their own tool_use blocks" do
      base_url = OpenAIStubProvider.start(notify: self(), always: "stream-tools")
      request = egress_request(base_url, anthropic_body(%{"stream" => true}))

      assert {:ok, conn, %Result{}} = Egress.ReqLLM.execute(request, client_conn())

      events = SSE.parse_json(conn.resp_body)

      starts =
        for %{json: %{"type" => "content_block_start", "content_block" => block} = json} <-
              events,
            do: {json["index"], block["type"], block["id"], block["name"]}

      assert [
               {index_a, "tool_use", "call_a", "get_weather"},
               {index_b, "tool_use", "call_b", "get_time"}
             ] = starts

      assert index_a != index_b

      # The corruption case: interleaved fragments of two parallel calls
      # must reassemble into valid JSON per block.
      reassembled =
        events
        |> Enum.flat_map(fn
          %{json: %{"type" => "content_block_delta", "index" => index, "delta" => delta}} ->
            case delta do
              %{"type" => "input_json_delta", "partial_json" => partial} -> [{index, partial}]
              _delta -> []
            end

          _event ->
            []
        end)
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
        |> Map.new(fn {index, fragments} -> {index, Jason.decode!(Enum.join(fragments))} end)

      assert reassembled == %{
               index_a => %{"city" => "SF"},
               index_b => %{"tz" => "PST"}
             }

      # Every opened block closes under its own index, and the stream ends
      # with the mapped tool_use stop reason.
      stops =
        for %{json: %{"type" => "content_block_stop"} = json} <- events, do: json["index"]

      assert Enum.sort(stops) == Enum.sort([index_a, index_b])

      assert %{json: message_delta} = Enum.find(events, &(&1.json["type"] == "message_delta"))
      assert message_delta["delta"]["stop_reason"] == "tool_use"
      assert List.last(events).json["type"] == "message_stop"
    end
  end

  describe "count_tokens on a translated backend" do
    @tag :regression
    test "returns :count_tokens_unsupported without running a generation upstream" do
      base_url = OpenAIStubProvider.start(notify: self())
      parsed = anthropic_body()

      request = %{
        egress_request(base_url, parsed)
        | url: base_url <> "/v1/messages/count_tokens"
      }

      assert {:error, conn, :count_tokens_unsupported} =
               Egress.ReqLLM.execute(request, client_conn())

      # Conn untouched: the gateway's candidate loop can fail over cleanly.
      assert conn.state == :unset

      # The regression: this used to burn real tokens on a full completion.
      refute_receive {:openai_stub_hit, _scenario, _info}, 200
    end
  end
end
