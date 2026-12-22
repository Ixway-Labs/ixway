defmodule IxwayWeb.UserLive.RegistrationTest do
  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Ixway.AccountsFixtures

  describe "Registration page" do
    test "renders registration page", %{conn: conn} do
      {:ok, _lv, html} = live(conn, ~p"/users/register")

      assert html =~ "Accept your invitation"
      assert html =~ "Log in"
    end

    test "redirects if already logged in", %{conn: conn} do
      result =
        conn
        |> log_in_user(user_fixture())
        |> live(~p"/users/register")
        |> follow_redirect(conn, ~p"/me")

      assert {:ok, _conn} = result
    end

    test "renders errors for invalid data", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/users/register")

      result =
        lv
        |> element("#registration_form")
        |> render_change(user: %{"email" => "with spaces"})

      assert result =~ "Accept your invitation"
      assert result =~ "must have the @ sign and no spaces"
    end

    test "malformed enrollment callbacks stay alive and deny neutrally", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/users/register")

      for params <- [%{}, %{"user" => nil}, %{"user" => []}] do
        assert render_submit(view, "save", params) =~
                 "An active invitation for this email is required"

        assert render_change(view, "validate", params) =~
                 "An active invitation for this email is required"

        assert Process.alive?(view.pid)
        assert {:error, :invitation_required} = Ixway.Accounts.register_user(params["user"])
      end
    end
  end

  describe "register user" do
    test "creates account but does not log in", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/users/register")

      email = unique_user_email()
      form = form(lv, "#registration_form", user: invited_user_attributes(email: email))

      {:ok, _lv, html} =
        render_submit(form)
        |> follow_redirect(conn, ~p"/users/log-in")

      assert html =~
               ~r/An email was sent to .*, please access it to confirm your account/
    end

    test "keeps duplicate email responses neutral", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/users/register")

      user = user_fixture(%{email: "test@example.com"})

      result =
        lv
        |> form("#registration_form",
          user: %{"email" => user.email}
        )
        |> render_submit()

      assert result =~ "An active invitation for this email is required"
      refute result =~ "has already been taken"
    end
  end

  test "only the signed-in recipient reviews the current project grant and may decline it", %{
    conn: conn
  } do
    alias Ixway.{Access, Execution, Repo}
    alias Ixway.Accounts.{Admission, Invitation, Scope}
    owner = user_fixture(%{role: "owner"})
    member = user_fixture(%{role: "member"})
    {:ok, project} = Execution.create_project(%{name: "Research", slug: "recipient-review"})

    {:ok, {invitation, token}} =
      Access.invite(Scope.for_user(owner), %{
        email: member.email,
        project_id: project.id,
        role: "analyst",
        people_read: true
      })

    path = ~p"/users/register?invitation=#{token}"

    for visitor <- [conn, log_in_user(build_conn(), owner)] do
      {:ok, view, _} = live(visitor, path)
      refute has_element?(view, "#invitation-review")
      refute render(view) =~ project.name
    end

    {:ok, view, _} = live(log_in_user(build_conn(), member), path)
    assert has_element?(view, "#invitation-review", project.name)
    assert has_element?(view, "#invitation-review", "Analyst")
    assert has_element?(view, "#invitation-review", "People and identity")
    refute has_element?(view, "#invitation-review", "Captured content")
    refute Repo.reload!(invitation).accepted_at
    view |> element("#decline-invitation") |> render_click()
    assert Repo.get!(Invitation, invitation.id).revoked_at

    assert {:error, :invalid_invitation} =
             Admission.accept_invitation(Scope.for_user(member), token)

    refute Repo.get_by(Ixway.Accounts.AccessGrant, user_id: member.id, project_id: project.id)
  end

  test "replacing an invitation invalidates the open review before acceptance", %{conn: conn} do
    alias Ixway.{Access, Execution, Repo}
    alias Ixway.Accounts.{AccessGrant, Admission, Scope}
    owner = user_fixture(%{role: "owner"})
    member = user_fixture(%{role: "member"})
    {:ok, project} = Execution.create_project(%{name: "Project", slug: "replace-review"})
    scope = Scope.for_user(owner)

    {:ok, {old, first}} =
      Access.invite(scope, %{email: member.email, project_id: project.id, role: "member"})

    conn = log_in_user(conn, member)
    {:ok, old_view, _} = live(conn, ~p"/users/register?invitation=#{first}")
    assert has_element?(old_view, "#accept-invitation")
    {:ok, {_, replacement}} = Admission.replace_invitation(scope, old.id)
    refute replacement == first
    assert Repo.reload!(old).revoked_at
    old_view |> element("#accept-invitation") |> render_click()
    refute has_element?(old_view, "#invitation-review")
    refute Repo.get_by(AccessGrant, user_id: member.id, project_id: project.id)

    {:ok, replacement_view, _} = live(conn, ~p"/users/register?invitation=#{replacement}")
    replacement_view |> element("#accept-invitation") |> render_click()

    assert %AccessGrant{role: "member", content_read: false} =
             Repo.get_by!(AccessGrant, user_id: member.id, project_id: project.id)
  end

  describe "registration navigation" do
    test "redirects to login page when the Log in button is clicked", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/users/register")

      {:ok, _login_live, login_html} =
        lv
        |> element("main a", "Log in")
        |> render_click()
        |> follow_redirect(conn, ~p"/users/log-in")

      assert login_html =~ "Log in"
    end
  end
end
