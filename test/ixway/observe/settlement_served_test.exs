defmodule Ixway.Observe.SettlementServedTest do
  @moduledoc """
  What the provider reported serving (ADR-0295), read at settlement from the
  bytes it wrote, and refused from bytes it did not.

  Every positive case asserts a concrete provider value that differs from
  what was dispatched, so a reader defaulting from `resolved_model` cannot
  pass. Every negative case carries a body that names a model, so a reader
  that ignored authorship would record it.

  `prepare/1` reads the gateway Registry and pricing ETS tables; see
  `Ixway.Observe.SettlementTest` for why async is safe.
  """

  use ExUnit.Case, async: true

  alias Ixway.Gateway.RoutingDecision
  alias Ixway.Observe.{Envelope, Settlement}
  alias Ixway.SessionFixture

  @fixtures "test/support/fixtures"

  defp fixture(path), do: File.read!(Path.join(@fixtures, path))

  defp envelope(overrides) do
    struct!(
      %Envelope{
        ingress_dialect: :anthropic,
        method: "POST",
        path: "/v1/messages",
        requested_at: ~U[2026-11-30 00:00:00Z],
        status: :ok,
        http_status: 200,
        stream: false,
        requested_model: "client-alias",
        resolved_model: "dispatched-model",
        backend_id: "b",
        egress_path: :passthrough,
        relay: %{us: 0, chunks: 1, origin: :upstream},
        request_body: ~s({"model":"client-alias","messages":[]})
      },
      overrides
    )
  end

  defp served(overrides), do: Settlement.prepare(envelope(overrides)).fields

  defp served_fields(fields) do
    Map.take(fields, [
      :served_model,
      :served_source,
      :served_config_fingerprint,
      :served_service_tier,
      :served_response_id,
      :provider_conversation_id
    ])
  end

  describe "Anthropic" do
    test "a streamed passthrough reads message_start, and blocks are unchanged" do
      exchange = SessionFixture.exchange("cc-2.1.332-content-bridge", 2)

      settlement =
        Settlement.prepare(
          envelope(
            stream: true,
            request_body: Jason.encode!(exchange.request),
            response_body: exchange.response
          )
        )

      assert served_fields(settlement.fields) == %{
               served_model: "claude-opus-5-5",
               served_source: "response",
               served_config_fingerprint: nil,
               # The fixture's tier is anonymized; it is read verbatim.
               served_service_tier: "8u1ngpz0",
               served_response_id: "msg_011ChsHGeayst4HskQm5fFxd",
               provider_conversation_id: nil
             }

      assert settlement.response_blocks == SessionFixture.response_blocks(exchange)
      assert settlement.response_blocks != []
    end

    test "a real Ollama JSON body names its model and id" do
      fields = served(response_body: fixture("openai_compatible/ollama_message.json"))

      assert fields.served_model == "NitrAI/VibeThinker-3B:latest"
      assert fields.served_source == "response"
      assert fields.served_response_id == "msg_f5ec0e8102393b22b032c48d"
      assert fields.served_service_tier == nil
    end

    test "an error after message_start keeps the model that started the stream" do
      body =
        fixture("anthropic_wire/ollama_text_stream.sse")
        |> String.split("event: content_block_delta", parts: 2)
        |> hd()
        |> Kernel.<>(
          "event: error\ndata: " <>
            Jason.encode!(%{
              "type" => "error",
              "error" => %{"type" => "overloaded_error", "message" => "Overloaded"}
            }) <> "\n\n"
        )

      fields = served(stream: true, response_body: body)

      assert fields.status == "upstream_error"
      assert fields.served_model == "gemma4:12b"
      assert fields.served_source == "response"
      assert fields.served_response_id == "msg_499aa2b48440d44f8a3aa370"
    end

    test "an error body and a token count are read and name no model" do
      for {status, body} <- [
            {404, fixture("anthropic_wire/ollama_model_not_found.json")},
            {200, ~s({"input_tokens":42})}
          ] do
        fields = served(http_status: status, response_body: body)
        assert fields.served_source == "absent"
        assert fields.served_model == nil
        assert fields.served_response_id == nil
      end
    end

    test "a truncated settlement copy and a client disconnect still name the model" do
      body = fixture("anthropic_wire/ollama_text_stream.sse")
      # Cut mid-frame, as the settlement-copy cap does.
      truncated = binary_part(body, 0, div(byte_size(body), 2))

      for overrides <- [
            [stream: true, response_body: truncated, interrupted: true],
            [stream: true, response_body: truncated, status: :client_cancelled, interrupted: true]
          ] do
        fields = served(overrides)
        assert fields.served_model == "gemma4:12b"
        assert fields.served_source == "response"
      end
    end
  end

  describe "OpenAI Chat Completions" do
    test "a real streamed body names model, id and system_fingerprint" do
      fields =
        served(
          ingress_dialect: :openai_chat,
          path: "/v1/chat/completions",
          stream: true,
          response_body: fixture("openai_compatible/ollama_chat_stream.sse")
        )

      assert served_fields(fields) == %{
               served_model: "NitrAI/VibeThinker-3B:latest",
               served_source: "response",
               served_config_fingerprint: "fp_ollama",
               served_service_tier: nil,
               served_response_id: "chatcmpl-163",
               provider_conversation_id: nil
             }
    end

    test "a JSON body names model, id, fingerprint and tier" do
      body =
        Jason.encode!(%{
          "id" => "chatcmpl-abc",
          "object" => "chat.completion",
          "model" => "gpt-5-2026-08-07",
          "system_fingerprint" => "fp_44709d6fcb",
          "service_tier" => "default",
          "choices" => [
            %{
              "index" => 0,
              "message" => %{"role" => "assistant", "content" => "hi"},
              "finish_reason" => "stop"
            }
          ],
          "usage" => %{"prompt_tokens" => 3, "completion_tokens" => 1}
        })

      fields =
        served(ingress_dialect: :openai_chat, path: "/v1/chat/completions", response_body: body)

      assert served_fields(fields) == %{
               served_model: "gpt-5-2026-08-07",
               served_source: "response",
               served_config_fingerprint: "fp_44709d6fcb",
               served_service_tier: "default",
               served_response_id: "chatcmpl-abc",
               provider_conversation_id: nil
             }
    end
  end

  describe "Responses" do
    defp responses_stream(terminal_type, status) do
      object = fn status ->
        %{
          "id" => "resp_1",
          "object" => "response",
          "status" => status,
          "model" => "gpt-5-codex-2026-09-01",
          "service_tier" => "priority",
          "output" => []
        }
      end

      [
        %{"type" => "response.created", "response" => object.("in_progress")},
        %{"type" => terminal_type, "response" => object.(status)}
      ]
      |> Enum.map_join(fn event -> "data: " <> Jason.encode!(event) <> "\n\n" end)
    end

    for {terminal, status} <- [
          {"response.completed", "completed"},
          {"response.failed", "failed"},
          {"response.incomplete", "incomplete"}
        ] do
      test "a #{status} stream still names what served it" do
        fields =
          served(
            ingress_dialect: :responses,
            path: "/v1/responses",
            stream: true,
            response_body: responses_stream(unquote(terminal), unquote(status))
          )

        assert fields.served_model == "gpt-5-codex-2026-09-01"
        assert fields.served_service_tier == "priority"
        assert fields.served_response_id == "resp_1"
        assert fields.served_source == "response"
      end
    end

    test "a real non-streamed body" do
      fields =
        served(
          ingress_dialect: :responses,
          path: "/v1/responses",
          response_body: fixture("openai_compatible/ollama_responses.json")
        )

      assert fields.served_model == "NitrAI/VibeThinker-3B:latest"
      assert fields.served_service_tier == "default"
      assert fields.served_response_id == "resp_45551"
    end

    test "a native Responses relay settles as req_llm and is read as provider-authored" do
      fields =
        served(
          ingress_dialect: :responses,
          path: "/v1/responses",
          egress_path: :req_llm,
          relay: %{us: 0, chunks: 1, origin: :upstream},
          response_body: fixture("openai_compatible/ollama_responses.json")
        )

      assert fields.served_source == "response"
      assert fields.served_model == "NitrAI/VibeThinker-3B:latest"
    end
  end

  describe "a provider-assigned conversation" do
    # OpenAI's Responses object carries `"conversation": {"id": "conv_..."}`
    # when the response was added to a conversation, and null otherwise
    # (openai-python `types/responses/response.py`). No captured fixture
    # carries one, so these bodies add it to the captured Ollama response.
    defp with_conversation(conversation) do
      "openai_compatible/ollama_responses.json"
      |> fixture()
      |> Jason.decode!()
      |> Map.put("conversation", conversation)
      |> Jason.encode!()
    end

    defp responses(overrides) do
      served([ingress_dialect: :responses, path: "/v1/responses"] ++ overrides)
    end

    test "a non-streamed response records the conversation it names" do
      fields = responses(response_body: with_conversation(%{"id" => "conv_68f2a1"}))

      assert fields.provider_conversation_id == "conv_68f2a1"
      assert fields.served_source == "response"
    end

    test "a stream records the conversation its response events name" do
      object = fn status ->
        %{
          "id" => "resp_1",
          "object" => "response",
          "status" => status,
          "model" => "gpt-5-2026-08-01",
          "conversation" => %{"id" => "conv_stream"},
          "output" => []
        }
      end

      body =
        [
          %{"type" => "response.created", "response" => object.("in_progress")},
          %{"type" => "response.completed", "response" => object.("completed")}
        ]
        |> Enum.map_join(fn event -> "data: " <> Jason.encode!(event) <> "\n\n" end)

      assert responses(stream: true, response_body: body).provider_conversation_id ==
               "conv_stream"
    end

    test "absent, null, a bare string or an oversize id records nothing" do
      for conversation <- [nil, "conv_bare", %{"id" => String.duplicate("c", 300)}, %{}] do
        fields = responses(response_body: with_conversation(conversation))
        assert fields.provider_conversation_id == nil, inspect(conversation)
        assert fields.served_model == "NitrAI/VibeThinker-3B:latest"
      end

      assert responses(response_body: fixture("openai_compatible/ollama_responses.json"))
             |> Map.fetch!(:provider_conversation_id) == nil
    end

    test "a conversation the client sent is not a provider label" do
      fields =
        responses(
          request_body:
            ~s({"model":"m","input":"x","conversation":"conv_client","previous_response_id":"resp_0"}),
          response_body: fixture("openai_compatible/ollama_responses.json")
        )

      assert fields.provider_conversation_id == nil
    end

    test "only the Responses reader reads it" do
      chat =
        "openai_compatible/deepseek.json"
        |> fixture()
        |> Jason.decode!()
        |> Map.put("conversation", %{"id" => "conv_chat"})
        |> Jason.encode!()

      fields =
        served(ingress_dialect: :openai_chat, path: "/v1/chat/completions", response_body: chat)

      assert fields.served_source == "response"
      assert fields.provider_conversation_id == nil
    end

    test "translated bytes and a semantic-cache replay never carry it" do
      body = with_conversation(%{"id" => "conv_elsewhere"})

      translated =
        responses(
          egress_path: :req_llm,
          relay: %{us: 0, chunks: 1, origin: :translated},
          response_body: body
        )

      cached =
        responses(
          routing_decision: %RoutingDecision{
            requested_model: "client-alias",
            attempts: [
              %{target: %{backend: "b", model: "dispatched-model"}, outcome: :semantic_cache}
            ]
          },
          relay: %{us: 0, chunks: 1, origin: :gateway},
          response_body: body
        )

      assert translated.served_source == "translated"
      assert translated.provider_conversation_id == nil
      assert cached.served_source == "semantic_cache"
      assert cached.provider_conversation_id == nil
    end
  end

  describe "Gemini" do
    @gemini_chunks [
      %{
        "candidates" => [%{"content" => %{"role" => "model", "parts" => [%{"text" => "Hel"}]}}],
        "modelVersion" => "gemini-3-flash-001",
        "responseId" => "gemini-resp-1"
      },
      %{
        "candidates" => [
          %{
            "content" => %{"role" => "model", "parts" => [%{"text" => "lo"}]},
            "finishReason" => "STOP"
          }
        ],
        "usageMetadata" => %{"promptTokenCount" => 3, "candidatesTokenCount" => 2},
        "modelVersion" => "gemini-3-flash-001",
        "responseId" => "gemini-resp-1"
      }
    ]

    test "SSE, JSON-array and buffered bodies name modelVersion and responseId" do
      sse = Enum.map_join(@gemini_chunks, &("data: " <> Jason.encode!(&1) <> "\n\n"))

      for {stream, body} <- [
            {true, sse},
            {true, Jason.encode!(@gemini_chunks)},
            {false, Jason.encode!(List.last(@gemini_chunks))}
          ] do
        fields =
          served(
            ingress_dialect: :gemini,
            path: "/v1beta/models/gemini-3-flash:generateContent",
            stream: stream,
            response_body: body
          )

        assert fields.served_model == "gemini-3-flash-001", inspect(body)
        assert fields.served_response_id == "gemini-resp-1"
        assert fields.served_source == "response"
      end
    end
  end

  describe "bodies with no block assembler" do
    test "embeddings and completions name what served them and walk no blocks" do
      embeddings =
        Jason.encode!(%{
          "object" => "list",
          "data" => [%{"object" => "embedding", "index" => 0, "embedding" => [0.1, 0.2]}],
          "model" => "text-embedding-3-small",
          "usage" => %{"prompt_tokens" => 2, "total_tokens" => 2}
        })

      completion = %{
        "id" => "cmpl-1",
        "object" => "text_completion",
        "model" => "gpt-3.5-turbo-instruct",
        "system_fingerprint" => "fp_c",
        "choices" => [%{"index" => 0, "text" => "ok", "finish_reason" => "stop"}]
      }

      completion_sse =
        "data: " <> Jason.encode!(completion) <> "\n\ndata: [DONE]\n\n"

      for {dialect, stream, body, model, id} <- [
            {:openai_embeddings, false, embeddings, "text-embedding-3-small", nil},
            {:openai_completions, false, Jason.encode!(completion), "gpt-3.5-turbo-instruct",
             "cmpl-1"},
            {:openai_completions, true, completion_sse, "gpt-3.5-turbo-instruct", "cmpl-1"}
          ] do
        settlement =
          Settlement.prepare(
            envelope(
              ingress_dialect: dialect,
              path: "/v1/x",
              stream: stream,
              request_body: ~s({"model":"m","input":"x","prompt":"x"}),
              response_body: body
            )
          )

        assert settlement.fields.served_model == model
        assert settlement.fields.served_response_id == id
        assert settlement.fields.served_source == "response"
        assert settlement.response_blocks == []
      end
    end
  end

  describe "bytes the provider did not write" do
    @echoed ~s({"id":"msg_x","model":"client-alias","usage":{"input_tokens":1,"output_tokens":1}})

    test "translated output is marked translated and never records the echoed model" do
      for relay <- [%{us: 0, chunks: 1, origin: :translated}, %{us: 0, chunks: 1}, nil] do
        fields = served(egress_path: :req_llm, relay: relay, response_body: @echoed)

        assert served_fields(fields) == %{
                 served_model: nil,
                 served_source: "translated",
                 served_config_fingerprint: nil,
                 served_service_tier: nil,
                 served_response_id: nil,
                 provider_conversation_id: nil
               }
      end
    end

    test "a semantic-cache hit inherits none of the original call's identifiers" do
      decision = %RoutingDecision{
        requested_model: "client-alias",
        attempts: [
          %{target: %{backend: "b", model: "dispatched-model"}, outcome: :semantic_cache}
        ]
      }

      fields =
        served(
          routing_decision: decision,
          relay: %{us: 0, chunks: 1, origin: :gateway},
          request_ids: %{ours: Ecto.UUID.generate(), upstream: nil},
          response_body: fixture("openai_compatible/ollama_message.json")
        )

      assert fields.served_source == "semantic_cache"
      assert fields.served_model == nil
      assert fields.served_response_id == nil
      assert fields.upstream_request_id == nil
    end

    test "gateway errors, gateway-written refusals and System One have no provider response" do
      for overrides <- [
            [status: :gateway_error, http_status: 503, response_body: nil],
            [
              relay: %{us: 0, chunks: 0, origin: :gateway},
              http_status: 403,
              response_body: @echoed
            ],
            [egress_path: :system_one, ingress_dialect: :system_one, response_body: nil],
            # A budget refusal is emitted before any dispatch: no egress path.
            [egress_path: nil, relay: nil, http_status: 429, response_body: @echoed]
          ] do
        assert %{served_source: "no_response", served_model: nil} =
                 overrides |> served() |> served_fields()
      end
    end

    test "a native batch result is the provider's body" do
      fields =
        served(
          egress_path: :native_batch,
          relay: nil,
          response_body: fixture("openai_compatible/ollama_message.json")
        )

      assert fields.served_source == "response"
      assert fields.served_model == "NitrAI/VibeThinker-3B:latest"
    end
  end

  describe "bounds" do
    test "an oversize or control-character model is dropped as unreadable" do
      for model <- [String.duplicate("m", 256), "gpt\u0000x", "gpt\nx", 42] do
        body = Jason.encode!(%{"id" => "msg_ok", "model" => model, "content" => []})
        fields = served(response_body: body)

        assert fields.served_source == "unreadable", inspect(model)
        assert fields.served_model == nil
        assert fields.served_response_id == "msg_ok"
      end
    end

    test "an oversize ancillary value is dropped without hiding the model" do
      body =
        Jason.encode!(%{
          "id" => String.duplicate("i", 300),
          "model" => "m-1",
          "content" => []
        })

      fields = served(response_body: body)
      assert fields.served_source == "response"
      assert fields.served_model == "m-1"
      assert fields.served_response_id == nil
    end

    test "an empty model is absent, not a value" do
      fields = served(response_body: ~s({"model":"","content":[]}))
      assert fields.served_source == "absent"
      assert fields.served_model == nil
    end

    test "the upstream request id is bounded and an echo of the client's own id is dropped" do
      cases = [
        {"req_provider", [], "req_provider"},
        {String.duplicate("r", 300), [], nil},
        {"client-chosen", [{"X-Request-Id", "client-chosen"}], nil},
        {"req_provider", [{"x-request-id", "client-chosen"}], "req_provider"}
      ]

      for {upstream, headers, expected} <- cases do
        fields =
          served(
            request_headers: headers,
            request_ids: %{ours: Ecto.UUID.generate(), upstream: upstream},
            response_body: fixture("openai_compatible/ollama_message.json")
          )

        assert fields.upstream_request_id == expected
      end
    end
  end

  describe "the response a Responses request continues" do
    defp previous(overrides) do
      served(
        [
          ingress_dialect: :responses,
          path: "/v1/responses",
          response_body: fixture("openai_compatible/ollama_responses.json")
        ] ++ overrides
      ).previous_response_id
    end

    test "is read from the request body, bounded" do
      body = fn id ->
        Jason.encode!(%{"model" => "m", "input" => "x", "previous_response_id" => id})
      end

      assert previous(request_body: body.("resp_parent")) == "resp_parent"
      assert previous(request_body: body.(String.duplicate("r", 300))) == nil
      assert previous(request_body: body.("resp\nx")) == nil
      assert previous(request_body: body.("")) == nil
      assert previous(request_body: body.(42)) == nil
      assert previous(request_body: ~s({"model":"m","input":"x"})) == nil
    end

    test "only on the Responses ingress" do
      body = ~s({"model":"m","messages":[],"previous_response_id":"resp_parent"})

      fields =
        served(
          ingress_dialect: :openai_chat,
          path: "/v1/chat/completions",
          request_body: body,
          response_body: fixture("openai_compatible/deepseek.json")
        )

      assert fields.previous_response_id == nil
    end
  end
end
