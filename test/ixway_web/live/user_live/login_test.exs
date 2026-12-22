defmodule IxwayWeb.UserLive.LoginTest do
  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Ixway.AccountsFixtures

  alias Ixway.{Access, Accounts, Repo}
  alias Ixway.Accounts.{Assurance, MFA, Scope}
  alias IxwayWeb.UserAuth
  alias IxwayWeb.UserLive.Login

  describe "login page" do
    test "continuing an existing session uses that role's current home", %{conn: conn} do
      for {role, path} <- [{"owner", "/me"}, {"member", "/me"}] do
        user = user_fixture(%{role: role})
        {:ok, view, _} = live(log_in_user(conn, user), "/users/log-in")
        assert has_element?(view, "#reauth-return[href='#{path}']", "Return to overview")
      end
    end

    test "an anonymous privileged login does not promise authenticated browsing", %{conn: conn} do
      {:ok, view, html} = live(conn, UserAuth.login_path("/settings"))
      assert has_element?(view, "#reauth-explanation")
      refute has_element?(view, "#reauth-return")
      refute html =~ "keep browsing without signing in again"
    end

    test "managed Cloud login links to registration at the configured origin", %{conn: conn} do
      previous_mode = Application.get_env(:ixway, Ixway.Installation)
      previous_navigation = Application.get_env(:ixway, Ixway.Management.Navigation)

      on_exit(fn ->
        Application.put_env(:ixway, Ixway.Installation, previous_mode || [])
        Application.put_env(:ixway, Ixway.Management.Navigation, previous_navigation || [])
      end)

      Application.put_env(:ixway, Ixway.Installation, mode: :managed)

      Application.put_env(:ixway, Ixway.Management.Navigation,
        registration_origin: "https://cloud.example.invalid"
      )

      {:ok, view, _} = live(conn, "/users/log-in")

      assert has_element?(
               view,
               ~s(a[href="https://cloud.example.invalid/register"]),
               "Register for an Ixway account now!"
             )
    end

    test "renders login page", %{conn: conn} do
      {:ok, lv, html} = live(conn, ~p"/users/log-in")

      assert html =~ "Log in"
      assert html =~ "Accept it"
      assert html =~ "Send magic link"
      refute has_element?(lv, "#password-login-note, input[autocomplete=one-time-code]")
    end
  end

  describe "user login - magic link" do
    test "a settings return hint survives email delivery, preview and native magic login", %{
      conn: conn
    } do
      user = user_fixture()
      Swoosh.TestAssertions.set_swoosh_global()
      {:ok, lv, _html} = live(conn, UserAuth.login_path("/settings"))

      {:ok, _login, _html} =
        render_submit(lv, "submit_magic", %{
          "user" => %{"email" => user.email, "return_to" => "//attacker.example"}
        })
        |> follow_redirect(conn, UserAuth.login_path("/settings"))

      assert_receive {:email, %{subject: "Log in instructions", text_body: body}}
      [email_url] = Regex.run(~r{https?://[^\s]+}, body)
      uri = URI.parse(email_url)
      assert URI.decode_query(uri.query) == %{"return_to" => "/settings"}
      token = Path.basename(uri.path)

      {:ok, confirmation, _html} = live(build_conn(), uri.path <> "?" <> uri.query)
      assert Accounts.get_user_by_magic_link_token(token)
      assert has_element?(confirmation, ~s(input[name="user[return_to]"][value="/settings"]))
      submission = form(confirmation, "#login_form")
      render_submit(submission)
      logged_in = follow_trigger_action(submission, build_conn())

      assert redirected_to(logged_in) == UserAuth.account_settings_path("/settings")

      assert {current, _} =
               Accounts.get_user_by_session_token(get_session(logged_in, :user_token))

      assert current.authenticated_method == "magic_link"
      assert is_nil(current.mfa_verified_at)
      assert current.role == user.role
      assert {:error, :not_found} = Accounts.login_user_by_magic_link(token)
    end

    test "sends magic link email when user exists", %{conn: conn} do
      user = user_fixture()

      {:ok, lv, _html} = live(conn, ~p"/users/log-in")

      {:ok, _lv, html} =
        form(lv, "#login_form_magic", user: %{email: user.email})
        |> render_submit()
        |> follow_redirect(conn, ~p"/users/log-in")

      assert html =~ "If your email is in our system"

      assert Ixway.Repo.get_by!(Ixway.Accounts.UserToken, user_id: user.id, context: "login").context ==
               "login"
    end

    test "does not disclose if user is registered", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/users/log-in")

      {:ok, _lv, html} =
        form(lv, "#login_form_magic", user: %{email: "idonotexist@example.com"})
        |> render_submit()
        |> follow_redirect(conn, ~p"/users/log-in")

      assert html =~ "If your email is in our system"
    end

    test "malformed email-login callbacks preserve the neutral response", %{conn: conn} do
      for params <- [%{}, %{"user" => nil}, %{"user" => []}] do
        {:ok, view, _html} = live(conn, ~p"/users/log-in")

        {:ok, _view, html} =
          render_submit(view, "submit_magic", params)
          |> follow_redirect(conn, ~p"/users/log-in")

        assert html =~ "If your email is in our system"
      end
    end
  end

  describe "user login - password" do
    test "the native password form carries its validated settings destination", %{conn: conn} do
      user = user_fixture() |> set_password()
      {:ok, lv, _html} = live(conn, UserAuth.login_path("/settings"))

      assert has_element?(
               lv,
               ~s(#login_form_password input[name="user[return_to]"][value="/settings"])
             )

      submission =
        form(lv, "#login_form_password",
          user: %{email: user.email, password: valid_user_password()}
        )

      render_submit(submission)

      {_, _, native_fields} =
        Phoenix.LiveViewTest.__render_trigger_submit__(
          form(lv, "#login_form_password"),
          :follow_trigger_action,
          "phx-trigger-action",
          "Expected password login to trigger an HTTP submission"
        )

      assert native_fields["user"]["return_to"] == "/settings"

      native_fields =
        update_in(native_fields, ["user"], fn fields ->
          Map.merge(fields, %{"email" => user.email, "password" => valid_user_password()})
        end)

      logged_in = follow_trigger_action(form(lv, "#login_form_password", native_fields), conn)
      assert get_session(logged_in, :user_token)
      assert redirected_to(logged_in) == "/settings"
    end

    test "invalid hints are not rendered into login forms", %{conn: conn} do
      for hint <- ["//attacker.example", "%2Fsettings", %{"path" => "/settings"}] do
        {:ok, view, _html} = live(conn, ~p"/users/log-in?#{%{return_to: hint}}")
        refute has_element?(view, ~s(input[name="user[return_to]"]))
        assert Process.alive?(view.pid)
      end
    end

    test "invalid hints cannot erase a safe session return destination", %{conn: conn} do
      conn = init_test_session(conn, user_return_to: "/settings")
      {:ok, view, _html} = live(conn, ~p"/users/log-in?#{%{return_to: "//attacker.example"}}")

      assert has_element?(
               view,
               ~s(#login_form_password input[name="user[return_to]"][value="/settings"])
             )
    end

    test "redirects if user logs in with valid credentials", %{conn: conn} do
      user = user_fixture() |> set_password()

      {:ok, lv, _html} = live(conn, ~p"/users/log-in")

      form =
        form(lv, "#login_form_password",
          user: %{email: user.email, password: valid_user_password(), remember_me: true}
        )

      conn = submit_form(form, conn)

      assert redirected_to(conn) == ~p"/me"
    end

    test "redirects to login page with a flash error if credentials are invalid", %{
      conn: conn
    } do
      {:ok, lv, _html} = live(conn, ~p"/users/log-in")

      form =
        form(lv, "#login_form_password", user: %{email: "test@example.com", password: "123456"})

      render_submit(form, %{user: %{remember_me: true}})

      conn = follow_trigger_action(form, conn)
      assert Phoenix.Flash.get(conn.assigns.flash, :error) == "Invalid email or password"
      assert redirected_to(conn) == ~p"/users/log-in"
    end
  end

  describe "login navigation" do
    test "redirects to registration page when the Register button is clicked", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/users/log-in")

      {:ok, _login_live, login_html} =
        lv
        |> element("main a", "Accept it")
        |> render_click()
        |> follow_redirect(conn, ~p"/users/register")

      assert login_html =~ "Accept your invitation"
    end
  end

  describe "re-authentication (sudo mode)" do
    setup %{conn: conn} do
      user = user_fixture()
      %{user: user, conn: log_in_user(conn, user)}
    end

    test "prefills an editable email in both reauthentication forms", %{conn: conn, user: user} do
      {:ok, lv, html} = live(conn, ~p"/users/log-in")

      assert html =~ "Some changes need a recent login."
      assert html =~ "keep browsing without signing in again"
      refute html =~ "return to your account settings"
      refute html =~ "Register"
      assert html =~ "Send magic link"

      assert html =~
               ~s(<input type="email" name="user[email]" id="login_form_magic_email" value="#{user.email}")

      for form_id <- ~w(login_form_magic login_form_password) do
        assert has_element?(lv, ~s(##{form_id} input[type="email"][value="#{user.email}"]))
        refute has_element?(lv, "##{form_id} input[type='email'][readonly]")
        refute has_element?(lv, "##{form_id} input[type='email'][disabled]")
      end
    end

    test "an edited password-login email switches accounts without retaining old authority", %{
      conn: conn,
      user: original
    } do
      target = user_fixture(%{role: "member"}) |> set_password()
      {:ok, lv, _html} = live(conn, UserAuth.login_path("/users/settings"))

      submission =
        form(lv, "#login_form_password",
          user: %{
            email: target.email,
            password: valid_user_password(),
            return_to: "/users/settings"
          }
        )

      render_submit(submission)
      logged_in = follow_trigger_action(submission, conn)
      assert redirected_to(logged_in) == "/users/settings"
      {current, _} = Accounts.get_user_by_session_token(get_session(logged_in, :user_token))
      assert current.id == target.id
      assert current.id != original.id
      assert current.role == "member"
      assert current.authenticated_method == "password"
      assert is_nil(current.mfa_verified_at)
      refute Access.allowed?(Scope.for_user(current), :operator_manage)
    end

    test "a settings email link resumes this same account with editable settings", %{
      conn: conn,
      user: user
    } do
      override_session_method(get_session(conn, :user_token), "legacy")
      Swoosh.TestAssertions.set_swoosh_global()
      {:ok, settings, _} = live(conn, ~p"/users/settings")
      assert has_element?(settings, "#password-submit[disabled]")

      path =
        settings
        |> element("#account-settings-sign-in")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("href")
        |> hd()

      {:ok, login, _} = live(conn, path)
      login |> form("#login_form_magic", user: %{email: user.email}) |> render_submit()
      assert_receive {:email, %{subject: "Log in instructions", text_body: body}}
      [url] = Regex.run(~r{https?://[^\s]+}, body)
      uri = URI.parse(url)
      {:ok, confirm, _} = live(conn, uri.path <> "?" <> uri.query)
      assert has_element?(confirm, "#login_form[phx-trigger-action]")
      completed = confirm |> form("#login_form") |> follow_trigger_action(conn)
      assert redirected_to(completed) == "/users/settings"
      {:ok, unlocked, _} = live(recycle(completed), ~p"/users/settings")
      assert has_element?(unlocked, "#password-submit:not([disabled])")
      refute has_element?(unlocked, "#account-settings-reauthenticate")
      refute has_element?(unlocked, "#account-security a", "Sign in again")
    end

    test "an edited email-link address delivers and signs in as the selected account", %{
      conn: conn,
      user: original
    } do
      target = user_fixture(%{role: "member"})
      Swoosh.TestAssertions.set_swoosh_global()
      {:ok, lv, _html} = live(conn, UserAuth.login_path("/users/settings"))

      form(lv, "#login_form_magic", user: %{email: target.email}) |> render_submit()
      assert_receive {:email, %{subject: "Log in instructions", to: recipients, text_body: body}}
      assert recipients == [{"", target.email}]
      [email_url] = Regex.run(~r{https?://[^\s]+}, body)
      uri = URI.parse(email_url)
      assert URI.decode_query(uri.query) == %{"return_to" => "/users/settings"}
      {:ok, confirmation, _html} = live(conn, uri.path <> "?" <> uri.query)
      submission = form(confirmation, "#login_form")
      render_submit(submission)
      logged_in = follow_trigger_action(submission, conn)
      assert redirected_to(logged_in) == "/users/settings"
      {current, _} = Accounts.get_user_by_session_token(get_session(logged_in, :user_token))
      assert current.id == target.id
      assert current.id != original.id
      assert current.role == "member"
      assert current.authenticated_method == "magic_link"
      assert is_nil(current.mfa_verified_at)
      refute Access.allowed?(Scope.for_user(current), :operator_manage)
    end

    test "changing the email still requires the selected account's enrolled authenticator", %{
      conn: conn,
      user: original
    } do
      target = user_fixture(%{role: "member"}) |> set_password()
      secret = :crypto.strong_rand_bytes(20)

      target =
        Repo.update!(Ecto.Changeset.change(target, totp_secret: MFA.encrypt(secret, target.id)))

      {:ok, lv, _html} = live(conn, UserAuth.login_path("/users/settings"))

      submission =
        form(lv, "#login_form_password",
          user: %{
            email: target.email,
            password: valid_user_password(),
            return_to: "/users/settings"
          }
        )

      render_submit(submission)
      pending = follow_trigger_action(submission, conn)
      assert redirected_to(pending) == "/users/log-in/authenticator"
      {unchanged, _} = Accounts.get_user_by_session_token(get_session(pending, :user_token))
      assert unchanged.id == original.id

      {:ok, challenge, _} = live(pending, "/users/log-in/authenticator")

      logged_in =
        challenge
        |> form("#login-mfa-form", user: %{totp_code: MFA.code(secret)})
        |> submit_form(pending)

      assert redirected_to(logged_in) == "/users/settings"
      {current, _} = Accounts.get_user_by_session_token(get_session(logged_in, :user_token))
      assert current.id == target.id
      assert current.mfa_verified_at
      assert current.role == "member"
      refute Access.allowed?(Scope.for_user(current), :operator_manage)
    end

    test "account-specific copy is shown only for an actual account settings destination", %{
      conn: conn
    } do
      {:ok, view, html} = live(conn, UserAuth.login_path("/users/settings"))
      assert html =~ "Sign in with your password or email link"
      assert html =~ "return to your account settings"

      assert has_element?(
               view,
               ~s(#reauth-return[href="/users/settings"]),
               "Return to account settings"
             )

      {:ok, view, html} = live(conn, UserAuth.login_path("/settings"))
      refute html =~ "Sign in with your password or email link"
      refute html =~ "return to your account settings"
      assert has_element?(view, ~s(#reauth-return[href="/settings"]), "Return to settings")
    end

    test "privileged destinations explain password assurance and retain optional enrollment choices",
         %{
           conn: conn
         } do
      for path <- ~w(/settings /access /connect) do
        {:ok, view, html} = live(conn, UserAuth.login_path(path))

        assert html =~ "need a recent password sign-in."
        assert html =~ "Authenticator setup is optional"
        refute html =~ "Changes on this development instance"

        assert has_element?(
                 view,
                 ~s(#reauth-security[href="#{UserAuth.security_path(path)}"]),
                 "authenticator or password"
               )

        assert has_element?(view, "#login_form_magic button", "Send magic link")
        assert has_element?(view, "#login_form_password")
        assert has_element?(view, ~s(#reauth-return[href="#{path}"]))
      end
    end

    test "an unenrolled owner receives password guidance with optional enrollment", %{
      conn: conn
    } do
      owner = user_fixture(%{role: "owner"})
      assert is_nil(owner.totp_secret)
      refute Ixway.Access.development_owner?(Scope.for_user(owner))
      {:ok, view, html} = live(log_in_user(conn, owner), UserAuth.login_path("/settings"))

      assert html =~ "need a recent password sign-in."
      assert html =~ "Authenticator setup is optional"
      assert has_element?(view, "#reauth-security", "Account security")
      refute html =~ "Changes on this development instance"
    end

    test "privileged copy distinguishes development email assurance, password and enrolled MFA" do
      owner = user_fixture(%{role: "owner"})
      scope = Scope.for_user(owner)

      development =
        render_component(&Login.privileged_reauthentication_notice/1,
          development_owner: Assurance.development_owner?(scope, :dev)
        )

      assert development =~ "recent password or email-link sign-in"
      refute development =~ "Log in with your password and authenticator code"

      enrolled = %{scope | user: %{scope.user | totp_secret: "synthetic-enrolled-secret"}}

      for {current, environment} <- [{scope, :prod}, {scope, :test}, {enrolled, :dev}] do
        strict =
          render_component(&Login.privileged_reauthentication_notice/1,
            development_owner: Assurance.development_owner?(current, environment),
            has_authenticator: not is_nil(current.user.totp_secret)
          )

        if current.user.totp_secret do
          assert strict =~ "password sign-in and authenticator verification"
        else
          assert strict =~ "Authenticator setup is optional"
        end

        refute strict =~ "Changes on this development instance"
      end
    end
  end
end
