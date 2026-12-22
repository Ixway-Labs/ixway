defmodule Ixway.Gateway.InternalAuthPeerTest do
  @moduledoc """
  Which peers may present the per-boot assertion. A release binds `::`, so a
  same-node IPv4 call arrives as `::ffff:127.0.0.1`; that has to read as
  loopback, and a mapped non-loopback peer (a Docker bridge, a LAN host) must
  not. Async false: the role key lives in the node's shared key table.
  """

  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Gateway.{InternalAuth, Keys}

  setup do
    name = "internal-auth-peer-#{System.unique_integer([:positive])}"
    {:ok, key, _token} = Keys.create_key(%{name: name, role: "extraction"})
    on_exit(fn -> Keys.revoke_key(key.name) end)
    :ok
  end

  defp authenticate_from(remote_ip) do
    conn(:post, "/v1/messages")
    |> Map.put(:remote_ip, remote_ip)
    |> then(fn conn ->
      Enum.reduce(InternalAuth.headers("extraction"), conn, fn {name, value}, conn ->
        put_req_header(conn, name, value)
      end)
    end)
    |> InternalAuth.authenticate()
  end

  test "loopback peers are accepted, including IPv4 loopback on a dual-stack listener" do
    for remote_ip <- [
          {127, 0, 0, 1},
          {0, 0, 0, 0, 0, 0, 0, 1},
          # ::ffff:127.0.0.1 and ::ffff:127.1.2.3
          {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 0x0001},
          {0, 0, 0, 0, 0, 0xFFFF, 0x7F01, 0x0203}
        ] do
      assert {:ok, %{role: "extraction"}} = authenticate_from(remote_ip), inspect(remote_ip)
    end
  end

  test "non-loopback peers are refused, mapped or not" do
    for remote_ip <- [
          {172, 19, 0, 1},
          # ::ffff:172.19.0.1 — a Docker bridge gateway on a dual-stack listener
          {0, 0, 0, 0, 0, 0xFFFF, 0xAC13, 0x0001},
          # ::ffff:10.0.0.1
          {0, 0, 0, 0, 0, 0xFFFF, 0x0A00, 0x0001},
          {0, 0, 0, 0, 0, 0, 0, 2}
        ] do
      assert :error = authenticate_from(remote_ip), inspect(remote_ip)
    end
  end
end
