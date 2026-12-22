defmodule IxwayWeb.UserLive.SettingsTest do
  use IxwayWeb.ConnCase, async: true

  import Ecto.Query
  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Accounts
  alias Ixway.Accounts.{User, UserToken}
  alias Ixway.Repo

  describe "Settings page" do
    test "renders settings page", %{conn: conn} do
      {:ok, lv, html} =
        conn
        |> log_in_user(user_fixture())
        |> live(~p"/users/settings")

      assert html =~ "Change Email"
      assert html =~ "Save Password"
      assert page_title(lv) == "Account settings · ixway"
      assert has_element?(lv, "#account-settings.max-w-3xl")
      assert has_element?(lv, "#account-email-panel.rounded-box")
      assert has_element?(lv, "#account-password-panel.rounded-box")
      assert has_element?(lv, "#account-security #begin-totp-form")
      assert has_element?(lv, "label[for='user_email']", "Email")
      assert has_element?(lv, "label[for='user_password']", "New password")
      refute has_element?(lv, "#email-submit[disabled]")
      refute has_element?(lv, "#password-submit[disabled]")
      refute has_element?(lv, "#account-settings-reauthenticate")
    end

    test "redirects if user is not logged in", %{conn: conn} do
      assert {:error, redirect} = live(conn, ~p"/users/settings")

      assert {:redirect, %{to: path, flash: flash}} = redirect
      assert path == ~p"/users/log-in"
      assert %{"error" => "You must log in to access this page."} = flash
    end

    test "a stale session can read settings and validate forms with disabled sensitive submits",
         %{conn: conn} do
      conn = log_in_user(conn, user_fixture())
      override_session_method(get_session(conn, :user_token), "legacy")
      {:ok, lv, _} = live(conn, ~p"/users/settings")

      assert has_element?(lv, "#account-settings-reauthenticate", "Sign in again")
      login_path = IxwayWeb.UserAuth.login_path("/users/settings")
      assert has_element?(lv, ~s(#account-settings-sign-in[href="#{login_path}"]))
      assert has_element?(lv, "#email-submit[disabled]")
      assert has_element?(lv, "#password-submit[disabled]")

      lv |> form("#email_form", user: %{email: "with spaces"}) |> render_change()
      assert has_element?(lv, "#email_form", "must have the @ sign and no spaces")

      lv
      |> form("#password_form",
        user: %{password: "too short", password_confirmation: "different"}
      )
      |> render_change()

      assert has_element?(lv, "#password_form", "should be at least 12 character(s)")
      refute has_element?(lv, "#password_form[phx-trigger-action]")
      assert Process.alive?(lv.pid)
    end
  end

  describe "current password re-entry" do
    test "an account with a password is asked for it before an email change", %{conn: conn} do
      user = user_fixture() |> set_password()
      {:ok, lv, _} = conn |> log_in_user(user) |> live(~p"/users/settings")

      assert has_element?(lv, "#email_form_current_password")
      assert has_element?(lv, "#password_form_current_password")

      html =
        lv
        |> form("#email_form",
          user: %{email: unique_user_email(), current_password: "not the password"}
        )
        |> render_submit()

      assert html =~ "is not valid"
      refute Repo.exists?(from t in UserToken, where: like(t.context, "change:%"))

      lv
      |> form("#email_form",
        user: %{email: unique_user_email(), current_password: valid_user_password()}
      )
      |> render_submit()

      assert Repo.exists?(from t in UserToken, where: like(t.context, "change:%"))
    end

    test "an account without a password is not asked for one", %{conn: conn} do
      {:ok, lv, _} = conn |> log_in_user(user_fixture()) |> live(~p"/users/settings")
      refute has_element?(lv, "#email_form_current_password")
      refute has_element?(lv, "#password_form_current_password")
    end
  end

  describe "current account-change authentication" do
    setup %{conn: conn} do
      user = user_fixture()
      %{conn: log_in_user(conn, user), user: user}
    end

    test "a refresh tick disables expired account changes without navigating away", ctx do
      {:ok, lv, _} = live(ctx.conn, ~p"/users/settings")
      assert :sys.get_state(lv.pid).socket.assigns.recent_authentication
      expire_session(ctx.conn)
      send(lv.pid, :account_settings_refresh)
      assert has_element?(lv, "#email-submit[disabled]")
      assert has_element?(lv, "#password-submit[disabled]")
      assert has_element?(lv, "#account-settings-reauthenticate")
      refute :sys.get_state(lv.pid).socket.assigns.recent_authentication
      assert Process.alive?(lv.pid)
    end

    test "an email submit after mounted-session expiry stays readable and issues no change capability",
         ctx do
      {:ok, lv, _} = live(ctx.conn, ~p"/users/settings")
      refute has_element?(lv, "#email-submit[disabled]")
      expire_session(ctx.conn)
      new_email = unique_user_email()

      result =
        render_submit(lv, "update_email", %{
          "user" => %{
            "email" => new_email,
            "authenticated_at" => DateTime.to_iso8601(DateTime.utc_now()),
            "authenticated_method" => "password"
          }
        })

      assert result =~ "Use your password or an email sign-in link"
      assert has_element?(lv, "#account-settings-reauthenticate")
      assert has_element?(lv, "#email-submit[disabled]")
      assert Repo.get!(User, ctx.user.id).email == ctx.user.email
      refute Repo.get_by(UserToken, user_id: ctx.user.id, context: "change:#{ctx.user.email}")
      refute has_element?(lv, "#password_form[phx-trigger-action]")
      assert Process.alive?(lv.pid)
    end

    test "a password submit after mounted-session expiry never triggers native submission or mutation",
         ctx do
      {:ok, lv, _} = live(ctx.conn, ~p"/users/settings")
      original_hash = Repo.get!(User, ctx.user.id).hashed_password
      expire_session(ctx.conn)

      result =
        render_submit(lv, "update_password", %{
          "user" => %{
            "password" => "rejected stale password",
            "password_confirmation" => "rejected stale password",
            "authenticated_at" => DateTime.to_iso8601(DateTime.utc_now()),
            "authenticated_method" => "password"
          }
        })

      assert result =~ "Use your password or an email sign-in link"
      assert has_element?(lv, "#password-submit[disabled]")
      refute has_element?(lv, "#password_form[phx-trigger-action]")
      refute :sys.get_state(lv.pid).socket.assigns.trigger_submit
      assert Repo.get!(User, ctx.user.id).hashed_password == original_hash
      assert Accounts.get_user_by_session_token(get_session(ctx.conn, :user_token))
      assert Process.alive?(lv.pid)
    end

    for proof <- [:legacy_method, :passkey_method] do
      @invalid_proof proof

      test "a persisted #{@invalid_proof} cannot be replaced by forged form authentication",
           ctx do
        token = get_session(ctx.conn, :user_token)
        invalid = invalid_proof(@invalid_proof)

        Repo.update_all(from(t in UserToken, where: t.token == ^token and t.context == "session"),
          set: invalid
        )

        {:ok, lv, _} = live(ctx.conn, ~p"/users/settings")
        assert has_element?(lv, "#account-settings-reauthenticate")

        render_submit(lv, "update_password", %{
          "user" => %{
            "password" => "forged authentication password",
            "password_confirmation" => "forged authentication password",
            "authenticated_at" => DateTime.to_iso8601(DateTime.utc_now()),
            "authenticated_method" => "password"
          }
        })

        refute has_element?(lv, "#password_form[phx-trigger-action]")
        assert Repo.get!(User, ctx.user.id).hashed_password == ctx.user.hashed_password
        assert Process.alive?(lv.pid)
      end
    end
  end

  describe "update email form" do
    setup %{conn: conn} do
      user = user_fixture()
      %{conn: log_in_user(conn, user), user: user}
    end

    test "updates the user email", %{conn: conn, user: user} do
      new_email = unique_user_email()

      {:ok, lv, _html} = live(conn, ~p"/users/settings")

      result =
        lv
        |> form("#email_form", %{
          "user" => %{"email" => new_email}
        })
        |> render_submit()

      assert result =~ "A link to confirm your email"
      assert Accounts.get_user_by_email(user.email)
      assert render(lv) =~ "Change Email"
      assert Process.alive?(lv.pid)
    end

    test "renders errors with invalid data (phx-change)", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/users/settings")

      result =
        lv
        |> element("#email_form")
        |> render_change(%{
          "action" => "update_email",
          "user" => %{"email" => "with spaces"}
        })

      assert result =~ "Change Email"
      assert result =~ "must have the @ sign and no spaces"
    end

    test "renders errors with invalid data (phx-submit)", %{conn: conn, user: user} do
      {:ok, lv, _html} = live(conn, ~p"/users/settings")

      result =
        lv
        |> form("#email_form", %{
          "user" => %{"email" => user.email}
        })
        |> render_submit()

      assert result =~ "Change Email"
      assert result =~ "did not change"
    end
  end

  describe "update password form" do
    setup %{conn: conn} do
      user = user_fixture()
      %{conn: log_in_user(conn, user), user: user}
    end

    test "updates the user password", %{conn: conn, user: user} do
      new_password = valid_user_password()

      {:ok, lv, _html} = live(conn, ~p"/users/settings")

      form =
        form(lv, "#password_form", %{
          "user" => %{
            "email" => user.email,
            "password" => new_password,
            "password_confirmation" => new_password
          }
        })

      render_submit(form)

      new_password_conn = follow_trigger_action(form, conn)

      assert redirected_to(new_password_conn) == ~p"/users/settings"

      assert get_session(new_password_conn, :user_token) != get_session(conn, :user_token)

      assert Phoenix.Flash.get(new_password_conn.assigns.flash, :info) =~
               "Password updated successfully"

      assert Accounts.get_user_by_email_and_password(user.email, new_password)
    end

    test "the ordinary password form completes an enrolled-factor change with a truthful fresh-login prompt",
         %{conn: conn, user: user} do
      user = set_password(user)
      secret = :crypto.strong_rand_bytes(20)

      Ixway.Repo.update!(
        Ecto.Changeset.change(user, totp_secret: Accounts.MFA.encrypt(secret, user.id))
      )

      conn =
        post(conn, ~p"/users/log-in", %{
          "user" => %{
            "email" => user.email,
            "password" => valid_user_password(),
            "totp_code" => Accounts.MFA.code(secret)
          }
        })

      original_token = get_session(conn, :user_token)
      {:ok, view, _} = live(conn, ~p"/users/settings")

      password_form =
        form(view, "#password_form", %{
          "user" => %{
            "current_password" => valid_user_password(),
            "password" => "new enrolled factor password",
            "password_confirmation" => "new enrolled factor password"
          }
        })

      render_submit(password_form)
      changed = follow_trigger_action(password_form, conn)
      assert redirected_to(changed) == ~p"/users/log-in"
      assert Phoenix.Flash.get(changed.assigns.flash, :info) =~ "Password updated successfully"
      refute Phoenix.Flash.get(changed.assigns.flash, :error)
      refute get_session(changed, :user_token)
      refute Accounts.get_user_by_session_token(original_token)
      assert Accounts.get_user_by_email_and_password(user.email, "new enrolled factor password")
    end

    test "renders errors with invalid data (phx-change)", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/users/settings")

      result =
        lv
        |> element("#password_form")
        |> render_change(%{
          "user" => %{
            "password" => "too short",
            "password_confirmation" => "does not match"
          }
        })

      assert result =~ "Save Password"
      assert result =~ "should be at least 12 character(s)"
      assert result =~ "does not match password"
    end

    test "renders errors with invalid data (phx-submit)", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/users/settings")

      result =
        lv
        |> form("#password_form", %{
          "user" => %{
            "password" => "too short",
            "password_confirmation" => "does not match"
          }
        })
        |> render_submit()

      assert result =~ "Save Password"
      assert result =~ "should be at least 12 character(s)"
      assert result =~ "does not match password"
    end
  end

  describe "confirm email" do
    setup %{conn: conn} do
      user = user_fixture()
      email = unique_user_email()

      token =
        extract_user_token(fn url ->
          Accounts.deliver_user_update_email_instructions(%{user | email: email}, user.email, url)
        end)

      %{conn: log_in_user(conn, user), token: token, email: email, user: user}
    end

    test "updates the user email once", %{conn: conn, user: user, token: token, email: email} do
      {:error, redirect} = live(conn, ~p"/users/settings/confirm-email/#{token}")

      assert {:live_redirect, %{to: path, flash: flash}} = redirect
      assert path == ~p"/users/settings"
      assert %{"info" => message} = flash
      assert message == "Email changed successfully."
      refute Accounts.get_user_by_email(user.email)
      assert Accounts.get_user_by_email(email)

      # use confirm token again
      {:error, redirect} = live(conn, ~p"/users/settings/confirm-email/#{token}")
      assert {:live_redirect, %{to: path, flash: flash}} = redirect
      assert path == ~p"/users/settings"
      assert %{"error" => message} = flash
      assert message == "Email change link is invalid or it has expired."
    end

    test "does not update email with invalid token", %{conn: conn, user: user} do
      {:error, redirect} = live(conn, ~p"/users/settings/confirm-email/oops")
      assert {:live_redirect, %{to: path, flash: flash}} = redirect
      assert path == ~p"/users/settings"
      assert %{"error" => message} = flash
      assert message == "Email change link is invalid or it has expired."
      assert Accounts.get_user_by_email(user.email)
    end

    test "stale confirmation refuses redemption without consuming the link, then fresh authentication succeeds",
         ctx do
      capability =
        Repo.get_by!(UserToken, user_id: ctx.user.id, context: "change:#{ctx.user.email}")

      expire_session(ctx.conn)

      {:error, {:live_redirect, %{to: path, flash: flash}}} =
        live(ctx.conn, ~p"/users/settings/confirm-email/#{ctx.token}")

      assert path == ~p"/users/settings"
      assert flash["error"] =~ "Sign in again, then reopen your email-change link"
      assert Repo.get!(User, ctx.user.id).email == ctx.user.email
      assert Repo.get!(UserToken, capability.id).id == capability.id

      fresh_conn = log_in_user(build_conn(), ctx.user)

      assert {:error, {:live_redirect, %{to: "/users/settings", flash: success}}} =
               live(fresh_conn, ~p"/users/settings/confirm-email/#{ctx.token}")

      assert success["info"] == "Email changed successfully."
      assert Repo.get!(User, ctx.user.id).email == ctx.email
      refute Repo.get(UserToken, capability.id)
    end

    test "redirects if user is not logged in", %{token: token} do
      conn = build_conn()
      {:error, redirect} = live(conn, ~p"/users/settings/confirm-email/#{token}")
      assert {:redirect, %{to: path, flash: flash}} = redirect
      assert path == ~p"/users/log-in"
      assert %{"error" => message} = flash
      assert message == "You must log in to access this page."
    end
  end

  defp expire_session(conn) do
    token = get_session(conn, :user_token)

    Repo.update_all(from(t in UserToken, where: t.token == ^token and t.context == "session"),
      set: [authenticated_method: "legacy", mfa_verified_at: nil]
    )
  end

  defp invalid_proof(:legacy_method), do: [authenticated_method: "legacy"]

  defp invalid_proof(:passkey_method), do: [authenticated_method: "passkey"]
end
