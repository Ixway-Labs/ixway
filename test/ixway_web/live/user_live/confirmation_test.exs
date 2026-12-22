defmodule IxwayWeb.UserLive.ConfirmationTest do
  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Ixway.AccountsFixtures

  alias Ixway.{Access, Accounts, Repo}
  alias Ixway.Accounts.Scope
  alias IxwayWeb.UserAuth

  setup do
    %{unconfirmed_user: unconfirmed_user_fixture(), confirmed_user: user_fixture()}
  end

  describe "mailbox link form submission" do
    test "an invited account confirms through the rendered safe account return destination", %{
      conn: conn
    } do
      owner = user_fixture(%{role: "owner"})
      email = unique_user_email()
      {:ok, {_, invitation}} = Access.invite(Scope.for_user(owner), %{email: email})
      {:ok, pending} = Accounts.register_user(%{email: email, invitation_token: invitation})
      token = extract_user_token(&Accounts.deliver_login_instructions(pending, &1))

      {:ok, view, _html} =
        live(conn, ~p"/users/log-in/#{token}?#{%{return_to: "/users/settings"}}")

      assert has_element?(view, "#invitation-review", "Organization")
      assert has_element?(view, "#confirmation_form", "Accept invitation")
      assert Accounts.get_user_by_magic_link_token(token)
      assert Accounts.get_user!(pending.id).status == "pending"

      assert has_element?(
               view,
               ~s(#confirmation_form input[name="user[return_to]"][value="/users/settings"])
             )

      response = submit_mailbox_form(view, "#confirmation_form", conn, false)

      assert redirected_to(response) == "/users/settings"
      assert response.params["user"]["return_to"] == "/users/settings"
      assert Accounts.get_user!(pending.id).status == "active"
      assert Accounts.get_user!(pending.id).confirmed_at
      assert {:error, :not_found} = Accounts.login_user_by_magic_link(token)
    end

    test "a pending mailbox proof needs an explicit decision and may decline without admission",
         %{conn: conn} do
      attrs = invited_user_attributes()
      {:ok, pending} = Accounts.register_user(attrs)
      {token, _} = generate_user_magic_link_token(pending)
      denied = post(conn, ~p"/users/log-in", %{"user" => %{"token" => token}})
      refute get_session(denied, :user_token)
      assert Accounts.get_user_by_magic_link_token(token)
      {:ok, view, _} = live(conn, ~p"/users/log-in/#{token}")
      view |> element("#decline-invitation") |> render_click()
      assert Accounts.get_user!(pending.id).status == "pending"
      refute Accounts.get_user_by_magic_link_token(token)
      assert Repo.get!(Ixway.Accounts.Invitation, pending.invitation_id).revoked_at
    end

    test "untrusted hints cannot enter the magic-link form or replace a safe session destination",
         %{
           conn: conn,
           confirmed_user: user
         } do
      token = extract_user_token(&Accounts.deliver_login_instructions(user, &1))

      for hint <- ["//attacker.example", "%2Fsettings", %{"path" => "/settings"}] do
        {:ok, view, _html} =
          live(conn, ~p"/users/log-in/#{token}?#{%{return_to: hint}}")

        refute has_element?(view, ~s(input[name="user[return_to]"]))
        assert Accounts.get_user_by_magic_link_token(token)
        assert Process.alive?(view.pid)
      end

      conn = init_test_session(conn, user_return_to: "/users/security")

      {:ok, view, _html} =
        live(conn, ~p"/users/log-in/#{token}?#{%{return_to: "//attacker.example"}}")

      assert has_element?(view, ~s(input[name="user[return_to]"][value="/users/security"]))
      response = submit_mailbox_form(view, "#login_form", conn, false)
      assert redirected_to(response) == "/users/security"
    end

    test "an expired link keeps its validated destination on the retry page", %{conn: conn} do
      {:ok, _view, html} =
        live(conn, ~p"/users/log-in/invalid-token?#{%{return_to: "/settings"}}")
        |> follow_redirect(conn, UserAuth.login_path("/settings"))

      assert html =~ "Magic link is invalid or it has expired"
      assert html =~ "login_form_password_return_to"
    end

    for remember? <- [true, false] do
      @remember remember?
      test "the rendered hidden token works for active and invited accounts with remember=#{@remember}",
           %{conn: conn, confirmed_user: confirmed} do
        remember? = @remember
        owner = user_fixture(%{role: "owner"})
        email = unique_user_email()
        {:ok, {_, invitation}} = Access.invite(Scope.for_user(owner), %{email: email})
        {:ok, pending} = Accounts.register_user(%{email: email, invitation_token: invitation})

        for user <- [confirmed, pending] do
          token = extract_user_token(&Accounts.deliver_login_instructions(user, &1))
          {:ok, view, _} = live(conn, ~p"/users/log-in/#{token}")
          selector = if user.confirmed_at, do: "#login_form", else: "#confirmation_form"
          response = submit_mailbox_form(view, selector, conn, remember?)

          assert response.params["user"]["token"] == token
          assert is_binary(get_session(response, :user_token))
          assert redirected_to(response) == ~p"/me"
          assert Map.has_key?(response.resp_cookies, "_ixway_web_user_remember_me") == remember?
          assert Accounts.get_user!(user.id).status == "active"
          assert {:error, :not_found} = Accounts.login_user_by_magic_link(token)
        end
      end
    end

    test "a migrated pending account gets admission guidance instead of a doomed login form", %{
      conn: conn,
      confirmed_user: user
    } do
      user = Repo.update!(Ecto.Changeset.change(user, status: "pending", role: "member"))
      token = extract_user_token(&Accounts.deliver_login_instructions(user, &1))
      {:ok, view, _} = live(conn, ~p"/users/log-in/#{token}")

      assert has_element?(view, "#magic-link-access-required", "Your email link is valid")
      assert has_element?(view, "#magic-link-access-required", "current invitation")
      refute has_element?(view, "#login_form")
      refute has_element?(view, "#confirmation_form")
      assert Accounts.get_user_by_magic_link_token(token)
      assert Accounts.get_user!(user.id).status == "pending"
    end

    test "unconfirmed password accounts get recovery guidance without a login form", %{
      conn: conn,
      confirmed_user: user
    } do
      user =
        user
        |> set_password()
        |> then(&Repo.update!(Ecto.Changeset.change(&1, confirmed_at: nil)))

      token = extract_user_token(&Accounts.deliver_login_instructions(user, &1))
      {:ok, view, _} = live(conn, ~p"/users/log-in/#{token}")

      assert has_element?(view, "#magic-link-access-required", "credential recovery")
      refute has_element?(view, "#login_form")
      refute has_element?(view, "#confirmation_form")
      assert Accounts.get_user_by_magic_link_token(token)
      refute Accounts.get_user!(user.id).confirmed_at
    end

    test "a valid link cannot preview a login after its account is suspended", %{
      conn: conn,
      confirmed_user: user
    } do
      token = extract_user_token(&Accounts.deliver_login_instructions(user, &1))
      Repo.update!(Ecto.Changeset.change(user, status: "suspended"))

      {:ok, _, html} =
        live(conn, ~p"/users/log-in/#{token}")
        |> follow_redirect(conn, ~p"/users/log-in")

      assert html =~ "Magic link is invalid or it has expired"
      assert Accounts.get_user!(user.id).status == "suspended"
    end
  end

  describe "Confirm user" do
    test "renders confirmation page for unconfirmed user", %{conn: conn, unconfirmed_user: user} do
      token =
        extract_user_token(fn url ->
          Accounts.deliver_login_instructions(user, url)
        end)

      {:ok, _lv, html} = live(conn, ~p"/users/log-in/#{token}")
      assert html =~ "Confirm and stay logged in"
    end

    test "renders login page for confirmed user", %{conn: conn, confirmed_user: user} do
      token =
        extract_user_token(fn url ->
          Accounts.deliver_login_instructions(user, url)
        end)

      {:ok, _lv, html} = live(conn, ~p"/users/log-in/#{token}")
      refute html =~ "Confirm my account"
      assert html =~ "Keep me logged in on this device"
    end

    test "renders login page for already logged in user", %{conn: conn, confirmed_user: user} do
      conn = log_in_user(conn, user)

      token =
        extract_user_token(fn url ->
          Accounts.deliver_login_instructions(user, url)
        end)

      {:ok, _lv, html} = live(conn, ~p"/users/log-in/#{token}")
      refute html =~ "Confirm my account"
      assert html =~ "Log in"
    end

    test "confirms the given token once", %{conn: conn, unconfirmed_user: user} do
      token =
        extract_user_token(fn url ->
          Accounts.deliver_login_instructions(user, url)
        end)

      {:ok, lv, _html} = live(conn, ~p"/users/log-in/#{token}")

      form = form(lv, "#confirmation_form", %{"user" => %{"token" => token}})
      render_submit(form)

      conn = follow_trigger_action(form, conn)

      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~
               "User confirmed successfully"

      assert Accounts.get_user!(user.id).confirmed_at
      # we are logged in now
      assert get_session(conn, :user_token)
      assert redirected_to(conn) == ~p"/me"

      # log out, new conn
      conn = build_conn()

      {:ok, _lv, html} =
        live(conn, ~p"/users/log-in/#{token}")
        |> follow_redirect(conn, ~p"/users/log-in")

      assert html =~ "Magic link is invalid or it has expired"
    end

    test "logs confirmed user in without changing confirmed_at", %{
      conn: conn,
      confirmed_user: user
    } do
      token =
        extract_user_token(fn url ->
          Accounts.deliver_login_instructions(user, url)
        end)

      {:ok, lv, _html} = live(conn, ~p"/users/log-in/#{token}")

      form = form(lv, "#login_form", %{"user" => %{"token" => token}})
      render_submit(form)

      conn = follow_trigger_action(form, conn)

      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~
               "Welcome back!"

      assert Accounts.get_user!(user.id).confirmed_at == user.confirmed_at

      # log out, new conn
      conn = build_conn()

      {:ok, _lv, html} =
        live(conn, ~p"/users/log-in/#{token}")
        |> follow_redirect(conn, ~p"/users/log-in")

      assert html =~ "Magic link is invalid or it has expired"
    end

    test "raises error for invalid token", %{conn: conn} do
      {:ok, _lv, html} =
        live(conn, ~p"/users/log-in/invalid-token")
        |> follow_redirect(conn, ~p"/users/log-in")

      assert html =~ "Magic link is invalid or it has expired"
    end
  end

  defp submit_mailbox_form(view, selector, conn, remember?) do
    submission = form(view, selector)

    submission =
      if remember?,
        do: put_submitter(submission, ~s(button[name="user[remember_me]"][value="true"])),
        else: submission

    assert render_submit(submission) =~ "phx-trigger-action"

    # LiveView's browser client reinserts the clicked submitter before native
    # submission. The test helper omits it and shallow-merges supplied fields,
    # so collect all rendered fields before adding the button value. The token
    # comes from the hidden input throughout, never from a fixture override.
    {_, _, native_fields} =
      Phoenix.LiveViewTest.__render_trigger_submit__(
        submission,
        :follow_trigger_action,
        "phx-trigger-action",
        "Expected the mailbox form to trigger an HTTP submission"
      )

    native_fields =
      if remember?,
        do: put_in(native_fields, ["user", "remember_me"], "true"),
        else: native_fields

    follow_trigger_action(form(view, selector, native_fields), conn)
  end
end
