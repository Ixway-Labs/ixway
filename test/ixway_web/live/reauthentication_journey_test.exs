defmodule IxwayWeb.ReauthenticationJourneyTest do
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest
  import IxwayWeb.ConfigureReview

  alias Ixway.{Access, Accounts, Repo}
  alias Ixway.Accounts.{MFA, Scope, UserToken}
  alias Ixway.Operator.{Setting, Settings, SettingsCache}
  alias IxwayWeb.UserAuth

  test "an unenrolled owner signs in with a password and saves a protected setting", %{conn: conn} do
    owner = user_fixture(%{role: "owner"}) |> set_password()
    key = "query.prose_visible"
    table = SettingsCache.table()
    cached = :ets.lookup(table, key)

    on_exit(fn ->
      :ets.delete(table, key)
      Enum.each(cached, &:ets.insert(table, &1))
    end)

    assert {:ok, _} = Settings.put(key, true)

    login =
      post(conn, ~p"/users/log-in",
        user: %{
          email: owner.email,
          password: valid_user_password(),
          return_to: "/configure/data"
        }
      )

    assert redirected_to(login) == "/configure/data"
    {current, _} = Accounts.get_user_by_session_token(get_session(login, :user_token))
    assert Access.allowed?(Scope.for_user(current), :operator_manage)
    refute current.mfa_verified_at
    refute current.totp_secret
    {:ok, settings, _} = live(login, redirected_to(login))
    refute has_element?(settings, "#settings-reauthenticate")

    settings
    |> form("#setting-query-prose_visible", setting: %{value: "false"})
    |> render_submit()

    save_review(settings)

    assert Repo.get!(Setting, key).value == %{"value" => false}
  end

  test "email and TOTP explain the required password refresh instead of returning to locked settings",
       %{conn: conn} do
    owner = user_fixture(%{role: "owner"}) |> set_password()
    secret = :crypto.strong_rand_bytes(20)
    owner = Repo.update!(Ecto.Changeset.change(owner, totp_secret: MFA.encrypt(secret, owner.id)))
    {magic, _} = generate_user_magic_link_token(owner)

    login =
      post(conn, ~p"/users/log-in",
        user: %{
          token: magic,
          totp_code: MFA.code(secret),
          return_to: "/configure/providers"
        }
      )

    assert redirected_to(login) == UserAuth.login_path("/configure/providers")
    assert Phoenix.Flash.get(login.assigns.flash, :error) =~ "password"
    {current, _} = Accounts.get_user_by_session_token(get_session(login, :user_token))
    assert current.authenticated_method == "magic_link"
    refute Access.allowed?(Scope.for_user(current), :operator_manage)

    password =
      post(login, ~p"/users/log-in",
        user: %{
          email: owner.email,
          password: valid_user_password(),
          totp_code: MFA.code(secret, System.system_time(:second) + 30),
          return_to: "/configure/providers"
        }
      )

    assert redirected_to(password) == "/configure/providers"
    {:ok, settings, _} = live(password, "/configure/providers")
    refute has_element?(settings, "#settings-reauthenticate")
  end

  test "failed authenticator verification retains the originating settings destination", %{
    conn: conn
  } do
    owner = user_fixture(%{role: "owner"}) |> set_password()
    secret = :crypto.strong_rand_bytes(20)
    owner = Repo.update!(Ecto.Changeset.change(owner, totp_secret: MFA.encrypt(secret, owner.id)))
    conn = log_in_user(conn, owner)

    failed =
      post(conn, ~p"/users/verify-mfa",
        user: %{totp_code: "wrong", return_to: "/configure/providers"}
      )

    assert redirected_to(failed) == UserAuth.security_path("/configure/providers")
    {:ok, security, _} = live(failed, redirected_to(failed))

    assert has_element?(
             security,
             "#totp-verify input[name='user[return_to]'][value='/configure/providers']"
           )

    verified =
      post(failed, ~p"/users/verify-mfa",
        user: %{totp_code: MFA.code(secret), return_to: "/configure/providers"}
      )

    assert redirected_to(verified) == "/configure/providers"
  end

  test "expired authentication offers a password sign-in with optional enrollment", %{conn: conn} do
    owner = user_fixture(%{role: "owner"}) |> set_password()

    login =
      post(conn, ~p"/users/log-in", user: %{email: owner.email, password: valid_user_password()})

    token = get_session(login, :user_token)

    Repo.update_all(from(t in UserToken, where: t.token == ^token),
      set: [authenticated_method: "legacy", mfa_verified_at: nil]
    )

    {:ok, settings, _} = live(login, "/configure/providers")

    assert has_element?(settings, "#settings-reauthenticate", "Authenticator setup is optional")

    assert has_element?(
             settings,
             "#settings-reauthenticate a[href='/users/log-in?return_to=%2Fconfigure%2Fproviders']"
           )
  end

  test "an email-only account sets its first password and resumes protected settings", %{
    conn: conn
  } do
    updated = set_first_password(conn, "/configure/providers")
    assert redirected_to(updated) == "/configure/providers"
    {current, _} = Accounts.get_user_by_session_token(get_session(updated, :user_token))
    assert current.authenticated_method == "password"
    assert Access.allowed?(Scope.for_user(current), :operator_manage)
    refute current.totp_secret
    {:ok, settings, _} = live(updated, redirected_to(updated))
    refute has_element?(settings, "#settings-reauthenticate")
  end

  test "email sign-in keeps the exact provider tab through required password and MFA enrollment",
       %{conn: conn} do
    require_mfa()
    owner = user_fixture(%{role: "owner"}) |> set_password()
    target = "/configure/providers?tab=cloud"
    {magic, _} = generate_user_magic_link_token(owner)

    login = post(conn, ~p"/users/log-in", user: %{token: magic, return_to: target})
    {email_user, _} = Accounts.get_user_by_session_token(get_session(login, :user_token))
    assert Accounts.recent_authentication?(email_user)
    refute Access.assured?(Scope.for_user(email_user))
    assert redirected_to(login) == UserAuth.login_path(target)
    {:ok, prompt, _} = live(login, redirected_to(login))
    assert has_element?(prompt, "#login_form_password")
    refute has_element?(prompt, "#login_form_magic")

    password =
      post(login, ~p"/users/log-in",
        user: %{email: owner.email, password: valid_user_password(), return_to: target}
      )

    assert_enrollment_returns_to(password, target)
  end

  test "a fresh email login with no password goes through password setup before required enrollment",
       %{conn: conn} do
    require_mfa()
    target = "/configure/providers?tab=cloud"
    conn |> set_first_password(target) |> assert_enrollment_returns_to(target)
  end

  test "a password refresh changes the browser session reference without refreshing old authority",
       %{conn: conn} do
    owner = user_fixture(%{role: "owner"}) |> set_password()

    old =
      post(conn, ~p"/users/log-in", user: %{email: owner.email, password: valid_user_password()})

    token = get_session(old, :user_token)

    Repo.update_all(from(t in UserToken, where: t.token == ^token),
      set: [authenticated_method: "legacy", mfa_verified_at: nil]
    )

    {expired, _} = Accounts.get_user_by_session_token(token)
    old_marker = UserAuth.browser_session_id(Scope.for_user(expired))
    old_page = get(old, "/configure/providers")

    assert LazyHTML.from_document(html_response(old_page, 200))
           |> LazyHTML.query("meta[name='ixway-session']")
           |> LazyHTML.attribute("content") == [old_marker]

    fresh =
      post(old, ~p"/users/log-in", user: %{email: owner.email, password: valid_user_password()})

    {current, _} = Accounts.get_user_by_session_token(get_session(fresh, :user_token))
    fresh_marker = UserAuth.browser_session_id(Scope.for_user(current))
    assert fresh_marker != old_marker
    assert fresh_marker != current.auth_session_id
    assert Accounts.recent_authentication?(current)
    refute Accounts.recent_authentication?(expired)
    fresh_page = get(fresh, "/configure/providers")

    assert LazyHTML.from_document(html_response(fresh_page, 200))
           |> LazyHTML.query("meta[name='ixway-session']")
           |> LazyHTML.attribute("content") == [fresh_marker]
  end

  test "personal and operator queue verification retains the selected submission" do
    id = Ecto.UUID.generate()

    for board <- ~w(/me/jobs /workload/jobs /gateway/queue) do
      selected = "#{board}?batch=#{id}"
      assert UserAuth.privileged_return_to?(selected)
      assert UserAuth.safe_return_to(selected) == selected
      refute UserAuth.safe_return_to(selected <> "&extra=1")
    end
  end

  test "nested setup hints reject external, repeated and recursively nested destinations" do
    for path <- [
          "/users/security?return_to=https%3A%2F%2Fattacker.example",
          "/users/settings?return_to=%2Fsettings&return_to=%2Faccess",
          "/users/security?return_to=%2Fusers%2Fsecurity%3Freturn_to%3D%252Fsettings",
          "/users/settings?return_to=%2Fsettings%3Fsection%3Dunknown"
        ] do
      refute UserAuth.safe_return_to(path)
    end

    destination = "/configure/organization?codex_account=22222222-2222-4222-8222-222222222222"

    assert UserAuth.safe_return_to(UserAuth.security_path(destination)) ==
             UserAuth.security_path(destination)

    assert UserAuth.safe_return_to(UserAuth.account_settings_path(destination)) ==
             UserAuth.account_settings_path(destination)
  end

  defp require_mfa do
    key = "security.require_mfa_for_authority_roles"
    cached = :ets.lookup(SettingsCache.table(), key)

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), key)
      Enum.each(cached, &:ets.insert(SettingsCache.table(), &1))
    end)

    assert {:ok, _} = Settings.put(key, true)
  end

  defp set_first_password(conn, target) do
    owner = user_fixture(%{role: "owner"})
    {magic, _} = generate_user_magic_link_token(owner)

    login =
      post(conn, ~p"/users/log-in", user: %{token: magic, return_to: target})

    assert redirected_to(login) == UserAuth.account_settings_path(target)
    {:ok, settings, _} = live(login, redirected_to(login))

    assert has_element?(
             settings,
             "#password_form input[name='user[return_to]'][value='#{target}']"
           )

    submission =
      form(settings, "#password_form",
        user: %{password: valid_user_password(), password_confirmation: valid_user_password()}
      )

    render_submit(submission)
    follow_trigger_action(form(settings, "#password_form"), login)
  end

  defp assert_enrollment_returns_to(password, target) do
    assert redirected_to(password) == UserAuth.security_path(target)
    {:ok, enrollment, _} = live(password, redirected_to(password))

    assert has_element?(
             enrollment,
             "#authenticator-required-assurance",
             "Your recent sign-in is confirmed"
           )

    refute has_element?(enrollment, "#account-security a", "Sign in again")

    enrollment
    |> form("#begin-totp-form", enroll: %{current_password: valid_user_password()})
    |> render_submit()

    secret =
      enrollment
      |> element("#totp-enrollment code")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.trim()
      |> Base.decode32!(padding: false)

    assert has_element?(
             enrollment,
             "#totp-confirm input[name='user[return_to]'][value='#{target}']"
           )

    verified =
      enrollment
      |> form("#totp-confirm",
        user: %{action: "confirm_enrollment", return_to: target, totp_code: MFA.code(secret)}
      )
      |> submit_form(password)

    assert redirected_to(verified) == target
    {authorized, _} = Accounts.get_user_by_session_token(get_session(verified, :user_token))
    assert Access.assured?(Scope.for_user(authorized))
    {:ok, providers, _} = live(verified, target)
    refute has_element?(providers, "#settings-reauthenticate")
  end
end
