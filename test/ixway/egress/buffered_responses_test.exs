defmodule Ixway.Egress.BufferedResponsesTest do
  use ExUnit.Case, async: false

  alias Ixway.CodexStubProvider
  alias Ixway.Egress.{BufferedResponses, Pump, Request}

  test "overflow refuses the attempt without delivering a partial response" do
    original = Application.get_env(:ixway, Ixway.Gateway)
    on_exit(fn -> Application.put_env(:ixway, Ixway.Gateway, original) end)

    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.put(original, :max_settlement_copy_bytes, 64)
    )

    url = CodexStubProvider.start(always: "custom-stream")

    request = %Request{
      method: "POST",
      backend: nil,
      url: url <> "/codex/responses",
      headers: [],
      body: "{}",
      receive_timeout: 5000
    }

    conn = Plug.Test.conn(:post, "/v1/responses", "")
    assert {:error, ^conn, :response_too_large} = BufferedResponses.execute(request, conn)
  end

  test "empty terminals assemble complete native items by output index" do
    output = [
      %{"type" => "reasoning", "encrypted_content" => "opaque", "summary" => []},
      %{"type" => "custom_tool_call", "name" => "exec", "call_id" => "call", "input" => "text(1)"}
    ]

    chunks =
      for index <- [1, 0],
          do: %{
            "type" => "response.output_item.done",
            "output_index" => index,
            "item" => Enum.at(output, index)
          }

    events =
      chunks ++
        [
          %{
            "type" => "response.completed",
            "response" => %{"status" => "completed", "output" => []}
          }
        ]

    raw = Enum.map_join(events, &"data: #{Jason.encode!(&1)}\n\n")
    plug = fn conn, _opts -> Plug.Conn.send_resp(conn, 200, raw) end
    server = start_supervised!({Bandit, plug: plug, port: 0, ip: {127, 0, 0, 1}})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    request = %Request{
      method: "POST",
      backend: nil,
      url: "http://127.0.0.1:#{port}/v1/responses",
      headers: [],
      body: "{}",
      receive_timeout: 5000
    }

    assert {:ok, conn, _} =
             BufferedResponses.execute(request, Plug.Test.conn(:post, "/v1/responses", ""))

    assert Jason.decode!(conn.resp_body)["output"] == output
  end

  test "HTTP errors are returned unrelayed, and a cut stream cannot become empty success" do
    for {scenario, expected} <- [{"429", :upstream_error}, {"interrupted-stream", :error}] do
      url = CodexStubProvider.start(always: scenario)

      request = %Request{
        method: "POST",
        backend: nil,
        url: url <> "/codex/responses",
        headers: [],
        body: "{}",
        receive_timeout: 5000
      }

      conn = Plug.Test.conn(:post, "/v1/responses", "")
      assert {^expected, ^conn, result} = BufferedResponses.execute(request, conn)

      if expected == :upstream_error do
        assert result.http_status == 429
        refute result.relayed
      else
        assert result == :incomplete_response
      end
    end
  end

  test "a drain abandons the native read before replying" do
    url = CodexStubProvider.start(always: "happy-stream")

    request = %Request{
      method: "POST",
      backend: nil,
      url: url <> "/codex/responses",
      headers: [],
      body: "{}",
      receive_timeout: 5000
    }

    conn = Plug.Test.conn(:post, "/v1/responses", "")
    Pump.cut(self(), :drain)
    assert {:error, ^conn, :gateway_draining} = BufferedResponses.execute(request, conn)
  end
end
