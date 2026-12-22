defmodule IxwayWeb.UserAuthTest do
  # The hardcoded token literals in this file are safe under async: ExUnit
  # never runs one module concurrently with itself, and every other
  # subscriber to these topics builds them from randomly-generated tokens.
  use IxwayWeb.ConnCase, async: true

  alias Ixway.Accounts
  alias Ixway.Accounts.Scope
  alias IxwayWeb.UserAuth
  alias Phoenix.LiveView

  import Ixway.AccountsFixtures
  import Ecto.Query

  @remember_me_cookie "_ixway_web_user_remember_me"
  @remember_me_cookie_max_age 60 * 60 * 12

  setup %{conn: conn} do
    conn =
      conn
      |> Map.replace!(:secret_key_base, IxwayWeb.Endpoint.config(:secret_key_base))
      |> init_test_session(%{})
      |> Phoenix.Controller.fetch_flash([])

    # The fixture carries persisted assurance; a second clock read can cross
    # a second boundary and disagree with the session being authenticated.
    %{user: user_fixture(), conn: conn}
  end

  describe "optional login destinations" do
    test "accepts only the exact reauthentication destinations" do
      for path <-
            ~w(/settings /users/settings /access /keys /keys?type=platform /connect /users/security /workspace /fleet /fleet/traffic /routing /settings?section=security /settings?section=routing) do
        assert UserAuth.safe_return_to(path) == path
        uri = URI.parse(UserAuth.login_path(path))
        assert uri.path == "/users/log-in"
        assert URI.decode_query(uri.query) == %{"return_to" => path}
        assert is_nil(uri.host)
      end

      assert UserAuth.login_path() == ~p"/users/log-in"
    end

    test "rejects external, encoded, malformed and non-string redirect hints" do
      for hint <- [
            "https://attacker.example/settings",
            "//attacker.example/settings",
            "\\\\attacker.example\\settings",
            "/settings\r\nlocation: https://attacker.example",
            "/settings%0d%0alocation:https://attacker.example",
            "%2Fsettings",
            "/%73ettings",
            "/settings?return_to=//attacker.example",
            "/settings?section=security&return_to=//attacker.example",
            "/settings?section=unknown",
            "/fleet/traffic?return_to=//attacker.example",
            "/settings#fragment",
            "/keys?type=platform&return_to=//attacker.example",
            "/keys?type=platform#fragment",
            "/keys?type=inference",
            "/settings/",
            "/users/../settings",
            "/settings ",
            "/unknown",
            "",
            nil,
            false,
            42,
            ["/settings"],
            %{"path" => "/settings"},
            <<255>>
          ] do
        assert is_nil(UserAuth.safe_return_to(hint))
        assert UserAuth.login_path(hint) == ~p"/users/log-in"
      end
    end

    test "accepts only a canonical existing-account reconnect destination" do
      id = Ecto.UUID.generate()
      target = "/settings?section=access&codex_account=" <> id
      gateway_target = "/settings?section=gateway&codex_account=" <> id
      assert UserAuth.safe_return_to(gateway_target) == gateway_target
      assert UserAuth.privileged_return_to?(gateway_target)
      assert UserAuth.safe_return_to(target) == target
      assert URI.decode_query(URI.parse(UserAuth.login_path(target)).query)["return_to"] == target

      for invalid <- [
            target <> "&return_to=//attacker.example",
            target <> "#fragment",
            target <> "/",
            target <> "\r\nlocation://attacker.example",
            "/settings?codex_account=#{id}&section=access",
            "/settings?section=gateway&codex_account=%2F%2Fattacker.example",
            "/settings?section=access&codex_account=%2F%2Fattacker.example",
            "/settings?section=access&codex_account=//attacker.example",
            "/settings?section=access&codex_account=" <> String.upcase(id)
          ] do
        assert is_nil(UserAuth.safe_return_to(invalid))
      end
    end
  end

  describe "log_in_user/3" do
    test "stores the user token in the session", %{conn: conn, user: user} do
      conn = UserAuth.log_in_user(conn, user)
      assert token = get_session(conn, :user_token)
      assert get_session(conn, :live_socket_id) == "users_sessions:#{Base.url_encode64(token)}"
      assert redirected_to(conn) == ~p"/me"
      assert Accounts.get_user_by_session_token(token)
    end

    test "clears everything previously stored in the session", %{conn: conn, user: user} do
      conn = conn |> put_session(:to_be_removed, "value") |> UserAuth.log_in_user(user)
      refute get_session(conn, :to_be_removed)
    end

    test "keeps session when re-authenticating", %{conn: conn, user: user} do
      conn =
        conn
        |> assign(:current_scope, Scope.for_user(user))
        |> put_session(:to_be_removed, "value")
        |> UserAuth.log_in_user(user)

      assert get_session(conn, :to_be_removed)
    end

    test "clears session when user does not match when re-authenticating", %{
      conn: conn,
      user: user
    } do
      other_user = user_fixture()

      conn =
        conn
        |> assign(:current_scope, Scope.for_user(other_user))
        |> put_session(:to_be_removed, "value")
        |> UserAuth.log_in_user(user)

      refute get_session(conn, :to_be_removed)
    end

    test "redirects to the configured path", %{conn: conn, user: user} do
      conn = conn |> put_session(:user_return_to, "/hello") |> UserAuth.log_in_user(user)
      assert redirected_to(conn) == "/hello"
    end

    test "sign-in from the instance root uses the authenticated role's home", %{conn: conn} do
      for {role, destination} <- [{"owner", "/me"}, {"member", "/me"}] do
        user = user_fixture(%{role: role})
        logged_in = conn |> put_session(:user_return_to, "/") |> UserAuth.log_in_user(user)
        assert redirected_to(logged_in) == destination
        refute get_session(logged_in, :user_return_to)
      end
    end

    test "writes a cookie if remember_me is configured", %{conn: conn, user: user} do
      conn = conn |> fetch_cookies() |> UserAuth.log_in_user(user, %{"remember_me" => "true"})
      assert get_session(conn, :user_token) == conn.cookies[@remember_me_cookie]
      assert get_session(conn, :user_remember_me) == true

      assert %{value: signed_token, max_age: max_age} = conn.resp_cookies[@remember_me_cookie]
      assert signed_token != get_session(conn, :user_token)
      assert max_age in (@remember_me_cookie_max_age - 5)..@remember_me_cookie_max_age
    end

    test "redirects to workspace when user is already logged in", %{conn: conn, user: user} do
      conn =
        conn
        |> assign(:current_scope, Scope.for_user(user))
        |> UserAuth.log_in_user(user)

      assert redirected_to(conn) == ~p"/me"
    end

    test "writes a cookie if remember_me was set in previous session", %{conn: conn, user: user} do
      conn = conn |> fetch_cookies() |> UserAuth.log_in_user(user, %{"remember_me" => "true"})
      assert get_session(conn, :user_token) == conn.cookies[@remember_me_cookie]
      assert get_session(conn, :user_remember_me) == true

      conn =
        conn
        |> recycle()
        |> Map.replace!(:secret_key_base, IxwayWeb.Endpoint.config(:secret_key_base))
        |> fetch_cookies()
        |> init_test_session(%{user_remember_me: true})

      # the conn is already logged in and has the remember_me cookie set,
      # now we log in again and even without explicitly setting remember_me,
      # the cookie should be set again
      conn = conn |> UserAuth.log_in_user(user, %{})
      assert %{value: signed_token, max_age: max_age} = conn.resp_cookies[@remember_me_cookie]
      assert signed_token != get_session(conn, :user_token)
      assert max_age in (@remember_me_cookie_max_age - 5)..@remember_me_cookie_max_age
      assert get_session(conn, :user_remember_me) == true
    end
  end

  describe "logout_user/1" do
    test "erases session and cookies", %{conn: conn, user: user} do
      user_token = Accounts.generate_user_session_token(user)

      conn =
        conn
        |> put_session(:user_token, user_token)
        |> put_req_cookie(@remember_me_cookie, user_token)
        |> fetch_cookies()
        |> UserAuth.log_out_user()

      refute get_session(conn, :user_token)
      refute conn.cookies[@remember_me_cookie]
      assert %{max_age: 0} = conn.resp_cookies[@remember_me_cookie]
      assert redirected_to(conn) == ~p"/"
      refute Accounts.get_user_by_session_token(user_token)
    end

    test "broadcasts to the given live_socket_id", %{conn: conn} do
      live_socket_id = "users_sessions:abcdef-token"
      IxwayWeb.Endpoint.subscribe(live_socket_id)

      conn
      |> put_session(:live_socket_id, live_socket_id)
      |> UserAuth.log_out_user()

      assert_receive %Phoenix.Socket.Broadcast{event: "disconnect", topic: ^live_socket_id}
    end

    test "works even if user is already logged out", %{conn: conn} do
      conn = conn |> fetch_cookies() |> UserAuth.log_out_user()
      refute get_session(conn, :user_token)
      assert %{max_age: 0} = conn.resp_cookies[@remember_me_cookie]
      assert redirected_to(conn) == ~p"/"
    end
  end

  describe "fetch_current_scope_for_user/2" do
    test "authenticates user from session", %{conn: conn, user: user} do
      user_token = Accounts.generate_user_session_token(user)

      conn =
        conn |> put_session(:user_token, user_token) |> UserAuth.fetch_current_scope_for_user([])

      assert conn.assigns.current_scope.user.id == user.id
      assert conn.assigns.current_scope.user.authenticated_at == user.authenticated_at
      assert get_session(conn, :user_token) == user_token
    end

    test "authenticates user from cookies", %{conn: conn, user: user} do
      logged_in_conn =
        conn |> fetch_cookies() |> UserAuth.log_in_user(user, %{"remember_me" => "true"})

      user_token = logged_in_conn.cookies[@remember_me_cookie]
      %{value: signed_token} = logged_in_conn.resp_cookies[@remember_me_cookie]

      conn =
        conn
        |> put_req_cookie(@remember_me_cookie, signed_token)
        |> UserAuth.fetch_current_scope_for_user([])

      assert conn.assigns.current_scope.user.id == user.id
      assert conn.assigns.current_scope.user.authenticated_at == user.authenticated_at
      assert get_session(conn, :user_token) == user_token
      assert get_session(conn, :user_remember_me)

      assert get_session(conn, :live_socket_id) ==
               "users_sessions:#{Base.url_encode64(user_token)}"
    end

    test "an already-issued remember-me cookie remains readable for a legacy session", %{
      conn: conn,
      user: user
    } do
      token = Accounts.generate_user_session_token(user)

      from(t in Accounts.UserToken, where: t.token == ^token)
      |> Ixway.Repo.update_all(set: [idle_timeout_minutes: nil, active_at: nil, expires_at: nil])

      old =
        put_resp_cookie(conn, @remember_me_cookie, token, sign: true, max_age: 7_200).resp_cookies[
          @remember_me_cookie
        ].value

      checked =
        conn
        |> put_req_cookie(@remember_me_cookie, old)
        |> UserAuth.fetch_current_scope_for_user([])

      assert checked.assigns.current_scope.user.id == user.id
      refute checked.resp_cookies[@remember_me_cookie]
    end

    test "does not authenticate if data is missing", %{conn: conn, user: user} do
      _ = Accounts.generate_user_session_token(user)
      conn = UserAuth.fetch_current_scope_for_user(conn, [])
      refute get_session(conn, :user_token)
      refute conn.assigns.current_scope
    end

    test "an expired remember-me token is cleared even with its signed cookie", %{
      conn: conn,
      user: user
    } do
      logged_in =
        conn |> fetch_cookies() |> UserAuth.log_in_user(user, %{"remember_me" => "true"})

      token = get_session(logged_in, :user_token)
      %{value: cookie} = logged_in.resp_cookies[@remember_me_cookie]

      from(t in Accounts.UserToken, where: t.token == ^token)
      |> Ixway.Repo.update_all(
        set: [active_at: DateTime.add(DateTime.utc_now(:second), -5, :hour)]
      )

      checked =
        conn
        |> put_req_cookie(@remember_me_cookie, cookie)
        |> UserAuth.fetch_current_scope_for_user([])

      refute checked.assigns.current_scope
      refute get_session(checked, :user_token)
      assert checked.resp_cookies[@remember_me_cookie].max_age == 0
    end

    # A sign-in as the login form performs it: no existing session to refresh.
    defp fresh_login!(conn, user) do
      conn
      |> fetch_cookies()
      |> UserAuth.log_in_user(%{user | auth_session_id: nil}, %{})
      |> get_session(:user_token)
    end

    defp reissue!(token) do
      {user, _} = Accounts.get_user_by_session_token(token)
      Accounts.generate_user_session_token(user, reissue: true)
    end

    test "a reissued session joins its predecessor family; validity stays per token", %{
      conn: conn,
      user: user
    } do
      token = fresh_login!(conn, user)

      new_token = reissue!(token)
      assert new_token != token

      [old_row, new_row] =
        Enum.map([token, new_token], &Ixway.Repo.get_by!(Accounts.UserToken, token: &1))

      assert old_row.family_id && old_row.family_id == new_row.family_id

      # Validity is per token: the predecessor is valid for its own lifetime,
      # and is not extended by its successor.
      assert Accounts.get_user_by_session_token(token)

      from(t in Accounts.UserToken, where: t.token == ^token)
      |> Ixway.Repo.update_all(set: [expires_at: DateTime.utc_now(:second)])

      refute Accounts.get_user_by_session_token(token)
      assert Accounts.get_user_by_session_token(new_token)
    end

    test "concurrent reissues from one predecessor land in the same family", %{
      conn: conn,
      user: user
    } do
      token = fresh_login!(conn, user)

      first = reissue!(token)
      second = reissue!(token)

      families =
        for t <- [token, first, second],
            do: Ixway.Repo.get_by!(Accounts.UserToken, token: t).family_id

      assert [family] = Enum.uniq(families)
      assert family

      # Logging out through any member ends all of them.
      conn |> put_session(:user_token, second) |> fetch_cookies() |> UserAuth.log_out_user()

      for t <- [token, first, second], do: refute(Accounts.get_user_by_session_token(t))
    end

    test "logout ends predecessors and disconnects every member's sockets", %{
      conn: conn,
      user: user
    } do
      token = fresh_login!(conn, user)

      new_token = reissue!(token)

      topics =
        for t <- [token, new_token] do
          topic = "users_sessions:#{Base.url_encode64(t)}"
          IxwayWeb.Endpoint.subscribe(topic)
          topic
        end

      conn |> put_session(:user_token, new_token) |> fetch_cookies() |> UserAuth.log_out_user()

      for topic <- topics,
          do: assert_receive(%Phoenix.Socket.Broadcast{event: "disconnect", topic: ^topic})

      refute Accounts.get_user_by_session_token(token)
      refute Accounts.get_user_by_session_token(new_token)
    end

    test "a session issued before families existed starts one on reissue", %{
      user: user
    } do
      token = Accounts.generate_user_session_token(user)

      Ixway.Repo.update_all(from(t in Accounts.UserToken, where: t.token == ^token),
        set: [family_id: nil]
      )

      new_token = reissue!(token)
      old = Ixway.Repo.get_by!(Accounts.UserToken, token: token)
      assert old.family_id == old.id
      assert Ixway.Repo.get_by!(Accounts.UserToken, token: new_token).family_id == old.id
      assert :ok = Accounts.delete_user_session_token(new_token)
      refute Accounts.get_user_by_session_token(token)
    end

    test "another account's session is never in the family", %{conn: conn, user: user} do
      other = user_fixture()
      mine = Accounts.generate_user_session_token(user)
      theirs = Accounts.generate_user_session_token(other)
      Accounts.delete_user_session_token(mine)
      assert Accounts.get_user_by_session_token(theirs)
      assert conn
    end
  end

  describe "on_mount :mount_current_scope" do
    setup %{conn: conn} do
      %{conn: UserAuth.fetch_current_scope_for_user(conn, [])}
    end

    test "assigns current_scope based on a valid user_token", %{conn: conn, user: user} do
      user_token = Accounts.generate_user_session_token(user)
      session = conn |> put_session(:user_token, user_token) |> get_session()

      {:cont, updated_socket} =
        UserAuth.on_mount(:mount_current_scope, %{}, session, %LiveView.Socket{})

      assert updated_socket.assigns.current_scope.user.id == user.id
    end

    test "assigns nil to current_scope assign if there isn't a valid user_token", %{conn: conn} do
      user_token = "invalid_token"
      session = conn |> put_session(:user_token, user_token) |> get_session()

      {:cont, updated_socket} =
        UserAuth.on_mount(:mount_current_scope, %{}, session, %LiveView.Socket{})

      assert updated_socket.assigns.current_scope == nil
    end

    test "assigns nil to current_scope assign if there isn't a user_token", %{conn: conn} do
      session = conn |> get_session()

      {:cont, updated_socket} =
        UserAuth.on_mount(:mount_current_scope, %{}, session, %LiveView.Socket{})

      assert updated_socket.assigns.current_scope == nil
    end
  end

  describe "on_mount :require_authenticated" do
    test "authenticates current_scope based on a valid user_token", %{conn: conn, user: user} do
      user_token = Accounts.generate_user_session_token(user)
      session = conn |> put_session(:user_token, user_token) |> get_session()

      {:cont, updated_socket} =
        UserAuth.on_mount(:require_authenticated, %{}, session, %LiveView.Socket{
          router: IxwayWeb.Router,
          view: IxwayWeb.WorkspaceLive,
          private: %{live_temp: %{}, lifecycle: %Phoenix.LiveView.Lifecycle{}}
        })

      assert updated_socket.assigns.current_scope.user.id == user.id
    end

    test "redirects to login page if there isn't a valid user_token", %{conn: conn} do
      user_token = "invalid_token"
      session = conn |> put_session(:user_token, user_token) |> get_session()

      socket = %LiveView.Socket{
        endpoint: IxwayWeb.Endpoint,
        assigns: %{__changed__: %{}, flash: %{}}
      }

      {:halt, updated_socket} = UserAuth.on_mount(:require_authenticated, %{}, session, socket)
      assert updated_socket.assigns.current_scope == nil
    end

    test "redirects to login page if there isn't a user_token", %{conn: conn} do
      session = conn |> get_session()

      socket = %LiveView.Socket{
        endpoint: IxwayWeb.Endpoint,
        assigns: %{__changed__: %{}, flash: %{}}
      }

      {:halt, updated_socket} = UserAuth.on_mount(:require_authenticated, %{}, session, socket)
      assert updated_socket.assigns.current_scope == nil
    end
  end

  describe "require_authenticated_user/2" do
    setup %{conn: conn} do
      %{conn: UserAuth.fetch_current_scope_for_user(conn, [])}
    end

    test "redirects if user is not authenticated", %{conn: conn} do
      conn = conn |> fetch_flash() |> UserAuth.require_authenticated_user([])
      assert conn.halted

      assert redirected_to(conn) == ~p"/users/log-in"

      assert Phoenix.Flash.get(conn.assigns.flash, :error) ==
               "You must log in to access this page."
    end

    test "stores the path to redirect to on GET", %{conn: conn} do
      halted_conn =
        %{conn | path_info: ["foo"], query_string: ""}
        |> fetch_flash()
        |> UserAuth.require_authenticated_user([])

      assert halted_conn.halted
      assert get_session(halted_conn, :user_return_to) == "/foo"

      halted_conn =
        %{conn | path_info: ["foo"], query_string: "bar=baz"}
        |> fetch_flash()
        |> UserAuth.require_authenticated_user([])

      assert halted_conn.halted
      assert get_session(halted_conn, :user_return_to) == "/foo?bar=baz"

      halted_conn =
        %{conn | path_info: ["foo"], query_string: "bar", method: "POST"}
        |> fetch_flash()
        |> UserAuth.require_authenticated_user([])

      assert halted_conn.halted
      refute get_session(halted_conn, :user_return_to)
    end

    test "does not redirect if user is authenticated", %{conn: conn, user: user} do
      conn =
        conn
        |> assign(:current_scope, Scope.for_user(user))
        |> UserAuth.require_authenticated_user([])

      refute conn.halted
      refute conn.status
    end
  end

  describe "disconnect_sessions/1" do
    test "broadcasts disconnect messages for each token" do
      tokens = [%{token: "token1"}, %{token: "token2"}]

      for %{token: token} <- tokens do
        IxwayWeb.Endpoint.subscribe("users_sessions:#{Base.url_encode64(token)}")
      end

      UserAuth.disconnect_sessions(tokens)

      assert_receive %Phoenix.Socket.Broadcast{
        event: "disconnect",
        topic: "users_sessions:dG9rZW4x"
      }

      assert_receive %Phoenix.Socket.Broadcast{
        event: "disconnect",
        topic: "users_sessions:dG9rZW4y"
      }
    end
  end
end
