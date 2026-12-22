defmodule IxwayWeb.UserSessionControllerTest do
  use IxwayWeb.ConnCase, async: true

  import Ixway.AccountsFixtures
  alias Ixway.Accounts
  alias IxwayWeb.UserAuth

  setup do
    %{unconfirmed_user: unconfirmed_user_fixture(), user: user_fixture()}
  end

  test "the first browser sign-in welcomes the account exactly once", %{conn: conn, user: user} do
    user = set_password(user)
    params = %{"user" => %{"email" => user.email, "password" => valid_user_password()}}
    first = post(conn, ~p"/users/log-in", params)
    assert Phoenix.Flash.get(first.assigns.flash, :first_login) == "welcome"
    second = post(build_conn(), ~p"/users/log-in", params)
    refute Phoenix.Flash.get(second.assigns.flash, :first_login)
  end

  describe "explicit login destinations" do
    for destination <-
          ~w(/settings /users/settings /access /connect /users/security /workspace) ++
            [
              "/users/security?return_to=%2Faccess",
              "/settings?section=access&codex_account=22222222-2222-4222-8222-222222222222"
            ] do
      @destination destination
      test "password and magic-link authentication return to #{@destination}", %{
        conn: conn,
        user: user
      } do
        user = set_password(user)
        destination = @destination

        password_conn =
          conn
          |> init_test_session(user_return_to: "/workspace")
          |> post(~p"/users/log-in", %{
            "return_to" => destination,
            "user" => %{"email" => user.email, "password" => valid_user_password()}
          })

        assert redirected_to(password_conn) == destination
        assert is_nil(get_session(password_conn, :user_return_to))

        assert {password_user, _} =
                 Accounts.get_user_by_session_token(get_session(password_conn, :user_token))

        assert password_user.authenticated_method == "password"
        assert is_nil(password_user.mfa_verified_at)
        assert password_user.role == user.role

        {token, _hashed} = generate_user_magic_link_token(user)

        magic_conn =
          build_conn()
          |> post(~p"/users/log-in", %{
            "user" => %{"token" => token, "return_to" => destination}
          })

        expected =
          if UserAuth.privileged_return_to?(destination),
            do: UserAuth.login_path(destination),
            else: destination

        assert redirected_to(magic_conn) == expected
        assert is_nil(get_session(magic_conn, :user_return_to))

        assert {magic_user, _} =
                 Accounts.get_user_by_session_token(get_session(magic_conn, :user_token))

        assert magic_user.authenticated_method == "magic_link"
        assert is_nil(magic_user.mfa_verified_at)
        assert magic_user.role == user.role
        assert {:error, :not_found} = Accounts.login_user_by_magic_link(token)
      end
    end

    for {label, hint} <- [
          {"external URL", "https://attacker.example/settings"},
          {"protocol-relative URL", "//attacker.example/settings"},
          {"encoded path", "%2Fsettings"},
          {"CRLF", "/settings\r\nlocation: https://attacker.example"},
          {"nested map", %{"path" => "/settings"}},
          {"nested list", ["/settings"]}
        ] do
      @bad_hint hint
      test "#{label} hints cannot replace a session destination during password or magic login",
           %{
             conn: conn,
             user: user
           } do
        user = set_password(user)
        hint = @bad_hint

        password_conn =
          conn
          |> init_test_session(user_return_to: "/users/settings")
          |> post(~p"/users/log-in", %{
            "return_to" => hint,
            "user" => %{
              "email" => user.email,
              "password" => valid_user_password(),
              "return_to" => hint
            }
          })

        assert get_session(password_conn, :user_token)
        assert redirected_to(password_conn) == "/users/settings"

        {token, _hashed} = generate_user_magic_link_token(user)

        magic_conn =
          build_conn()
          |> init_test_session(user_return_to: "/users/settings")
          |> post(~p"/users/log-in", %{
            "return_to" => hint,
            "user" => %{"token" => token, "return_to" => hint}
          })

        assert get_session(magic_conn, :user_token)
        assert redirected_to(magic_conn) == "/users/settings"
      end
    end

    test "a rejected hint with no stored destination uses the normal workspace fallback", %{
      conn: conn,
      user: user
    } do
      {token, _hashed} = generate_user_magic_link_token(user)

      conn =
        post(conn, ~p"/users/log-in", %{
          "user" => %{"token" => token, "return_to" => "//attacker.example"}
        })

      assert get_session(conn, :user_token)
      assert redirected_to(conn) == ~p"/me"
    end

    test "a failed password attempt retains the validated destination for retry", %{
      conn: conn,
      user: user
    } do
      user = set_password(user)

      failed =
        post(conn, ~p"/users/log-in", %{
          "user" => %{
            "email" => user.email,
            "password" => "invalid_password",
            "return_to" => "/settings"
          }
        })

      refute get_session(failed, :user_token)
      assert get_session(failed, :user_return_to) == "/settings"
      assert redirected_to(failed) == UserAuth.login_path()

      logged_in =
        post(failed, ~p"/users/log-in", %{
          "user" => %{"email" => user.email, "password" => valid_user_password()}
        })

      assert redirected_to(logged_in) == "/settings"
    end

    test "an unhinted magic login preserves the existing server-owned return path", %{
      conn: conn,
      user: user
    } do
      {token, _hashed} = generate_user_magic_link_token(user)

      conn =
        conn
        |> init_test_session(user_return_to: "/foo/bar?tab=usage")
        |> post(~p"/users/log-in", %{"user" => %{"token" => token}})

      assert redirected_to(conn) == "/foo/bar?tab=usage"
    end
  end

  describe "POST /users/log-in - email and password" do
    test "logs the user in", %{conn: conn, user: user} do
      user = set_password(user)

      conn =
        post(conn, ~p"/users/log-in", %{
          "user" => %{"email" => user.email, "password" => valid_user_password()}
        })

      assert get_session(conn, :user_token)
      assert redirected_to(conn) == ~p"/me"

      # Now do a logged in request and assert on the menu
      conn = get(conn, ~p"/me")
      response = html_response(conn, 200)
      assert response =~ user.email
      assert response =~ ~p"/users/settings"
      assert response =~ ~p"/users/log-out"
    end

    test "logs the user in with remember me", %{conn: conn, user: user} do
      user = set_password(user)

      conn =
        post(conn, ~p"/users/log-in", %{
          "user" => %{
            "email" => user.email,
            "password" => valid_user_password(),
            "remember_me" => "true"
          }
        })

      assert conn.resp_cookies["_ixway_web_user_remember_me"]
      assert redirected_to(conn) == ~p"/me"
    end

    test "logs the user in with return to", %{conn: conn, user: user} do
      user = set_password(user)

      conn =
        conn
        |> init_test_session(user_return_to: "/foo/bar")
        |> post(~p"/users/log-in", %{
          "user" => %{
            "email" => user.email,
            "password" => valid_user_password()
          }
        })

      assert redirected_to(conn) == "/foo/bar"
      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "Welcome back!"
    end

    test "redirects to login page with invalid credentials", %{conn: conn, user: user} do
      conn =
        post(conn, ~p"/users/log-in?mode=password", %{
          "user" => %{"email" => user.email, "password" => "invalid_password"}
        })

      assert Phoenix.Flash.get(conn.assigns.flash, :error) == "Invalid email or password"
      assert redirected_to(conn) == ~p"/users/log-in"
    end
  end

  describe "POST /users/log-in - magic link" do
    test "logs the user in", %{conn: conn, user: user} do
      {token, _hashed_token} = generate_user_magic_link_token(user)

      conn =
        post(conn, ~p"/users/log-in", %{
          "user" => %{"token" => token}
        })

      assert get_session(conn, :user_token)
      assert redirected_to(conn) == ~p"/me"

      # Now do a logged in request and assert on the menu
      conn = get(conn, ~p"/me")
      response = html_response(conn, 200)
      assert response =~ user.email
      assert response =~ ~p"/users/settings"
      assert response =~ ~p"/users/log-out"
    end

    test "confirms unconfirmed user", %{conn: conn, unconfirmed_user: user} do
      {token, _hashed_token} = generate_user_magic_link_token(user)
      refute user.confirmed_at

      conn =
        post(conn, ~p"/users/log-in", %{
          "user" => %{"token" => token},
          "_action" => "confirmed"
        })

      assert get_session(conn, :user_token)
      assert redirected_to(conn) == ~p"/me"
      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "User confirmed successfully."

      assert Accounts.get_user!(user.id).confirmed_at

      # Now do a logged in request and assert on the menu
      conn = get(conn, ~p"/me")
      response = html_response(conn, 200)
      assert response =~ user.email
      assert response =~ ~p"/users/settings"
      assert response =~ ~p"/users/log-out"
    end

    test "redirects to login page when magic link is invalid", %{conn: conn} do
      conn =
        post(conn, ~p"/users/log-in", %{
          "user" => %{"token" => "invalid"}
        })

      assert Phoenix.Flash.get(conn.assigns.flash, :error) ==
               "The link is invalid or it has expired."

      assert redirected_to(conn) == ~p"/users/log-in"
    end
  end

  describe "DELETE /users/log-out" do
    test "logs the user out", %{conn: conn, user: user} do
      conn = conn |> log_in_user(user) |> delete(~p"/users/log-out")
      assert redirected_to(conn) == ~p"/"
      refute get_session(conn, :user_token)
      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "Logged out successfully"
    end

    test "succeeds even if the user is not logged in", %{conn: conn} do
      conn = delete(conn, ~p"/users/log-out")
      assert redirected_to(conn) == ~p"/"
      refute get_session(conn, :user_token)
      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "Logged out successfully"
    end
  end
end
