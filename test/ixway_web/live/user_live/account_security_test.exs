defmodule IxwayWeb.UserLive.AccountSecurityTest do
  use IxwayWeb.ConnCase, async: false
  import Ecto.Query
  import Phoenix.LiveViewTest
  import Ixway.AccountsFixtures
  alias Ixway.{Access, Accounts, Mailer, Repo}
  alias Ixway.Accounts.{Scope, User, UserToken}

  setup do
    Swoosh.TestAssertions.set_swoosh_global()
    previous = Application.fetch_env!(:ixway, Mailer)
    on_exit(fn -> Application.put_env(:ixway, Mailer, previous) end)

    user =
      unconfirmed_user_fixture(%{role: "member", people_read: false, content_read: false})
      |> User.confirm_changeset()
      |> Repo.update!()
      |> authenticated_fixture()

    %{user: user}
  end

  test "an ordinary member's live email changes stop at the shared delivery allowance", %{
    conn: conn,
    user: user
  } do
    {:ok, view, _} = conn |> log_in_user(user) |> live(~p"/users/settings")

    for _ <- 1..5 do
      html = render_submit(view, "update_email", %{"user" => %{"email" => unique_user_email()}})
      assert html =~ "A link to confirm your email change has been sent"
      assert_receive {:email, %{subject: "Update email instructions"}}
    end

    html = render_submit(view, "update_email", %{"user" => %{"email" => unique_user_email()}})
    assert html =~ "Email-change delivery is temporarily unavailable"
    refute html =~ "A link to confirm your email change has been sent"
    refute_receive {:email, _}
    assert Repo.aggregate(change_tokens(user.id), :count) == 1
    assert Process.alive?(view.pid)
  end

  test "a failed email-change delivery is truthful and can be retried after the adapter recovers",
       %{conn: conn, user: user} do
    {:ok, view, _} = conn |> log_in_user(user) |> live(~p"/users/settings")
    Application.put_env(:ixway, Mailer, adapter: Ixway.FailingMailAdapter)
    email = unique_user_email()
    html = render_submit(view, "update_email", %{"user" => %{"email" => email}})
    assert html =~ "The email-change link could not be sent"
    refute html =~ "A link to confirm your email change has been sent"
    assert Repo.aggregate(change_tokens(user.id), :count) == 0
    assert Process.alive?(view.pid)

    Application.put_env(:ixway, Mailer, adapter: Swoosh.Adapters.Test)
    html = render_submit(view, "update_email", %{"user" => %{"email" => email}})
    assert html =~ "A link to confirm your email change has been sent"
    refute html =~ "could not be sent"
    assert_receive {:email, %{to: [{"", ^email}]}}
    assert Repo.aggregate(change_tokens(user.id), :count) == 1
  end

  test "open tabs refuse stale email and password changes while keeping settings readable",
       %{conn: conn, user: user} do
    for event <- ["update_email", "update_password"] do
      conn = log_in_user(conn, user)
      {:ok, view, _} = live(conn, ~p"/users/settings")
      session_token = get_session(conn, :user_token)

      Repo.update_all(from(t in UserToken, where: t.token == ^session_token),
        set: [authenticated_method: "legacy", mfa_verified_at: nil]
      )

      html =
        render_submit(view, event, %{
          "user" => %{"email" => unique_user_email(), "password" => "new valid password"}
        })

      assert html =~ "Use your password or an email sign-in link"
      assert has_element?(view, "#account-settings-reauthenticate")
      assert has_element?(view, "#email-submit[disabled]")
      assert has_element?(view, "#password-submit[disabled]")
      refute has_element?(view, "#password_form[phx-trigger-action]")
      assert Repo.aggregate(change_tokens(user.id), :count) == 0
      assert Repo.get!(User, user.id).hashed_password == user.hashed_password
      refute_receive {:email, _}
      assert Process.alive?(view.pid)
    end
  end

  test "recent real magic-link login supports member account changes without granting privileged assurance",
       %{conn: conn, user: user} do
    magic = extract_user_token(&Accounts.deliver_login_instructions(user, &1))
    conn = post(conn, ~p"/users/log-in", %{"user" => %{"token" => magic}})
    {current, _} = Accounts.get_user_by_session_token(get_session(conn, :user_token))
    assert current.authenticated_method == "magic_link"
    refute Access.assured?(Scope.for_user(current))
    {:ok, view, _} = live(conn, ~p"/users/settings")
    email = unique_user_email()

    assert render_submit(view, "update_email", %{"user" => %{"email" => email}}) =~
             "A link to confirm your email"

    assert_receive {:email, %{subject: "Update email instructions", to: [{"", ^email}]}}
    assert Repo.aggregate(change_tokens(user.id), :count) == 1
  end

  test "malformed account events stay alive and cannot create tokens", %{conn: conn, user: user} do
    {:ok, view, _} = conn |> log_in_user(user) |> live(~p"/users/settings")

    for event <- ~w(update_email update_password validate_email validate_password),
        params <- [%{}, %{"user" => nil}, %{"user" => []}] do
      assert render_submit(view, event, params) =~ "The account change could not be submitted"
      assert Process.alive?(view.pid)
    end

    assert Repo.aggregate(change_tokens(user.id), :count) == 0
  end

  defp change_tokens(user_id),
    do: from(t in UserToken, where: t.user_id == ^user_id and like(t.context, "change:%"))
end
