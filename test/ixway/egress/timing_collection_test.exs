defmodule Ixway.Egress.TimingCollectionTest do
  # Pins that per-chunk `[byte_offset, ms]` timing lists are only collected
  # while the global raw-capture switch is on — their sole runtime
  # consumer is the `raw_captures` insert, and with capture off they were
  # deep-copied through four process hops just to be dropped. Toggles
  # `Application` env (and the ReqLLM half drives a global Finch), so no
  # async.
  use ExUnit.Case, async: false

  alias Ixway.Bench.StubProvider
  alias Ixway.Egress
  alias Ixway.Egress.Result
  alias Ixway.Gateway.Backend
  alias Ixway.OpenAIStubProvider

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway, [])
    on_exit(fn -> Application.put_env(:ixway, Ixway.Gateway, original) end)
    %{gateway_config: original}
  end

  defp set_raw_capture(config, enabled) do
    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(config, :raw_capture, enabled))
  end

  ## Passthrough

  defp passthrough_request(base_url, body) do
    %Egress.Request{
      method: "POST",
      url: base_url <> "/v1/messages",
      headers: [{"content-type", "application/json"}],
      body: Jason.encode!(body),
      backend: %Backend{
        id: "stub",
        dialect: :anthropic,
        base_url: base_url,
        auth: :none,
        models: ["llama-3.1-8b", "claude-haiku-4-5"]
      },
      stream: body["stream"] == true,
      receive_timeout: 15_000
    }
  end

  defp stream_body, do: %{"model" => "claude-haiku-4-5", "stream" => true}

  test "passthrough skips timing collection when raw capture is off, body intact", %{
    gateway_config: config
  } do
    set_raw_capture(config, false)
    base_url = StubProvider.start()
    conn = Plug.Test.conn(:post, "/v1/messages", "")

    assert {:ok, _conn, %Result{} = result} =
             Egress.Passthrough.execute(passthrough_request(base_url, stream_body()), conn)

    assert result.chunk_timings == []
    # Only the timings are skipped — the settlement copy, first-byte clock,
    # and relay are untouched.
    assert result.body == StubProvider.happy_sse()
    assert %DateTime{} = result.first_byte_at
    assert result.relayed
  end

  test "passthrough still collects timings when raw capture is on", %{gateway_config: config} do
    set_raw_capture(config, true)
    base_url = StubProvider.start()
    conn = Plug.Test.conn(:post, "/v1/messages", "")

    assert {:ok, _conn, %Result{} = result} =
             Egress.Passthrough.execute(passthrough_request(base_url, stream_body()), conn)

    assert [[0, _ms] | _rest] = result.chunk_timings
    offsets = Enum.map(result.chunk_timings, fn [offset, _ms] -> offset end)
    assert offsets == Enum.sort(offsets)
  end

  ## Translation

  defp translated_request(base_url, stream?) do
    parsed = %{
      "model" => "llama-3.1-8b",
      "max_tokens" => 32,
      "messages" => [%{"role" => "user", "content" => "Say hello"}],
      "stream" => stream?
    }

    %Egress.Request{
      method: "POST",
      url: base_url <> "/v1/chat/completions",
      headers: [],
      body: Jason.encode!(parsed),
      backend: %Backend{
        id: "stub-openai",
        dialect: :openai_chat,
        base_url: base_url,
        auth: :none,
        models: ["llama-3.1-8b", "claude-haiku-4-5"]
      },
      parsed_body: parsed,
      ingress_dialect: :anthropic,
      target_model: "llama-3.1-8b",
      stream: stream?,
      receive_timeout: 15_000
    }
  end

  test "translated stream skips timing collection when raw capture is off", %{
    gateway_config: config
  } do
    set_raw_capture(config, false)
    base_url = OpenAIStubProvider.start()
    conn = Plug.Test.conn(:post, "/v1/messages", "")

    assert {:ok, out_conn, %Result{} = result} =
             Egress.ReqLLM.execute(translated_request(base_url, true), conn)

    assert result.chunk_timings == []
    # The relay and settlement copy are untouched.
    assert out_conn.state == :chunked
    assert result.body == out_conn.resp_body
    assert result.body =~ "message_stop"
    assert %DateTime{} = result.first_byte_at
  end

  test "translated stream still collects timings when raw capture is on", %{
    gateway_config: config
  } do
    set_raw_capture(config, true)
    base_url = OpenAIStubProvider.start()
    conn = Plug.Test.conn(:post, "/v1/messages", "")

    assert {:ok, _conn, %Result{} = result} =
             Egress.ReqLLM.execute(translated_request(base_url, true), conn)

    assert [[0, _ms] | _rest] = result.chunk_timings
  end

  test "translated non-stream response carries no timing entry when raw capture is off", %{
    gateway_config: config
  } do
    set_raw_capture(config, false)
    base_url = OpenAIStubProvider.start()
    conn = Plug.Test.conn(:post, "/v1/messages", "")

    assert {:ok, _conn, %Result{} = result} =
             Egress.ReqLLM.execute(translated_request(base_url, false), conn)

    assert result.chunk_timings == []
    assert result.http_status == 200
  end

  test "translated non-stream response keeps its single timing entry when raw capture is on",
       %{gateway_config: config} do
    set_raw_capture(config, true)
    base_url = OpenAIStubProvider.start()
    conn = Plug.Test.conn(:post, "/v1/messages", "")

    assert {:ok, _conn, %Result{} = result} =
             Egress.ReqLLM.execute(translated_request(base_url, false), conn)

    assert [[0, _ms]] = result.chunk_timings
  end
end
