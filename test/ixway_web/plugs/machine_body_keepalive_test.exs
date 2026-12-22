defmodule IxwayWeb.Plugs.MachineBodyKeepalivePlug do
  @moduledoc false
  @behaviour Plug
  import Plug.Conn
  alias IxwayWeb.Plugs.{SystemOne, TelemetryIngest}

  def init(opts), do: opts

  def call(%{request_path: "/next"} = conn, _opts), do: send_resp(conn, 200, "healthy")
  def call(%{request_path: "/v1/traces"} = conn, _opts), do: TelemetryIngest.call(conn, [])
  def call(conn, _opts), do: SystemOne.call(conn, [])
end

defmodule IxwayWeb.Plugs.MachineBodyKeepaliveTest do
  @moduledoc """
  Machine body readers must reply on the adapter state their body read returned.
  Real Bandit HTTP/1 sockets catch stale connections that Plug.Test cannot:
  accepted telemetry and post-read refusals must preserve a legal next request.
  """
  use Ixway.DataCase, async: false

  alias Ixway.Execution
  alias Ixway.Execution.{Ingest, Project}
  alias Ixway.Gateway.Keys

  setup do
    project = Repo.get!(Project, Project.default_id())

    {:ok, _credential, telemetry_token} =
      Execution.create_credential(project.id, %{
        name: "wire-#{System.unique_integer([:positive])}"
      })

    {:ok, _key, gateway_token} =
      Keys.create_key(%{name: "body-wire-#{System.unique_integer([:positive])}"})

    Keys.warm_cache()
    Repo.update_all(from(p in Project, where: p.id == ^project.id), set: [max_batch_bytes: 512])
    on_exit(fn -> Ingest.sync() end)

    listener =
      start_supervised!(
        {Bandit,
         plug: IxwayWeb.Plugs.MachineBodyKeepalivePlug, scheme: :http, ip: :loopback, port: 0},
        id: make_ref()
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(listener)

    {:ok, socket} =
      :gen_tcp.connect(
        {127, 0, 0, 1},
        port,
        [:binary, active: false, packet: :http_bin, nodelay: true],
        1_000
      )

    on_exit(fn -> :gen_tcp.close(socket) end)
    %{socket: socket, telemetry_token: telemetry_token, gateway_token: gateway_token}
  end

  for {name, body, encoding, status} <- [
        {"accepted telemetry", ~s({"resourceSpans":[]}), nil, 200},
        {"malformed telemetry", "not JSON", nil, 400},
        {"invalid telemetry compression", "not gzip", "gzip", 400},
        {"oversized telemetry", String.duplicate("x", 513), nil, 413}
      ] do
    test "#{name} leaves the next request intact", %{socket: socket, telemetry_token: token} do
      headers = if unquote(encoding), do: "content-encoding: #{unquote(encoding)}\r\n", else: ""
      post(socket, "/v1/traces", "x-ixway-telemetry-key", token, unquote(body), headers)
      assert {unquote(status), response_headers, response_body} = response(socket)
      refute response_headers["connection"] == "close"
      refute response_body =~ token
      if unquote(status) == 200, do: assert(Jason.decode!(response_body) == %{})
      assert_healthy_next(socket)
    end
  end

  for {name, body, status, type} <- [
        {"malformed System One JSON", "[]", 400, "malformed_request"},
        {"forbidden System One profile",
         ~s({"model":"no-such-wire-profile","state":"s","questions":{}}), 403,
         "profile_forbidden"}
      ] do
    test "#{name} leaves the next request intact", %{socket: socket, gateway_token: token} do
      post(socket, "/v1/systemone", "x-ixway-key", token, unquote(body), "")
      assert {unquote(status), headers, body} = response(socket)
      refute headers["connection"] == "close"
      assert Jason.decode!(body)["error"]["type"] == unquote(type)
      refute body =~ token
      assert_healthy_next(socket)
    end
  end

  defp post(socket, path, credential_header, token, body, extra_headers) do
    :ok =
      :gen_tcp.send(socket, [
        "POST ",
        path,
        " HTTP/1.1\r\nhost: localhost\r\ncontent-type: application/json\r\n",
        credential_header,
        ": ",
        token,
        "\r\n",
        extra_headers,
        "content-length: ",
        Integer.to_string(byte_size(body)),
        "\r\n\r\n",
        body
      ])
  end

  defp assert_healthy_next(socket) do
    :ok =
      :gen_tcp.send(socket, "GET /next HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\n\r\n")

    assert {200, _headers, "healthy"} = response(socket)
  end

  defp response(socket) do
    :ok = :inet.setopts(socket, packet: :http_bin)
    assert {:ok, {:http_response, _, status, _}} = :gen_tcp.recv(socket, 0, 2_000)
    headers = headers(socket, %{})
    length = String.to_integer(Map.fetch!(headers, "content-length"))
    :ok = :inet.setopts(socket, packet: :raw)
    body = if length == 0, do: "", else: recv_body(socket, length)
    {status, headers, body}
  end

  defp headers(socket, accumulated) do
    case :gen_tcp.recv(socket, 0, 2_000) do
      {:ok, {:http_header, _, name, _, value}} ->
        headers(socket, Map.put(accumulated, String.downcase(to_string(name)), to_string(value)))

      {:ok, :http_eoh} ->
        accumulated

      other ->
        flunk("Expected HTTP response headers, received #{inspect(other)}")
    end
  end

  defp recv_body(socket, length) do
    assert {:ok, body} = :gen_tcp.recv(socket, length, 2_000)
    body
  end
end
