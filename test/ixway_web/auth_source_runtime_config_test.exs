defmodule IxwayWeb.AuthSourceRuntimeConfigTest do
  use ExUnit.Case, async: false

  alias IxwayWeb.AuthSource

  @runtime Path.expand("../../config/runtime.exs", __DIR__)

  setup do
    previous_env = System.get_env() |> Map.filter(fn {key, _} -> runtime_variable?(key) end)
    previous_proxies = Application.fetch_env(:ixway, :auth_trusted_proxies)

    clear_runtime_environment()
    System.put_env("PORT", "4000")

    on_exit(fn ->
      clear_runtime_environment()
      System.put_env(previous_env)

      case previous_proxies do
        {:ok, value} -> Application.put_env(:ixway, :auth_trusted_proxies, value)
        :error -> Application.delete_env(:ixway, :auth_trusted_proxies)
      end
    end)

    :ok
  end

  test "absent and empty deployment configuration trust no proxies" do
    assert networks(nil) == []
    assert networks("") == []
  end

  test "literal hosts and explicit CIDRs retain their address family and prefix" do
    assert networks(" 10.29.9.1 , 10.29.10.0/24 , 2001:db8::1 , 2001:db8:1::/64 ") == [
             {{10, 29, 9, 1}, 32},
             {{10, 29, 10, 0}, 24},
             {{0x2001, 0xDB8, 0, 0, 0, 0, 0, 1}, 128},
             {{0x2001, 0xDB8, 1, 0, 0, 0, 0, 0}, 64}
           ]

    assert networks("10.29.9.1/1,2001:db8::1/1") == [
             {{10, 29, 9, 1}, 1},
             {{0x2001, 0xDB8, 0, 0, 0, 0, 0, 1}, 1}
           ]
  end

  test "IPv4-mapped literals and CIDRs become canonical IPv4 networks" do
    assert networks("::ffff:10.29.9.1,::ffff:a1d:900/120,::ffff:10.29.9.1/97") == [
             {{10, 29, 9, 1}, 32},
             {{10, 29, 9, 0}, 24},
             {{10, 29, 9, 1}, 1}
           ]
  end

  test "zero, negative and out-of-range prefixes refuse configuration" do
    for value <- [
          "0.0.0.0/0",
          "::/0",
          "10.29.9.1/-1",
          "2001:db8::1/-1",
          "10.29.9.1/33",
          "2001:db8::1/129",
          "::ffff:10.29.9.1/129"
        ] do
      assert_raise RuntimeError, ~r/^IXWAY_AUTH_TRUSTED_PROXIES requires/, fn ->
        networks(value)
      end
    end
  end

  test "mapped CIDRs cannot widen trust into IPv6 or a zero-prefix IPv4 network" do
    for prefix <- [1, 64, 95, 96] do
      assert_raise RuntimeError,
                   ~r/^IXWAY_AUTH_TRUSTED_PROXIES IPv4-mapped networks require prefixes 97 through 128/,
                   fn -> networks("::ffff:10.29.9.1/#{prefix}") end
    end
  end

  test "malformed IPs, prefixes and list entries refuse configuration" do
    for value <- [
          " ",
          ",10.29.9.1",
          "10.29.9.1,",
          "10.29.9.1,,10.29.9.2",
          "localhost",
          "10.29.9",
          "10.29.9.256",
          "10.29.9.1:4000",
          "[2001:db8::1]",
          "fe80::1%en0",
          "10.29.9.1/",
          "10.29.9.1/prefix",
          "10.29.9.1/24junk",
          "10.29.9.1/24/32",
          "2001:db8::1/64junk"
        ] do
      assert_raise RuntimeError, ~r/^IXWAY_AUTH_TRUSTED_PROXIES requires/, fn ->
        networks(value)
      end
    end
  end

  test "the deployment network list accepts 64 entries and refuses the 65th" do
    entries = for index <- 1..64, do: "10.29.9.#{index}"
    assert length(networks(Enum.join(entries, ","))) == 64

    assert_raise RuntimeError,
                 "IXWAY_AUTH_TRUSTED_PROXIES supports at most 64 proxy networks",
                 fn -> networks(Enum.join(entries ++ ["10.29.9.65"], ",")) end
  end

  test "the evaluated IPv4, IPv6 and mapped CIDRs constrain actual forwarding trust" do
    for {spec, trusted, outside} <- [
          {"10.29.9.0/24", {10, 29, 9, 255}, {10, 29, 10, 0}},
          {"2001:db8:1::/64", {0x2001, 0xDB8, 1, 0, 0, 0, 0, 255},
           {0x2001, 0xDB8, 2, 0, 0, 0, 0, 0}},
          {"::ffff:10.29.9.0/120", {0, 0, 0, 0, 0, 65_535, 0x0A1D, 0x09FF}, {10, 29, 10, 0}}
        ] do
      Application.put_env(:ixway, :auth_trusted_proxies, networks(spec))

      conn =
        Plug.Test.conn(:get, "/")
        |> Map.put(:remote_ip, trusted)
        |> Plug.Conn.put_req_header("x-forwarded-for", "192.0.2.99, 198.51.100.7")

      assert AuthSource.from_conn(conn) == {198, 51, 100, 7}
      assert AuthSource.call(conn, []).remote_ip == trusted
      assert AuthSource.from_conn(%{conn | remote_ip: outside}) == outside
    end
  end

  defp networks(value) do
    if is_nil(value),
      do: System.delete_env("IXWAY_AUTH_TRUSTED_PROXIES"),
      else: System.put_env("IXWAY_AUTH_TRUSTED_PROXIES", value)

    # The parser is unconditional. A distinct environment runs that exact code
    # without test boot's environment scrub or development key-file writes.
    # Config.Reader returns configuration; it installs nothing or starts servers.
    @runtime
    |> Config.Reader.read!(env: :qualify, target: :host)
    |> Keyword.fetch!(:ixway)
    |> Keyword.fetch!(:auth_trusted_proxies)
  end

  defp clear_runtime_environment do
    System.get_env()
    |> Map.keys()
    |> Enum.filter(&runtime_variable?/1)
    |> Enum.each(&System.delete_env/1)
  end

  defp runtime_variable?(key),
    do: String.starts_with?(key, "IXWAY_") or key in ["PORT", "PHX_SERVER"]
end
