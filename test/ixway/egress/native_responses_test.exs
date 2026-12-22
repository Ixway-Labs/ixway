defmodule Ixway.Egress.NativeResponsesTest do
  use ExUnit.Case, async: true

  alias Ixway.CodexStubProvider
  alias Ixway.Egress.{ReqLLM, Request}
  alias Ixway.Gateway.Backend

  test "provider-native OpenAI Responses replays opaque reasoning, phase and tools verbatim" do
    url = CodexStubProvider.start(always: "custom-stream", notify: self())

    for stream <- [true, false] do
      input = [
        %{"role" => "user", "content" => "Inspect this"},
        %{
          "type" => "reasoning",
          "id" => "rs_previous",
          "encrypted_content" => "opaque-provider-state",
          "summary" => []
        },
        %{
          "type" => "message",
          "role" => "assistant",
          "phase" => "commentary",
          "content" => [%{"type" => "output_text", "text" => "Checking"}]
        },
        %{
          "type" => "custom_tool_call",
          "call_id" => "call_previous",
          "name" => "exec",
          "namespace" => "functions",
          "input" => "{\"literal\":true}"
        },
        %{"type" => "custom_tool_call_output", "call_id" => "call_previous", "output" => "done"},
        %{"role" => "user", "content" => "Continue"}
      ]

      body = %{
        "model" => "gpt-5.6-sol",
        "input" => input,
        "stream" => stream,
        "store" => false,
        "access_programs" => %{"cyber" => "standard"},
        "reasoning" => %{"effort" => "high"},
        "include" => ["reasoning.encrypted_content"]
      }

      request = %Request{
        method: "POST",
        url: url <> "/v1/responses",
        headers: [],
        body: Jason.encode!(body),
        parsed_body: body,
        ingress_dialect: :responses,
        target_model: body["model"],
        stream: stream,
        receive_timeout: 5000,
        backend: %Backend{id: "native-openai", provider: :openai, base_url: url, auth: :none}
      }

      assert {:ok, conn, _} = ReqLLM.execute(request, Plug.Test.conn(:post, "/v1/responses", ""))
      assert conn.status == 200
      assert_receive {:codex_stub_hit, "custom-stream", %{body: raw}}
      upstream = Jason.decode!(raw)
      assert upstream == Map.put(body, "stream", true)

      if stream do
        assert conn.resp_body == IO.iodata_to_binary(CodexStubProvider.custom_stream_chunks())
      else
        assert [%{"type" => "custom_tool_call", "namespace" => "functions"}] =
                 Jason.decode!(conn.resp_body)["output"]
      end
    end
  end

  test "a continuation of provider-stored state relays natively, and nowhere else" do
    url = CodexStubProvider.start(always: "custom-stream", notify: self())

    body = %{
      "model" => "gpt-5.6-sol",
      "input" => [
        %{"type" => "item_reference", "id" => "msg_previous"},
        %{"role" => "user", "content" => "Continue"}
      ],
      "previous_response_id" => "resp_previous",
      "stream" => true,
      "store" => true
    }

    request = %Request{
      method: "POST",
      url: url <> "/v1/responses",
      headers: [],
      body: Jason.encode!(body),
      parsed_body: body,
      ingress_dialect: :responses,
      stored_state: true,
      target_model: body["model"],
      stream: true,
      receive_timeout: 5000,
      backend: %Backend{id: "native-openai", provider: :openai, base_url: url, auth: :none}
    }

    assert {:ok, conn, _} = ReqLLM.execute(request, Plug.Test.conn(:post, "/v1/responses", ""))
    assert conn.status == 200
    assert_receive {:codex_stub_hit, "custom-stream", %{body: raw}}
    assert Jason.decode!(raw) == body

    for {backend, model} <- [
          {%Backend{id: "codex", provider: :openai_codex, base_url: url, auth: :none},
           "gpt-5.6-sol"},
          {%Backend{
             id: "claude",
             provider: :anthropic,
             dialect: :anthropic,
             base_url: url,
             auth: {:bearer, "synthetic"}
           }, "claude-sonnet-4-5"}
        ] do
      assert {:error, _conn, :stored_state_requires_responses} =
               ReqLLM.execute(
                 %{request | backend: backend, target_model: model},
                 Plug.Test.conn(:post, "/v1/responses", "")
               )

      refute_receive {:codex_stub_hit, _, _}
    end
  end
end
