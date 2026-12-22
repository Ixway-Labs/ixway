defmodule IxwayWeb.AuthSecurityTest do
  use IxwayWeb.ConnCase, async: false
  import Ixway.AccountsFixtures
  import Ecto.Query
  alias Ixway.{Access, Accounts, Repo}
  alias Ixway.Accounts.{MFA, Scope, UserToken}

  test "password knowledge cannot bypass an enrolled second factor", %{conn: conn} do
    user = user_fixture(%{role: "owner"}) |> set_password()
    secret = :crypto.strong_rand_bytes(20)
    Repo.update!(Ecto.Changeset.change(user, totp_secret: MFA.encrypt(secret, user.id)))

    conn =
      post(conn, ~p"/users/log-in", %{
        user: %{email: user.email, password: valid_user_password(), totp_code: "wrong"}
      })

    refute get_session(conn, :user_token)
    assert redirected_to(conn) == ~p"/users/log-in"

    assert Repo.aggregate(
             from(t in UserToken, where: t.user_id == ^user.id and t.context == "session"),
             :count
           ) == 1
  end

  test "password and TOTP create persisted privileged assurance but cannot replay", %{conn: conn} do
    user = user_fixture(%{role: "owner"}) |> set_password()
    secret = :crypto.strong_rand_bytes(20)
    Repo.update!(Ecto.Changeset.change(user, totp_secret: MFA.encrypt(secret, user.id)))

    params = %{
      user: %{email: user.email, password: valid_user_password(), totp_code: MFA.code(secret)}
    }

    login = post(conn, ~p"/users/log-in", params)
    assert token = get_session(login, :user_token)
    {user, _} = Accounts.get_user_by_session_token(token)
    assert user.authenticated_method == "password"
    assert Access.allowed?(Scope.for_user(user), :access_manage)
    replay = post(conn, ~p"/users/log-in", params)
    refute get_session(replay, :user_token)
    assert redirected_to(replay) == ~p"/users/log-in"
  end

  test "passkey sign-in finishes the enrolled TOTP before authorizing protected changes", %{
    conn: conn
  } do
    user = user_fixture(%{role: "owner"}) |> set_password()

    key =
      Repo.insert!(%Ixway.Accounts.Passkey{
        user_id: user.id,
        name: "Device",
        credential_id: :crypto.strong_rand_bytes(32),
        public_key: %{1 => 2, 3 => -7},
        sign_count: 0
      })

    secret = :crypto.strong_rand_bytes(20)
    Repo.update!(Ecto.Changeset.change(user, totp_secret: MFA.encrypt(secret, user.id)))
    start = get(conn, ~p"/users/log-in/passkey")
    browser = get_session(start, :passkey_browser)

    data =
      struct(Wax.AuthenticatorData,
        flag_user_present: true,
        flag_user_verified: true,
        sign_count: 0
      )

    credential = %{id: key.credential_id, record_id: key.id}
    {:ok, proof} = Accounts.Passkeys.exchange(credential, data, browser)
    pending = post(recycle(start), ~p"/users/log-in/passkey", %{"receipt" => proof})
    assert redirected_to(pending) == ~p"/users/log-in/authenticator"
    refute get_session(pending, :user_token)

    confirmed =
      post(recycle(pending), ~p"/users/log-in/authenticator", %{
        "user" => %{"totp_code" => MFA.code(secret)}
      })

    {authenticated, _} = Accounts.get_user_by_session_token(get_session(confirmed, :user_token))
    assert authenticated.authenticated_method == "passkey"
    assert Access.assured?(Scope.for_user(authenticated))

    Repo.query!("UPDATE oidc_identity_policy SET mode='required',connection='company'")
    refute Accounts.get_user_by_session_token(get_session(confirmed, :user_token))
    assert {:error, _} = Accounts.Passkeys.exchange(credential, data, browser)
  end

  test "a password challenge expires, retries an incorrect factor, and is consumed once", %{
    conn: conn
  } do
    user = user_fixture() |> set_password()
    secret = :crypto.strong_rand_bytes(20)
    Repo.update!(Ecto.Changeset.change(user, totp_secret: MFA.encrypt(secret, user.id)))

    params = %{
      "user" => %{
        "email" => user.email,
        "password" => valid_user_password(),
        "remember_me" => "true"
      }
    }

    pending = post(conn, ~p"/users/log-in", params)
    assert redirected_to(pending) == ~p"/users/log-in/authenticator"
    refute get_session(pending, :user_token)

    rejected =
      post(recycle(pending), ~p"/users/log-in/authenticator", %{
        "user" => %{"totp_code" => "invalid"}
      })

    refute get_session(rejected, :user_token)
    assert redirected_to(rejected) == ~p"/users/log-in/authenticator"

    verification = %{"user" => %{"totp_code" => MFA.code(secret)}}
    signed_in = post(recycle(rejected), ~p"/users/log-in/authenticator", verification)
    assert get_session(signed_in, :user_token)
    assert signed_in.resp_cookies["_ixway_web_user_remember_me"]
    replay = post(recycle(pending), ~p"/users/log-in/authenticator", verification)
    refute get_session(replay, :user_token)
    assert redirected_to(replay) == ~p"/users/log-in"

    expired = post(conn, ~p"/users/log-in", params)

    Repo.update_all(
      from(t in UserToken, where: t.user_id == ^user.id and t.context == "login_mfa"),
      set: [inserted_at: DateTime.add(DateTime.utc_now(:second), -301, :second)]
    )

    stale = post(recycle(expired), ~p"/users/log-in/authenticator", verification)
    refute get_session(stale, :user_token)
    assert redirected_to(stale) == ~p"/users/log-in"
  end

  test "magic-link plus TOTP does not satisfy privileged password assurance", %{conn: conn} do
    user = user_fixture(%{role: "owner"})
    secret = :crypto.strong_rand_bytes(20)
    Repo.update!(Ecto.Changeset.change(user, totp_secret: MFA.encrypt(secret, user.id)))
    {magic, _} = generate_user_magic_link_token(user)
    pending = post(conn, ~p"/users/log-in", %{user: %{token: magic}})
    refute get_session(pending, :user_token)

    login =
      post(recycle(pending), ~p"/users/log-in/authenticator", %{
        user: %{totp_code: MFA.code(secret)}
      })

    assert token = get_session(login, :user_token)
    {user, _} = Accounts.get_user_by_session_token(token)
    assert user.authenticated_method == "magic_link"
    refute Access.allowed?(Scope.for_user(user), :access_manage)
  end

  test "suspended accounts fail password, magic and persisted session authentication", %{
    conn: conn
  } do
    user = user_fixture() |> set_password()
    {magic, _} = generate_user_magic_link_token(user)
    token = Accounts.generate_user_session_token(user)
    Repo.update!(Ecto.Changeset.change(user, status: "suspended"))
    refute Accounts.get_user_by_session_token(token)

    password =
      post(conn, ~p"/users/log-in", %{user: %{email: user.email, password: valid_user_password()}})

    refute get_session(password, :user_token)
    magic_login = post(conn, ~p"/users/log-in", %{user: %{token: magic}})
    refute get_session(magic_login, :user_token)
  end

  test "malformed credentials deny neutrally and source budgets cannot be reset by changing usernames",
       %{conn: conn} do
    for _ <- 1..60 do
      rejected = post(conn, ~p"/users/log-in", %{user: nil})
      assert redirected_to(rejected) == ~p"/users/log-in"
      refute get_session(rejected, :user_token)
    end

    user = user_fixture() |> set_password()

    blocked =
      post(conn, ~p"/users/log-in", %{user: %{email: user.email, password: valid_user_password()}})

    refute get_session(blocked, :user_token)
    assert Phoenix.Flash.get(blocked.assigns.flash, :error) =~ "try again later"
  end

  test "an anonymous caller cannot call the factor verification endpoint", %{conn: conn} do
    conn = post(conn, ~p"/users/verify-mfa", %{user: %{totp_code: "123456"}})
    assert redirected_to(conn) == ~p"/users/log-in"
    refute get_session(conn, :user_token)
  end

  test "factor verification returns to access only with recent password assurance", %{conn: conn} do
    for {method, age, expected} <- [
          {"password", 0, "/access"},
          {"password", -601, "/access"},
          {"magic_link", 0, IxwayWeb.UserAuth.login_path("/access")}
        ] do
      user = user_fixture(%{role: "owner"})
      secret = :crypto.strong_rand_bytes(20)
      user = Repo.update!(Ecto.Changeset.change(user, totp_secret: MFA.encrypt(secret, user.id)))
      signed_in = log_in_user(conn, user)
      token = get_session(signed_in, :user_token)

      Repo.update_all(from(t in UserToken, where: t.token == ^token),
        set: [
          authenticated_method: method,
          authenticated_at: DateTime.add(DateTime.utc_now(:second), age)
        ]
      )

      verified =
        post(signed_in, ~p"/users/verify-mfa", %{
          user: %{totp_code: MFA.code(secret), return_to: "/access"}
        })

      assert redirected_to(verified) == expected
      {current, _} = Accounts.get_user_by_session_token(get_session(verified, :user_token))
      assert Access.allowed?(Scope.for_user(current), :access_manage) == (expected == "/access")
    end
  end

  test "factor verification refuses an external return destination", %{conn: conn} do
    user = user_fixture(%{role: "owner"})
    secret = :crypto.strong_rand_bytes(20)
    user = Repo.update!(Ecto.Changeset.change(user, totp_secret: MFA.encrypt(secret, user.id)))

    verified =
      conn
      |> log_in_user(user)
      |> post(~p"/users/verify-mfa", %{
        user: %{totp_code: MFA.code(secret), return_to: "//attacker.example"}
      })

    assert redirected_to(verified) == ~p"/users/security"
  end

  test "malformed email, password and factor shapes cannot authenticate or crash", %{conn: conn} do
    for user <- [%{email: nil, password: nil}, %{email: ["wrong"], password: %{}}, %{token: []}] do
      rejected = post(conn, ~p"/users/log-in", %{user: user})
      refute get_session(rejected, :user_token)
      assert redirected_to(rejected) == ~p"/users/log-in"
    end

    user = user_fixture()
    logged_in = log_in_user(conn, user)
    rejected = post(logged_in, ~p"/users/verify-mfa", %{user: nil})
    assert redirected_to(rejected) == ~p"/users/security"
  end

  test "a session revoked between identity lookup and login cannot mint a replacement", %{
    conn: conn
  } do
    user = user_fixture()
    Repo.delete_all(from t in UserToken, where: t.user_id == ^user.id)
    conn = conn |> init_test_session(%{}) |> fetch_flash() |> IxwayWeb.UserAuth.log_in_user(user)
    refute get_session(conn, :user_token)
    assert redirected_to(conn) == ~p"/users/log-in"
  end

  test "a session revoked after identity lookup cannot change its password", %{conn: conn} do
    user = user_fixture()
    caller = Scope.for_user(user)
    Repo.delete_all(from t in UserToken, where: t.id == ^user.auth_session_id)
    conn = conn |> init_test_session(%{}) |> fetch_flash() |> assign(:current_scope, caller)

    denied =
      IxwayWeb.UserSessionController.update_password(conn, %{
        "user" => %{
          "password" => "new valid password",
          "password_confirmation" => "new valid password"
        }
      })

    assert redirected_to(denied) == ~p"/users/log-in"
    refute Accounts.get_user_by_email_and_password(user.email, "new valid password")
  end

  test "malformed password updates return validation feedback without changing credentials", %{
    conn: conn
  } do
    user = user_fixture() |> set_password()

    for params <- [
          %{},
          %{user: nil},
          %{user: %{password: ["bad"]}},
          %{user: %{password: "short"}}
        ] do
      denied = conn |> log_in_user(user) |> post(~p"/users/update-password", params)
      assert redirected_to(denied) == ~p"/users/settings"
      assert Accounts.get_user_by_email_and_password(user.email, valid_user_password())
    end
  end

  test "enrolled-factor password changes finish successfully, revoke every old token and require fresh MFA",
       %{conn: conn} do
    user = user_fixture() |> set_password()
    secret = :crypto.strong_rand_bytes(20)
    Repo.update!(Ecto.Changeset.change(user, totp_secret: MFA.encrypt(secret, user.id)))

    signed_in =
      post(conn, ~p"/users/log-in", %{
        user: %{email: user.email, password: valid_user_password(), totp_code: MFA.code(secret)}
      })

    old_session = get_session(signed_in, :user_token)
    {signed_in_user, _} = Accounts.get_user_by_session_token(old_session)
    {magic, _} = generate_user_magic_link_token(signed_in_user)
    raw_proof = :crypto.strong_rand_bytes(32)

    Repo.insert!(%UserToken{
      user_id: user.id,
      source_session_id: signed_in_user.auth_session_id,
      token: :crypto.hash(:sha256, raw_proof),
      context: "mfa_proof",
      authenticated_at: signed_in_user.authenticated_at,
      authenticated_method: signed_in_user.authenticated_method,
      mfa_verified_at: signed_in_user.mfa_verified_at
    })

    replacement = "replacement password for MFA"

    changed =
      post(signed_in, ~p"/users/update-password", %{
        user: %{
          current_password: valid_user_password(),
          password: replacement,
          password_confirmation: replacement
        }
      })

    assert redirected_to(changed) == ~p"/users/log-in"
    assert Phoenix.Flash.get(changed.assigns.flash, :info) =~ "Password updated successfully"
    refute Phoenix.Flash.get(changed.assigns.flash, :error)
    refute get_session(changed, :user_token)
    refute Repo.exists?(from t in UserToken, where: t.user_id == ^user.id)
    refute Accounts.get_user_by_session_token(old_session)
    assert {:error, :not_found} = Accounts.login_user_by_magic_link(magic)
    refute Accounts.generate_user_session_token(%{signed_in_user | mfa_proof: raw_proof})

    current = Accounts.get_user!(user.id)
    assert Accounts.User.valid_password?(current, replacement)
    refute Accounts.User.valid_password?(current, valid_user_password())
    assert current.totp_secret

    missing_factor =
      post(conn, ~p"/users/log-in", %{user: %{email: user.email, password: replacement}})

    refute get_session(missing_factor, :user_token)

    next_step = max(div(System.system_time(:second), 30), current.totp_last_step + 1)

    new_login =
      post(conn, ~p"/users/log-in", %{
        user: %{
          email: user.email,
          password: replacement,
          totp_code: MFA.code(secret, next_step * 30)
        }
      })

    assert new_session = get_session(new_login, :user_token)
    {authenticated, _} = Accounts.get_user_by_session_token(new_session)
    assert Access.assured?(Scope.for_user(authenticated))
  end

  test "a password update inside an uncommitted outer transaction cannot claim success or issue a session",
       %{conn: conn} do
    user = user_fixture() |> set_password()
    source = Repo.get!(UserToken, user.auth_session_id)
    count_before = Repo.aggregate(UserToken, :count)

    caller =
      conn
      |> init_test_session(%{user_token: source.token})
      |> fetch_flash()
      |> assign(:current_scope, Scope.for_user(user))

    assert {:error, :forced_failure} =
             Repo.transact(fn ->
               denied =
                 IxwayWeb.UserSessionController.update_password(caller, %{
                   "user" => %{
                     "current_password" => valid_user_password(),
                     "password" => "uncommitted replacement password"
                   }
                 })

               assert redirected_to(denied) == ~p"/users/log-in"
               refute Phoenix.Flash.get(denied.assigns.flash, :info)
               assert Phoenix.Flash.get(denied.assigns.flash, :error) =~ "Sign in again"
               assert get_session(denied, :user_token) == source.token
               refute Repo.exists?(from t in UserToken, where: t.user_id == ^user.id)
               {:error, :forced_failure}
             end)

    assert Repo.aggregate(UserToken, :count) == count_before
    assert Accounts.get_user_by_session_token(source.token)
    assert Accounts.User.valid_password?(Accounts.get_user!(user.id), valid_user_password())

    refute Accounts.User.valid_password?(
             Accounts.get_user!(user.id),
             "uncommitted replacement password"
           )
  end

  test "missing and invalid CSRF tokens reject login, factor verification, password changes and logout",
       %{conn: conn} do
    user = user_fixture() |> set_password()
    secret = :crypto.strong_rand_bytes(20)
    user = Repo.update!(Ecto.Changeset.change(user, totp_secret: MFA.encrypt(secret, user.id)))
    authenticated = conn |> log_in_user(user) |> get(~p"/users/security")
    assert authenticated.assigns.current_scope.user.id == user.id
    session = get_session(authenticated, :user_token)
    sessions_before = Repo.aggregate(UserToken, :count)

    for csrf_params <- [%{}, %{"_csrf_token" => "invalid"}] do
      login_params = %{
        "user" => %{
          "email" => user.email,
          "password" => valid_user_password(),
          "totp_code" => MFA.code(secret)
        }
      }

      assert_error_sent 403, fn ->
        conn |> enforce_csrf() |> post(~p"/users/log-in", Map.merge(login_params, csrf_params))
      end

      assert_error_sent 403, fn ->
        authenticated
        |> enforce_csrf()
        |> post(
          ~p"/users/verify-mfa",
          Map.merge(%{"user" => %{"totp_code" => MFA.code(secret)}}, csrf_params)
        )
      end

      assert_error_sent 403, fn ->
        authenticated
        |> enforce_csrf()
        |> post(
          ~p"/users/update-password",
          Map.merge(%{"user" => %{"password" => "forged CSRF password"}}, csrf_params)
        )
      end

      assert_error_sent 403, fn ->
        authenticated |> enforce_csrf() |> delete(~p"/users/log-out", csrf_params)
      end
    end

    assert Accounts.get_user_by_session_token(session)
    assert Repo.aggregate(UserToken, :count) == sessions_before
    assert Accounts.User.valid_password?(Accounts.get_user!(user.id), valid_user_password())
    assert Accounts.get_user!(user.id).totp_last_step == nil
  end

  test "valid browser CSRF tokens allow login and logout through the same protected routes", %{
    conn: conn
  } do
    user = user_fixture() |> set_password()
    page = conn |> enforce_csrf() |> get(~p"/users/log-in")
    csrf = browser_csrf(page)

    signed_in =
      page
      |> enforce_csrf()
      |> post(~p"/users/log-in", %{
        "_csrf_token" => csrf,
        "user" => %{"email" => user.email, "password" => valid_user_password()}
      })

    assert token = get_session(signed_in, :user_token)
    security = signed_in |> enforce_csrf() |> get(~p"/users/security")

    signed_out =
      security
      |> enforce_csrf()
      |> delete(~p"/users/log-out", %{"_csrf_token" => browser_csrf(security)})

    assert redirected_to(signed_out) == ~p"/"
    refute get_session(signed_out, :user_token)
    refute Accounts.get_user_by_session_token(token)
  end

  test "a valid CSRF token from another browser session cannot change a password", %{conn: conn} do
    user = user_fixture() |> set_password()
    authenticated = conn |> log_in_user(user) |> get(~p"/users/security")
    foreign = build_conn() |> enforce_csrf() |> get(~p"/users/log-in")
    refute get_session(authenticated, :_csrf_token) == get_session(foreign, :_csrf_token)
    foreign_token = browser_csrf(foreign)

    assert_error_sent 403, fn ->
      authenticated
      |> enforce_csrf()
      |> post(~p"/users/update-password", %{
        "_csrf_token" => foreign_token,
        "user" => %{"password" => "cross-session CSRF password"}
      })
    end

    assert Accounts.User.valid_password?(Accounts.get_user!(user.id), valid_user_password())
    assert Accounts.get_user_by_session_token(get_session(authenticated, :user_token))
  end

  test "valid browser CSRF tokens allow factor enrollment and an enrolled password change", %{
    conn: conn
  } do
    user = user_fixture() |> set_password()
    page = conn |> enforce_csrf() |> get(~p"/users/log-in")

    signed_in =
      page
      |> enforce_csrf()
      |> post(~p"/users/log-in", %{
        "_csrf_token" => browser_csrf(page),
        "user" => %{"email" => user.email, "password" => valid_user_password()}
      })

    security = signed_in |> enforce_csrf() |> get(~p"/users/security")
    {primary, _} = Accounts.get_user_by_session_token(get_session(security, :user_token))

    assert {:ok, enrollment} =
             MFA.begin_enrollment(Scope.for_user(primary), valid_user_password())

    secret = Base.decode32!(enrollment.secret, padding: false)

    confirmed =
      security
      |> enforce_csrf()
      |> post(~p"/users/verify-mfa", %{
        "_csrf_token" => browser_csrf(security),
        "user" => %{"action" => "confirm_enrollment", "totp_code" => MFA.code(secret)}
      })

    assert session = get_session(confirmed, :user_token)
    {verified, _} = Accounts.get_user_by_session_token(session)
    assert Access.assured?(Scope.for_user(verified))
    settings = confirmed |> enforce_csrf() |> get(~p"/users/settings")

    changed =
      settings
      |> enforce_csrf()
      |> post(~p"/users/update-password", %{
        "_csrf_token" => browser_csrf(settings),
        "user" => %{
          "current_password" => valid_user_password(),
          "password" => "CSRF protected replacement",
          "password_confirmation" => "CSRF protected replacement"
        }
      })

    assert redirected_to(changed) == ~p"/users/log-in"
    refute get_session(changed, :user_token)
    assert Phoenix.Flash.get(changed.assigns.flash, :info) =~ "Password updated successfully"

    assert Accounts.User.valid_password?(
             Accounts.get_user!(user.id),
             "CSRF protected replacement"
           )

    assert Accounts.get_user!(user.id).totp_secret
  end

  test "Phoenix parameter filtering removes nested email, factor, proof, invitation and recovery values" do
    secrets =
      ~w(password totp_code totp_secret mfa_proof invitation_token recovery_code recovery_codes)

    params = %{
      "user" =>
        Map.new(secrets, &{&1, "private-" <> &1})
        |> Map.put("email", "private@example.com")
        |> Map.put("view", "compact")
    }

    filtered = Phoenix.Logger.filter_values(params)

    assert filtered["user"]["email"] == "[FILTERED]"
    assert filtered["user"]["view"] == "compact"
    assert Enum.all?(secrets, &(filtered["user"][&1] == "[FILTERED]"))
  end

  defp enforce_csrf(conn), do: conn |> recycle() |> put_private(:plug_skip_csrf_protection, false)

  defp browser_csrf(conn) do
    [token] =
      conn
      |> html_response(200)
      |> LazyHTML.from_document()
      |> LazyHTML.query("meta[name='csrf-token']")
      |> LazyHTML.attribute("content")

    token
  end
end
