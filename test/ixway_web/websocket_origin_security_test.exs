defmodule IxwayWeb.WebsocketOriginSecurityTest do
  use IxwayWeb.ConnCase, async: true
  import ExUnit.CaptureLog

  alias Phoenix.Socket.Transport

  test "LiveView websocket endpoint rejects foreign browser origins before connecting", ctx do
    capture_log(fn ->
      for origin <- ["https://attacker.invalid", "http://localhost.attacker.invalid", "null"] do
        response =
          ctx.conn
          |> put_req_header("origin", origin)
          |> get("/live/websocket?vsn=2.0.0")

        assert response.status == 403, origin
        assert response.halted
        assert response.resp_body == ""
      end
    end)
  end

  test "origin guard retains same-host and nonbrowser positive controls", ctx do
    refute @endpoint.config(:check_origin) == false
    host = @endpoint.config(:url) |> Keyword.fetch!(:host)

    same_host =
      ctx.conn
      |> put_req_header("origin", "https://#{host}")
      |> Transport.check_origin(Phoenix.LiveView.Socket, @endpoint, [])

    refute same_host.halted
    assert same_host.status == nil

    nonbrowser = Transport.check_origin(ctx.conn, Phoenix.LiveView.Socket, @endpoint, [])
    refute nonbrowser.halted
    assert nonbrowser.status == nil
  end
end
