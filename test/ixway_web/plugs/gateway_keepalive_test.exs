defmodule IxwayWeb.Plugs.GatewayKeepaliveTest do
  @moduledoc """
  A refusal answered after the body was read must answer on the connection
  that read it.

  `Plug.Conn.read_body/2` advances the adapter: the returned conn knows the
  body is consumed, the conn it was called on still says `content-length`
  bytes are unread. Bandit sends whichever conn the plug responds with, and
  then — on an HTTP/1.1 keep-alive socket — drains what *that* conn says is
  still unread before parsing the next request. A refusal sent on the
  pre-read conn therefore drains a body that is already gone: it eats the
  next request's bytes off the same socket, waits fifteen seconds for the
  rest, and closes. Behind a proxy that reuses origin connections the
  innocent next request surfaces as a bare 502, or — when the drain consumed
  only part of it — as Bandit's bodiless 414, 408 or 400 for the leftover
  JSON parsed as a request line.

  `Plug.Test` cannot see any of this — its adapter has no socket — so these
  tests drive the Phoenix HTTP adapters over real loopback connections and
  send a second request on the same socket after the refusal.
  """

  use Ixway.DataCase,
    async: false,
    parameterize: [%{server: :bandit}, %{server: :roadrunner}]

  alias Ixway.Bench.StubProvider
  alias Ixway.Gateway.{Keys, RateLimit, Registry}
  alias Ixway.Observe
  alias IxwayWeb.Endpoint

  @model "claude-keepalive-test"

  setup %{server: server} do
    on_exit(fn -> Observe.sync() end)

    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "stub",
          dialect: :anthropic,
          engine: :cloud,
          base_url: StubProvider.start(),
          auth: :none,
          models: [@model],
          priority: 10
        }
      ],
      aliases: [],
      baseline: nil,
      raw_capture: false
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    port = start_listener(server)
    {:ok, socket} = connect(port)
    on_exit(fn -> :gen_tcp.close(socket) end)

    %{port: port, socket: socket}
  end

  defp start_listener(:bandit) do
    [spec] = Bandit.PhoenixAdapter.child_specs(Endpoint, listener_options())
    pid = start_supervised!(spec)
    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    port
  end

  defp start_listener(:roadrunner) do
    [spec] = Roadrunner.PhoenixAdapter.child_specs(Endpoint, listener_options())
    start_supervised!(spec)
    {:ok, {_ip, port}} = Roadrunner.PhoenixAdapter.server_info(Endpoint, :http)
    port
  end

  defp listener_options, do: [otp_app: :ixway, http: [ip: {127, 0, 0, 1}, port: 0]]

  defp mint!(attrs) do
    {:ok, _key, token} =
      Keys.create_key(
        Map.put_new(attrs, :name, "keepalive-#{System.unique_integer([:positive])}")
      )

    Keys.warm_cache()
    token
  end

  # Twelve kilobytes of body: comfortably past Bandit's 10,000-byte request
  # line limit, so a stale drain that leaves part of the *next* request on
  # the socket produces a 414 rather than a 408 after a minute.
  defp body(fields) do
    Jason.encode!(
      Map.merge(
        %{
          "max_tokens" => 16,
          "stream" => false,
          "messages" => [%{"role" => "user", "content" => String.duplicate("x", 12_000)}]
        },
        fields
      )
    )
  end

  defp post(socket, token, path, body) do
    :ok =
      :gen_tcp.send(
        socket,
        "POST #{path} HTTP/1.1\r\nhost: localhost\r\ncontent-type: application/json\r\n" <>
          "x-ixway-key: #{token}\r\ncontent-length: #{byte_size(body)}\r\n\r\n" <> body
      )
  end

  defp get_models(socket, token) do
    :ok =
      :gen_tcp.send(
        socket,
        "GET /v1/models HTTP/1.1\r\nhost: localhost\r\nx-ixway-key: #{token}\r\n" <>
          "connection: close\r\n\r\n"
      )
  end

  test "a body-level refusal keeps the connection usable for the next request", %{
    socket: socket
  } do
    token = mint!(%{})

    # No `model`: refused with 400 only after the whole body was read.
    post(socket, token, "/v1/messages", body(%{}))
    {400, headers, refusal, <<>>} = recv_response(socket)
    assert Jason.decode!(refusal)["error"]["message"] =~ "missing model field"
    refute headers["connection"] == "close"

    # The next request on the same socket must be answered, not eaten by a
    # drain of a body that was already consumed.
    get_models(socket, token)
    {200, _headers, models, _rest} = recv_response(socket)
    assert Jason.decode!(models)["object"] == "list"
  end

  test "an oversized body is refused as 413 and keeps the connection usable", %{
    socket: socket
  } do
    token = mint!(%{})
    gateway = Application.get_env(:ixway, Ixway.Gateway)
    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(gateway, :max_body_bytes, 8_000))

    # Twelve kilobytes against an eight-kilobyte cap. Anthropic answers its own
    # oversized requests 413 `request_too_large`; a 400 reads to a client as a
    # malformed request it should not retry or shrink.
    post(socket, token, "/v1/messages", body(%{"model" => @model}))
    {413, _headers, refusal, <<>>} = recv_response(socket)
    assert %{"type" => "request_too_large"} = Jason.decode!(refusal)["error"]

    get_models(socket, token)
    {200, _headers, models, _rest} = recv_response(socket)
    assert Jason.decode!(models)["object"] == "list"
  end

  test "a per-key rate refusal keeps the connection usable for the next request", %{
    server: server,
    port: port,
    socket: socket
  } do
    token = mint!(%{rpm_limit: 1})

    # The first request is proxied; the second is the minute's 429 — the
    # refusal one benchmark run answered 286 times, each on a stale conn.
    post(socket, token, "/v1/messages", body(%{"model" => @model}))
    {200, headers, _relayed, <<>>} = recv_response(socket)
    socket = next_socket(server, socket, port, headers)

    post(socket, token, "/v1/messages", body(%{"model" => @model}))
    {429, headers, refusal, <<>>} = recv_response(socket)
    assert Jason.decode!(refusal)["error"]["type"] == "rate_limit_error"
    assert Map.has_key?(headers, "retry-after")
    refute headers["connection"] == "close"

    get_models(socket, token)
    {200, _headers, models, _rest} = recv_response(socket)
    assert Jason.decode!(models)["object"] == "list"
  end

  test "a streamed response preserves the upstream SSE and follows the adapter's reuse policy", %{
    server: server,
    port: port,
    socket: socket
  } do
    token = mint!(%{})
    post(socket, token, "/v1/messages", body(%{"model" => @model, "stream" => true}))

    {200, %{"content-type" => "text/event-stream" <> _} = headers, response, <<>>} =
      recv_response(socket)

    assert response == StubProvider.happy_sse()
    socket = next_socket(server, socket, port, headers)

    get_models(socket, token)
    {200, _headers, models, _rest} = recv_response(socket)
    assert Jason.decode!(models)["object"] == "list"
  end

  test "an exhausted key receives 429 before transmitting its request body", %{socket: socket} do
    token = mint!(%{rpm_limit: 1})
    {:ok, key} = Keys.authenticate(token)
    RateLimit.apply_delta(:rpm, key.id, RateLimit.window_key(DateTime.utc_now()), 1)

    :ok =
      :gen_tcp.send(socket, [
        "POST /v1/messages HTTP/1.1\r\nHost: localhost\r\nx-api-key: ",
        token,
        "\r\nContent-Type: application/json\r\nContent-Length: 1000000\r\n\r\n"
      ])

    {429, headers, refusal, <<>>} = recv_response(socket)
    assert Map.has_key?(headers, "retry-after")
    assert Jason.decode!(refusal)["error"]["type"] == "rate_limit_error"
  end

  @recv_deadline_ms 2_000

  defp next_socket(:bandit, socket, _port, headers) do
    refute headers["connection"] == "close"
    socket
  end

  # Roadrunner 0.18 closes HTTP/1.1 connections after chunked responses.
  defp next_socket(:roadrunner, socket, port, headers) do
    assert headers["connection"] == "close"
    assert {:error, :closed} = :gen_tcp.recv(socket, 0, @recv_deadline_ms)
    {:ok, next} = connect(port)
    on_exit(fn -> :gen_tcp.close(next) end)
    next
  end

  defp connect(port),
    do:
      :gen_tcp.connect(
        {127, 0, 0, 1},
        port,
        [:binary, active: false, packet: :raw, nodelay: true],
        1_000
      )

  # A stale drain holds the socket for Bandit's fifteen-second body read
  # timeout before closing it; two seconds is enough to tell "answered" from
  # "eaten" without waiting that out.
  @recv_deadline_ms 2_000

  defp recv_response(socket) do
    deadline = System.monotonic_time(:millisecond) + @recv_deadline_ms
    {head, buffered} = recv_headers(socket, <<>>, deadline)
    [status_line | lines] = String.split(head, "\r\n")
    ["HTTP/1.1", status | _] = String.split(status_line, " ")

    headers =
      Map.new(lines, fn line ->
        [key, value] = String.split(line, ":", parts: 2)
        {String.downcase(key), String.trim(value)}
      end)

    {body, remainder} =
      case headers do
        %{"content-length" => length} ->
          length = String.to_integer(length)
          bytes = recv_bytes(socket, buffered, length, deadline)
          <<body::binary-size(^length), remainder::binary>> = bytes
          {body, remainder}

        # A relayed upstream response is re-framed as chunked.
        %{"transfer-encoding" => "chunked"} ->
          recv_chunked(socket, buffered, [], deadline)
      end

    {String.to_integer(status), headers, body, remainder}
  end

  defp recv_chunked(socket, buffer, acc, deadline) do
    case :binary.split(buffer, "\r\n") do
      [size_line, rest] ->
        size = String.to_integer(size_line, 16)
        bytes = recv_bytes(socket, rest, size + 2, deadline)
        <<chunk::binary-size(^size), "\r\n", remainder::binary>> = bytes

        if size == 0,
          do: {IO.iodata_to_binary(Enum.reverse(acc)), remainder},
          else: recv_chunked(socket, remainder, [chunk | acc], deadline)

      [_] ->
        assert {:ok, bytes} = :gen_tcp.recv(socket, 0, remaining(deadline))
        recv_chunked(socket, buffer <> bytes, acc, deadline)
    end
  end

  defp recv_headers(socket, buffer, deadline) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        {head, rest}

      [_] ->
        assert byte_size(buffer) < 16_384

        assert {:ok, bytes} = :gen_tcp.recv(socket, 0, remaining(deadline)),
               "no response within #{@recv_deadline_ms}ms — the request was eaten"

        recv_headers(socket, buffer <> bytes, deadline)
    end
  end

  defp recv_bytes(_socket, buffer, length, _deadline) when byte_size(buffer) >= length,
    do: buffer

  defp recv_bytes(socket, buffer, length, deadline) do
    assert {:ok, bytes} = :gen_tcp.recv(socket, 0, remaining(deadline))
    recv_bytes(socket, buffer <> bytes, length, deadline)
  end

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 1)
end
