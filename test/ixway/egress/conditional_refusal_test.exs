defmodule Ixway.Egress.ConditionalRefusalTest do
  use ExUnit.Case, async: false

  alias Ixway.Egress.{Passthrough, ReqLLM, Request}
  alias Ixway.Gateway.Backend

  defp upstream(status, body) do
    plug = fn conn, _opts ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, body)
    end

    pid = start_supervised!({Bandit, plug: plug, port: 0, ip: :loopback})
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{port}"
  end

  defp request(url, safety_fallback) do
    %Request{
      method: "POST",
      url: url <> "/v1/messages",
      body: "{}",
      headers: [],
      backend: nil,
      ingress_dialect: :anthropic,
      safety_fallback: safety_fallback,
      stream: false
    }
  end

  test "inspection buffers only opted-in requests and returns refusal bytes unrelayed" do
    body = ~s({"stop_reason":"refusal","usage":{"input_tokens":10,"output_tokens":2}})
    url = upstream(200, body)
    conn = Plug.Test.conn(:post, "/v1/messages", "")
    assert {:upstream_error, ^conn, result} = Passthrough.execute(request(url, true), conn)
    assert result.body == body
    assert result.error == :safety_refusal
    refute result.relayed
    assert {:ok, delivered, result} = Passthrough.execute(request(url, false), conn)
    assert delivered.resp_body == body
    assert result.relayed
  end

  test "buffered success preserves exact bytes, and exceeding the inspection cap resumes the full relay" do
    original = Application.get_env(:ixway, Ixway.Gateway)
    on_exit(fn -> Application.put_env(:ixway, Ixway.Gateway, original) end)

    body =
      Jason.encode!(%{"content" => [%{"type" => "text", "text" => String.duplicate("x", 500)}]})

    url = upstream(200, body)
    conn = Plug.Test.conn(:post, "/v1/messages", "")
    assert {:ok, delivered, result} = Passthrough.execute(request(url, true), conn)
    assert delivered.resp_body == body
    refute result.copy_truncated

    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.put(original, :max_settlement_copy_bytes, 64)
    )

    assert {:ok, delivered, result} = Passthrough.execute(request(url, true), conn)
    assert delivered.resp_body == body
    assert result.relayed
    assert result.copy_truncated
  end

  test "translation retains a safety signal before the dialect's error mapping drops the upstream code" do
    body = ~s({"error":{"code":"content_policy_violation","message":"Refused"}})
    url = upstream(400, body)
    conn = Plug.Test.conn(:post, "/v1/messages", "")
    assert {:upstream_error, ^conn, result} = ReqLLM.execute(translated_request(url), conn)
    assert result.error == :safety_refusal
    assert result.http_status == 400
    assert Jason.decode!(result.body)["error"]["message"] == "Refused"
  end

  test "a translated buffered completion retains a structured refusal before it can reach the client" do
    body =
      Jason.encode!(%{
        "id" => "chatcmpl-refusal",
        "object" => "chat.completion",
        "created" => 0,
        "model" => "gpt-4o-mini",
        "choices" => [
          %{
            "index" => 0,
            "message" => %{"role" => "assistant", "content" => nil, "refusal" => "Refused"},
            "finish_reason" => "content_filter"
          }
        ],
        "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 2, "total_tokens" => 12}
      })

    url = upstream(200, body)
    conn = Plug.Test.conn(:post, "/v1/messages", "")
    assert {:upstream_error, ^conn, result} = ReqLLM.execute(translated_request(url), conn)
    assert result.http_status == 200
    assert result.error == :safety_refusal
    assert result.usage["input_tokens"] == 10
    refute result.relayed
  end

  defp translated_request(url) do
    parsed = %{
      "model" => "gpt-4o-mini",
      "max_tokens" => 16,
      "stream" => false,
      "messages" => [%{"role" => "user", "content" => "ordinary request"}]
    }

    backend =
      Backend.from_config!(%{
        id: "refusal-translate",
        dialect: :openai_chat,
        engine: :cloud,
        provider: :openai,
        models: ["gpt-4o-mini"],
        base_url: url,
        auth: {:bearer, "test"}
      })

    %Request{
      method: "POST",
      url: url <> "/v1/chat/completions",
      headers: [],
      body: Jason.encode!(parsed),
      parsed_body: parsed,
      backend: backend,
      target_model: "gpt-4o-mini",
      ingress_dialect: :anthropic,
      kind: :chat,
      safety_fallback: true,
      stream: false
    }
  end
end
