defmodule IxwayWeb.Plugs.SensitiveBoundaryPartialUpload do
  @behaviour Plug
  import Plug.Conn

  alias IxwayWeb.Plugs.SensitiveErrorBoundary

  def init(opts), do: opts

  def call(conn, opts) do
    owner = Keyword.fetch!(opts, :owner)
    ref = Keyword.fetch!(opts, :ref)

    if conn.request_path == "/v1/messages" do
      SensitiveErrorBoundary.protect(conn, :gateway, fn ->
        send(owner, {ref, :headers_ready})

        {:more, "abc", advanced} =
          read_body(conn, length: 3, read_length: 3, read_timeout: 1_000)

        send(owner, {ref, :first_chunk_consumed})

        # The peer deliberately withholds its seven remaining bytes. The
        # genuine Bandit read timeout carries the last successful read's
        # connection back to the outer sanitized boundary.
        {:ok, _rest, complete} = read_remaining(advanced)

        send_resp(complete, 200, "unexpected body completion")
      end)
    else
      send(owner, {ref, :next_request_reached})
      send_resp(conn, 200, "healthy")
    end
  end

  defp read_remaining(conn) do
    SensitiveErrorBoundary.with_conn(conn, fn ->
      read_body(conn, length: 7, read_length: 7, read_timeout: 100)
    end)
  end
end

defmodule IxwayWeb.Plugs.SensitiveErrorBoundaryRecoveryTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog
  import Plug.Conn
  import Plug.Test
  alias IxwayWeb.Plugs.SensitiveErrorBoundary

  @sentinel "ixk_test_boundary_sentinel_e82a4"
  @vendor_error ~s({"error":{"message":"internal gateway error","type":"api_error"},"type":"error"})

  for protocol <- [:"HTTP/1.0", :"HTTP/1.1", :"HTTP/2"] do
    test "#{protocol} fallback preserves the envelope and correct connection header" do
      protocol = unquote(protocol)
      expected_connection = unquote(if protocol == :"HTTP/2", do: [], else: ["close"])

      request =
        conn(:post, "/v1/messages")
        |> put_http_protocol(protocol)
        |> put_req_header("x-ixway-key", @sentinel)
        |> put_resp_header("set-cookie", @sentinel)

      {response, log} =
        with_log(fn ->
          SensitiveErrorBoundary.protect(request, :gateway, fn ->
            raise "unexpected #{@sentinel}"
          end)
        end)

      assert response.status == 500
      assert response.resp_body == @vendor_error
      assert get_resp_header(response, "connection") == expected_connection
      assert get_resp_header(response, "set-cookie") == []
      refute response.resp_body <> inspect(response.resp_headers) <> log =~ @sentinel
    end
  end

  test "an already-started response retains its status and bytes" do
    request = conn(:post, "/v1/messages")

    {_response, log} =
      with_log(fn ->
        SensitiveErrorBoundary.protect(request, :gateway, fn ->
          streamed = send_chunked(request, 200)
          {:ok, streamed} = chunk(streamed, "alpha")
          send(self(), {:streamed_before_failure, streamed})
          raise "unexpected #{@sentinel}"
        end)
      end)

    assert_receive {:streamed_before_failure, streamed}
    assert streamed.status == 200
    assert streamed.resp_body == "alpha"
    assert get_resp_header(streamed, "connection") == []
    refute streamed.resp_body <> log =~ @sentinel
    # Plug's Test adapter retains chunk bytes on the advanced conn rather
    # than publishing a sent_resp tuple; any fallback send would publish one.
    assert_raise RuntimeError, ~r/no sent response available/, fn -> sent_resp(request) end
  end

  test "an already-sent response is never replaced or appended" do
    request = conn(:post, "/v1/messages")

    {_response, log} =
      with_log(fn ->
        SensitiveErrorBoundary.protect(request, :gateway, fn ->
          send_resp(request, 200, "alpha")
          raise "unexpected #{@sentinel}"
        end)
      end)

    {200, headers, "alpha"} = sent_resp(request)
    assert List.keyfind(headers, "connection", 0) == nil
    refute log =~ @sentinel
  end

  test "partial-upload timeout cannot drain a legal next request through stale state" do
    ref = make_ref()

    pid =
      start_supervised!(
        {Bandit,
         plug: {IxwayWeb.Plugs.SensitiveBoundaryPartialUpload, owner: self(), ref: ref},
         scheme: :http,
         ip: :loopback,
         port: 0},
        id: make_ref()
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    {:ok, socket} = connect(port)
    on_exit(fn -> :gen_tcp.close(socket) end)

    capture_log(fn ->
      :ok =
        :gen_tcp.send(
          socket,
          "POST /v1/messages HTTP/1.1\r\nhost: localhost\r\ncontent-length: 10\r\n\r\nabc"
        )

      # Supply the first chunk with the headers: scheduling the test process
      # between them must not consume the server's first-read timeout. Only the
      # intentionally withheld seven bytes exercise the 100ms timeout below.
      assert_receive {^ref, :headers_ready}, 5_000
      assert_receive {^ref, :first_chunk_consumed}, 5_000

      {500, headers, body, remainder} = recv_response(socket)
      assert body == @vendor_error
      assert remainder == <<>>
      assert headers["connection"] == "close"

      # Complete the original body's framing before pipelining a new request.
      # Replacing an incomplete body with GET would be a malformed test client.
      assert :gen_tcp.send(socket, "defghij" <> get_request()) in [:ok, {:error, :closed}]
      assert :gen_tcp.recv(socket, 0, 1_000) == {:error, :closed}
      refute_receive {^ref, :next_request_reached}, 50

      {:ok, fresh} = connect(port)

      try do
        :ok = :gen_tcp.send(fresh, get_request())
        {200, _headers, "healthy", _rest} = recv_response(fresh)
        assert_receive {^ref, :next_request_reached}, 1_000
      after
        :gen_tcp.close(fresh)
      end
    end)
  end

  defp connect(port),
    do:
      :gen_tcp.connect(
        {127, 0, 0, 1},
        port,
        [:binary, active: false, packet: :raw, nodelay: true],
        1_000
      )

  defp get_request, do: "GET /next HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\n\r\n"

  defp recv_response(socket) do
    deadline = System.monotonic_time(:millisecond) + 1_000
    {head, buffered} = recv_headers(socket, <<>>, deadline)
    [status_line | lines] = String.split(head, "\r\n")
    ["HTTP/1.1", status | _] = String.split(status_line, " ")

    headers =
      Map.new(lines, fn line ->
        [key, value] = String.split(line, ":", parts: 2)
        {String.downcase(key), String.trim(value)}
      end)

    length = String.to_integer(Map.fetch!(headers, "content-length"))
    bytes = recv_bytes(socket, buffered, length, deadline)
    <<body::binary-size(^length), remainder::binary>> = bytes
    {String.to_integer(status), headers, body, remainder}
  end

  defp recv_headers(socket, buffer, deadline) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        {head, rest}

      [_] ->
        assert byte_size(buffer) < 16_384
        {:ok, bytes} = :gen_tcp.recv(socket, 0, remaining(deadline))
        recv_headers(socket, buffer <> bytes, deadline)
    end
  end

  defp recv_bytes(_socket, buffer, length, _deadline) when byte_size(buffer) >= length,
    do: buffer

  defp recv_bytes(socket, buffer, length, deadline) do
    {:ok, bytes} = :gen_tcp.recv(socket, 0, remaining(deadline))
    recv_bytes(socket, buffer <> bytes, length, deadline)
  end

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 1)
end
