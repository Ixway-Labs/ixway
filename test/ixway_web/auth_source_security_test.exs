defmodule IxwayWeb.AuthSourceSecurityTest do
  use IxwayWeb.ConnCase, async: false
  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest
  import ExUnit.CaptureLog
  alias IxwayWeb.AuthSource

  @proxy {10, 29, 9, 1}

  setup do
    previous = Application.get_env(:ixway, :auth_trusted_proxies, [])
    Application.put_env(:ixway, :auth_trusted_proxies, [{@proxy, 32}])
    on_exit(fn -> Application.put_env(:ixway, :auth_trusted_proxies, previous) end)
    :ok
  end

  test "trusted proxy clients have independent HTTP authentication budgets" do
    user = user_fixture(%{role: "member"}) |> set_password()

    for _ <- 1..60 do
      denied = login("198.51.100.9", "unknown@example.test", "invalid")
      refute get_session(denied, :user_token)
    end

    allowed = login("198.51.100.10", user.email, valid_user_password())
    assert redirected_to(allowed) == "/me"
    assert is_binary(get_session(allowed, :user_token))
    assert allowed.remote_ip == @proxy
    assert allowed.assigns.auth_source == {198, 51, 100, 10}
  end

  test "forwarding cannot bypass a direct peer's source budget" do
    Application.put_env(:ixway, :auth_trusted_proxies, [])
    user = user_fixture(%{role: "member"}) |> set_password()

    for n <- 1..60, do: login("192.0.2.#{n}", "unknown@example.test", "invalid")

    denied = login("198.51.100.10", user.email, valid_user_password())
    refute get_session(denied, :user_token)
    assert redirected_to(denied) == "/users/log-in"
    assert Phoenix.Flash.get(denied.assigns.flash, :error) =~ "Please try again later"
    assert denied.assigns.auth_source == @proxy
  end

  test "trusted chain stops at the actual untrusted client, ignoring its claimed predecessor" do
    Application.put_env(:ixway, :auth_trusted_proxies, [{@proxy, 32}, {{10, 29, 10, 0}, 24}])
    conn = %{build_conn() | remote_ip: @proxy}
    conn = put_req_header(conn, "x-forwarded-for", "192.0.2.99, 198.51.100.7, 10.29.10.2")
    assert AuthSource.from_conn(conn) == {198, 51, 100, 7}
    assert AuthSource.call(conn, []).remote_ip == @proxy

    untrusted = %{conn | remote_ip: {10, 29, 11, 2}}
    assert AuthSource.from_conn(untrusted) == untrusted.remote_ip
  end

  test "malformed, duplicate, oversized and excessive-hop forwarding falls back to peer" do
    for header <- [
          "",
          "unknown",
          "198.51.100.7:123",
          "fe80::1%en0",
          "198.51.100.7,",
          <<255>>,
          String.duplicate("1", 2049),
          Enum.join(List.duplicate("192.0.2.1", 17), ",")
        ] do
      conn = %{build_conn() | remote_ip: @proxy, req_headers: [{"x-forwarded-for", header}]}
      assert AuthSource.from_conn(conn) == @proxy
    end

    duplicated = %{
      build_conn()
      | remote_ip: @proxy,
        req_headers: [{"x-forwarded-for", "192.0.2.1"}, {"x-forwarded-for", "192.0.2.2"}]
    }

    assert AuthSource.from_conn(duplicated) == @proxy
  end

  test "IPv6 and IPv4-mapped peers use the same trusted-chain rules" do
    proxy6 = {0x2001, 0xDB8, 0, 0, 0, 0, 0, 1}
    Application.put_env(:ixway, :auth_trusted_proxies, [{proxy6, 128}, {@proxy, 32}])
    conn = %{build_conn() | remote_ip: proxy6}
    conn = put_req_header(conn, "x-forwarded-for", "2001:db8:1::7")
    assert AuthSource.from_conn(conn) == {0x2001, 0xDB8, 1, 0, 0, 0, 0, 7}

    mapped = %{conn | remote_ip: {0, 0, 0, 0, 0, 65_535, 2589, 2305}}
    assert AuthSource.from_conn(mapped) == {0x2001, 0xDB8, 1, 0, 0, 0, 0, 7}
  end

  test "connected login and registration sockets use trusted transport metadata" do
    info = %{peer_data: %{address: @proxy}, x_headers: [{"x-forwarded-for", "198.51.100.7"}]}
    assert AuthSource.from_connect_info(info) == {198, 51, 100, 7}

    assert AuthSource.from_connect_info(%{info | peer_data: %{address: {192, 0, 2, 1}}}) ==
             {192, 0, 2, 1}

    assert AuthSource.from_connect_info(%{}) == :unknown

    for path <- ["/users/log-in", "/users/register"] do
      conn = build_conn() |> put_private(:live_view_connect_info, info)
      {:ok, view, _} = live(conn, path)
      assert :sys.get_state(view.pid).socket.assigns.auth_source == {198, 51, 100, 7}
    end
  end

  test "actual invitation parameter is masked in HTTP and LiveView debug logs" do
    synthetic = "recipient-bound-secret-that-must-not-be-logged"

    assert Phoenix.Logger.filter_values(%{"invitation" => synthetic}) == %{
             "invitation" => "[FILTERED]"
           }

    logs =
      capture_log([level: :debug], fn ->
        previous_level = Logger.level()
        Logger.configure(level: :debug)

        try do
          conn = get(build_conn(), "/users/register?invitation=" <> synthetic)
          assert html_response(conn, 200) =~ "Verify email to review invitation"
          {:ok, _, _} = live(conn)
        after
          Logger.configure(level: previous_level)
        end
      end)

    refute logs =~ synthetic
    assert logs =~ "[FILTERED]"
  end

  describe "forwarding from an untrusted peer" do
    setup do
      :persistent_term.erase({AuthSource, :warned_at})
      :ok
    end

    defp forwarded_from(peer) do
      %{build_conn() | remote_ip: peer} |> put_req_header("x-forwarded-for", "198.51.100.9")
    end

    test "is ignored and warned about at most once" do
      untrusted = {10, 99, 9, 9}

      log =
        capture_log([level: :warning], fn ->
          for _ <- 1..5, do: assert(AuthSource.from_conn(forwarded_from(untrusted)) == untrusted)
        end)

      assert length(String.split(log, "IXWAY_AUTH_TRUSTED_PROXIES")) == 2
      assert log =~ "per-source sign-in protection is degraded"
    end

    test "a trusted proxy and a direct client without the header do not warn" do
      log =
        capture_log([level: :warning], fn ->
          assert AuthSource.from_conn(forwarded_from(@proxy)) == {198, 51, 100, 9}
          assert AuthSource.from_conn(%{build_conn() | remote_ip: {10, 99, 9, 9}})
        end)

      refute log =~ "IXWAY_AUTH_TRUSTED_PROXIES"
    end
  end

  defp login(client, email, password) do
    %{build_conn() | remote_ip: @proxy}
    |> put_req_header("x-forwarded-for", client)
    |> post("/users/log-in", %{user: %{email: email, password: password}})
  end
end
