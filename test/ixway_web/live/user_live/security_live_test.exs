defmodule IxwayWeb.UserLive.SecurityLiveTest do
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Accounts.{MFA, UserToken}
  alias Ixway.Repo
  alias IxwayWeb.UserLive.Security

  for role <- ~w(owner operator member) do
    @role role
    test "#{role} security page offers optional enrollment", %{conn: conn} do
      user = user_fixture(%{role: @role})
      {:ok, view, _html} = live(log_in_user(conn, user), ~p"/users/security")

      assert has_element?(view, "#authenticator-optional-assurance", "password sign-in")
      assert has_element?(view, "#authenticator-optional-assurance", "enrollment is optional")
      refute has_element?(view, "#authenticator-enrollment-required")
      refute has_element?(view, "#development-owner-assurance")
      assert has_element?(view, "section#account-security.ix-panel h2", "Account security")
      refute has_element?(view, "#account-security a", "Sign in again")

      view |> form("#begin-totp-form") |> render_submit()
      assert has_element?(view, "#totp-qr[src^='data:image/svg+xml;base64,']")
      assert has_element?(view, "#totp-manual:not([open]) code")
      assert has_element?(view, "#totp-enrollment a[href^='otpauth://totp/']")
      assert has_element?(view, "#totp-confirm[action='/users/verify-mfa']")
      assert Process.alive?(view.pid)
    end
  end

  test "an account with a password re-enters it to set up an authenticator", %{
    conn: conn
  } do
    user = user_fixture(%{email: "ops+setup@example.test"}) |> set_password()
    {:ok, view, _html} = live(log_in_user(conn, user), ~p"/users/security")

    assert has_element?(view, "#begin-totp-current-password")

    html =
      view
      |> form("#begin-totp-form", enroll: %{current_password: "not the password"})
      |> render_submit()

    assert html =~ "That is not your current password."
    refute has_element?(view, "#totp-enrollment")

    view
    |> form("#begin-totp-form", enroll: %{current_password: valid_user_password()})
    |> render_submit()

    enrollment = view |> element("#totp-enrollment") |> render() |> LazyHTML.from_fragment()
    [uri] = enrollment |> LazyHTML.query("a") |> LazyHTML.attribute("href")

    ["data:image/svg+xml;base64," <> svg] =
      enrollment |> LazyHTML.query("img") |> LazyHTML.attribute("src")

    assert URI.parse(uri).path == "/ixway:ops%2Bsetup%40example.test"

    expected = QQR.to_svg(uri, mode: :byte)
    assert :crypto.hash(:sha256, Base.decode64!(svg)) == :crypto.hash(:sha256, expected)
  end

  test "development owner notice explains optional enrollment and its strict transition" do
    html =
      render_component(&Security.assurance_notice/1,
        development_owner: true,
        has_authenticator: false
      )
      |> String.replace(~r/\s+/, " ")

    assert html =~ "Authenticator enrollment is optional"
    assert html =~ "require a password or email-link sign-in."
    assert html =~ "Once you enroll an authenticator, it is required at sign-in"
    assert html =~ "require a recent password sign-in and authenticator verification"
    assert html =~ "href=\"/configure/access\""
    refute html =~ "Password settings"
    assert html =~ "href=\"/users/log-in?return_to=%2Fusers%2Fsettings\""
    refute html =~ "authenticator-enrollment-required"
  end

  # ADR-0251: under sliding the window is idle time, under fixed it runs from sign-in.
  test "an enrolled factor always displays strict assurance even with the optional display flag" do
    html =
      render_component(&Security.assurance_notice/1,
        development_owner: true,
        has_authenticator: true
      )

    assert html =~ "privileged-assurance"
    assert html =~ "password sign-in and authenticator verification"
    refute html =~ "Authenticator enrollment is optional"
    refute html =~ "development-owner-assurance"
  end

  test "enrolled owner page retains verification and replacement controls", %{conn: conn} do
    user = user_fixture(%{role: "owner"})
    secret = :crypto.strong_rand_bytes(20)
    user = Repo.update!(Ecto.Changeset.change(user, totp_secret: MFA.encrypt(secret, user.id)))
    {:ok, view, _html} = live(log_in_user(conn, user), ~p"/users/security")

    assert has_element?(view, "#privileged-assurance", "password sign-in")
    assert has_element?(view, "#totp-verify[action='/users/verify-mfa']")
    assert has_element?(view, "#begin-totp")
    refute has_element?(view, "#authenticator-enrollment-required")
    refute has_element?(view, "#development-owner-assurance")
  end

  test "enrollment keeps the access destination through primary reauthentication", %{conn: conn} do
    user = user_fixture(%{role: "owner"})
    conn = log_in_user(conn, user)
    token = get_session(conn, :user_token)
    override_session_method(token, "legacy")
    {:ok, view, _html} = live(conn, ~p"/users/security?return_to=%2Fconfigure%2Faccess")

    assert has_element?(
             view,
             "a[href='/users/log-in?return_to=%2Fconfigure%2Faccess']",
             "Sign in again"
           )

    override_session_method(token, "password")
    view |> form("#begin-totp-form") |> render_submit()

    assert has_element?(
             view,
             "#totp-confirm input[name='user[return_to]'][value='/configure/access']"
           )
  end

  test "an enrolled account signs in with both factors before returning to access", %{conn: conn} do
    user = user_fixture(%{role: "owner"})
    secret = :crypto.strong_rand_bytes(20)
    user = Repo.update!(Ecto.Changeset.change(user, totp_secret: MFA.encrypt(secret, user.id)))

    conn = log_in_user(conn, user)
    override_session_method(get_session(conn, :user_token), "legacy")

    {:ok, view, _html} =
      live(conn, ~p"/users/security?return_to=%2Fconfigure%2Faccess")

    assert has_element?(
             view,
             "a[href='/users/log-in?return_to=%2Fconfigure%2Faccess']",
             "Sign in again"
           )

    assert has_element?(
             view,
             "#totp-verify input[name='user[return_to]'][value='/configure/access']"
           )
  end

  test "security return destinations refuse external and malformed paths", %{conn: conn} do
    conn = log_in_user(conn, user_fixture())

    for hint <- [
          "//attacker.example",
          "https://attacker.example",
          "/configure/access?untrusted=true"
        ] do
      {:ok, view, _html} = live(conn, ~p"/users/security?#{%{return_to: hint}}")
      refute has_element?(view, "#account-security a", "Sign in again")
      view |> form("#begin-totp-form") |> render_submit()
      refute has_element?(view, "input[name='user[return_to]']")
    end
  end

  test "an expired session returns to login before authenticator enrollment", %{conn: conn} do
    conn = log_in_user(conn, user_fixture(%{role: "owner"}))
    {:ok, view, _} = live(conn, ~p"/users/security")
    token = get_session(conn, :user_token)

    from(t in UserToken, where: t.token == ^token)
    |> Repo.update_all(set: [expires_at: DateTime.utc_now(:second)])

    assert {:error, {:redirect, %{to: "/users/log-in?resume=" <> _}}} =
             view |> form("#begin-totp-form") |> render_submit()

    refute Repo.exists?(from t in UserToken, where: t.context == "totp_enrollment")
  end
end
