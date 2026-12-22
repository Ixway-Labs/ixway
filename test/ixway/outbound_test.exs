defmodule Ixway.OutboundTest do
  use ExUnit.Case, async: true

  alias Ixway.Outbound

  defmodule Peer do
    @behaviour Plug

    import Plug.Conn

    @impl true
    def init(opts), do: opts

    @impl true
    def call(%{request_path: "/big"} = conn, _opts),
      do: send_resp(conn, 200, String.duplicate("a", 5_000))

    def call(%{request_path: "/json"} = conn, _opts),
      do: send_resp(conn, 200, ~s({"input_tokens": 7}))

    def call(%{request_path: "/hop"} = conn, opts) do
      send(opts[:notify], :hop)

      conn
      |> put_resp_header("location", "/landed")
      |> send_resp(302, "")
    end

    def call(%{request_path: "/landed"} = conn, opts) do
      send(opts[:notify], :landed)
      send_resp(conn, 200, "landed")
    end
  end

  setup do
    pid =
      start_supervised!(
        {Bandit, plug: {Peer, notify: self()}, scheme: :http, ip: :loopback, port: 0}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(pid)
    %{base: "http://127.0.0.1:#{port}"}
  end

  defp get(options, url), do: options |> Keyword.put(:url, url) |> Req.get()

  test "a body past the cap is not read to the end", %{base: base} do
    assert {:error, :response_too_large} =
             1_000 |> Outbound.options() |> get(base <> "/big") |> Outbound.finish()
  end

  test "a body under the cap decodes as JSON", %{base: base} do
    assert {:ok, %Req.Response{status: 200, body: %{"input_tokens" => 7}}} =
             1_000 |> Outbound.options() |> get(base <> "/json") |> Outbound.finish()
  end

  test "a redirect is returned, not followed", %{base: base} do
    assert {:ok, %Req.Response{status: 302}} =
             1_000 |> Outbound.options() |> get(base <> "/hop") |> Outbound.finish()

    assert_received :hop
    refute_received :landed
  end

  test "status-only clients discard the body and never fail on its size", %{base: base} do
    assert {:ok, %Req.Response{status: 200}} = get(Outbound.status_options(), base <> "/big")
    assert {:ok, %Req.Response{status: 302}} = get(Outbound.status_options(), base <> "/hop")
    refute_received :landed
  end
end
