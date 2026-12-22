defmodule IxwayWeb.AccessLiveSecurityTest do
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.{Access, Accounts, Execution, Repo}
  alias Ixway.Accounts.{AccessAudit, AccessGrant, Invitation, MFA, Scope, User, UserToken}
  alias IxwayWeb.{AccessLive, AccessPolicy}

  setup do
    owner = user_fixture(restricted("owner"))
    recipient = user_fixture(restricted("member"))
    hidden = user_fixture(restricted("member"))
    alpha = project!("managed")
    beta = project!("outside")
    grant = grant!(recipient, alpha, "member")
    hidden_grant = grant!(hidden, beta, "member")

    {:ok, {invitation, _token}} =
      Access.invite(Scope.for_user(owner), %{email: unique_user_email(), project_id: alpha.id})

    {:ok, {hidden_invitation, _token}} =
      Access.invite(Scope.for_user(owner), %{email: unique_user_email(), project_id: beta.id})

    %{
      owner: owner,
      recipient: recipient,
      hidden: hidden,
      alpha: alpha,
      beta: beta,
      grant: grant,
      hidden_grant: hidden_grant,
      invitation: invitation,
      hidden_invitation: hidden_invitation
    }
  end

  test "stale magic-link owner finds Manage access and reads it without analytical disclosure",
       ctx do
    conn = stale_magic_login(ctx.conn, ctx.owner)
    {:ok, workspace, _html} = live(conn, ~p"/workspace")
    assert has_element?(workspace, "#nav-configure")

    {:ok, view, _html} = live(conn, ~p"/configure/access")
    assert has_element?(view, "#access-users", ctx.recipient.email)
    assert has_element?(view, "#access-users", ctx.hidden.email)
    assert has_element?(view, "#access-reauthenticate", "Changes require recent authentication")

    assert has_element?(
             view,
             "#access-reauthenticate a[href='/users/log-in?return_to=%2Fconfigure%2Faccess']",
             "Sign in again"
           )

    view |> element("#access-invite-open") |> render_click()
    assert has_element?(view, "#access-invite button[disabled]")
    view |> element("#access-edit-user-#{ctx.recipient.id}") |> render_click()
    assert has_element?(view, "#account-update-#{ctx.recipient.id} button[disabled]")

    assert has_element?(
             view,
             "#nav-sidebar a[href^='/configure/access'][aria-current='page']",
             "Access"
           )

    assert Process.alive?(view.pid)
  end

  test "forged stale-owner events cannot bypass fresh locked mutation checks", ctx do
    conn = stale_magic_login(ctx.conn, ctx.owner)
    {:ok, view, _html} = live(conn, ~p"/configure/access")
    before_audits = allowed_audits()
    before_invites = Repo.aggregate(Invitation, :count)
    before_grants = Repo.aggregate(AccessGrant, :count)

    render_submit(view, "invite", %{
      "invite" => %{"email" => unique_user_email(), "role" => "owner", "project_id" => ""}
    })

    render_submit(view, "update_user", %{
      "account" => %{
        "id" => ctx.recipient.id,
        "version" => to_string(ctx.recipient.access_version),
        "role" => "owner",
        "content_read" => "true"
      }
    })

    render_click(view, "suspend", %{
      "id" => ctx.recipient.id,
      "version" => to_string(ctx.recipient.access_version)
    })

    render_submit(view, "put_grant", %{
      "grant" => %{
        "user_id" => ctx.recipient.id,
        "project_id" => ctx.beta.id,
        "role" => "project_admin",
        "expires_at" => ""
      }
    })

    render_click(view, "revoke_grant", %{
      "id" => ctx.grant.id,
      "version" => to_string(ctx.grant.lock_version)
    })

    render_click(view, "revoke_invitation", %{"id" => ctx.invitation.id})

    assert Repo.get!(User, ctx.recipient.id).role == "member"
    assert Repo.get!(User, ctx.recipient.id).status == "active"
    refute Repo.get!(User, ctx.recipient.id).content_read
    assert Repo.get!(AccessGrant, ctx.grant.id).lock_version == ctx.grant.lock_version
    assert is_nil(Repo.get!(Invitation, ctx.invitation.id).revoked_at)
    assert Repo.aggregate(Invitation, :count) == before_invites
    assert Repo.aggregate(AccessGrant, :count) == before_grants
    assert allowed_audits() == before_audits
    assert has_element?(view, "#access-reauthenticate a", "Sign in again")
    assert Process.alive?(view.pid)
  end

  test "fresh real password and TOTP still permits an access change", ctx do
    owner = set_password(ctx.owner)
    secret = :crypto.strong_rand_bytes(20)
    Repo.update!(Ecto.Changeset.change(owner, totp_secret: MFA.encrypt(secret, owner.id)))

    conn =
      post(ctx.conn, ~p"/users/log-in", %{
        "user" => %{
          "email" => owner.email,
          "password" => valid_user_password(),
          "totp_code" => MFA.code(secret)
        }
      })

    assert get_session(conn, :user_token)
    {:ok, view, _html} = live(conn, ~p"/configure/access")
    refute has_element?(view, "#access-reauthenticate")
    refute has_element?(view, "#access-invite button[disabled]")
    email = unique_user_email()
    render_submit(view, "invite", %{"invite" => %{"email" => email, "role" => "member"}})
    assert Repo.get_by!(Invitation, email: email).inviter_id == owner.id
    assert has_element?(view, "#access-invitation")
  end

  test "access reauthentication returns an enrolled owner to writable access management", ctx do
    owner = set_password(ctx.owner)
    secret = :crypto.strong_rand_bytes(20)
    owner = Repo.update!(Ecto.Changeset.change(owner, totp_secret: MFA.encrypt(secret, owner.id)))

    conn =
      ctx.conn
      |> log_in_user(authenticated_fixture(owner))
      |> put_session(:user_return_to, "/users/settings")

    token = get_session(conn, :user_token)
    Repo.update_all(from(t in UserToken, where: t.token == ^token), set: [mfa_verified_at: nil])

    {:ok, view, _html} = live(conn, ~p"/configure/access")

    [path] =
      view
      |> element("#access-reauthenticate a")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("a")
      |> LazyHTML.attribute("href")

    assert path == IxwayWeb.UserAuth.login_path("/configure/access")

    {:ok, login, _html} = live(conn, path)

    assert has_element?(
             login,
             "#login_form_password input[name='user[return_to]'][value='/configure/access']"
           )

    form =
      form(login, "#login_form_password",
        user: %{
          email: owner.email,
          password: valid_user_password(),
          return_to: "/configure/access"
        }
      )

    render_submit(form)
    challenge = follow_trigger_action(form, conn)
    assert redirected_to(challenge) == ~p"/users/log-in/authenticator"
    {:ok, verify, _} = live(challenge, ~p"/users/log-in/authenticator")

    signed_in =
      verify
      |> form("#login-mfa-form", user: %{totp_code: MFA.code(secret)})
      |> submit_form(challenge)

    assert redirected_to(signed_in) == ~p"/configure/access"

    {:ok, access, _html} = live(signed_in, ~p"/configure/access")
    refute has_element?(access, "#access-reauthenticate")
    access |> element("#access-invite-open") |> render_click()
    assert has_element?(access, "#access-create-invitation")
    refute has_element?(access, "#access-create-invitation[disabled]")
    email = unique_user_email()
    access |> form("#access-invite", invite: %{email: email, role: "member"}) |> render_submit()
    assert Repo.get_by!(Invitation, email: email).inviter_id == owner.id
  end

  test "voluntary authenticator enrollment returns a password-authenticated owner to access",
       ctx do
    owner = set_password(ctx.owner)
    security_path = IxwayWeb.UserAuth.security_path("/configure/access")
    conn = stale_magic_login(ctx.conn, owner)
    {:ok, access, _html} = live(conn, ~p"/configure/access")

    assert has_element?(
             access,
             "#access-reauthenticate a[href='/users/log-in?return_to=%2Fconfigure%2Faccess']"
           )

    signed_in =
      post(conn, ~p"/users/log-in", %{
        user: %{email: owner.email, password: valid_user_password(), return_to: security_path}
      })

    assert redirected_to(signed_in) == security_path
    {:ok, security, _html} = live(signed_in, security_path)

    security
    |> form("#begin-totp-form", enroll: %{current_password: valid_user_password()})
    |> render_submit()

    [secret] =
      security
      |> element("#totp-enrollment code")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("code")
      |> LazyHTML.text()
      |> String.split()

    verified =
      security
      |> form("#totp-confirm",
        user: %{
          action: "confirm_enrollment",
          totp_code: MFA.code(Base.decode32!(secret, padding: false)),
          return_to: "/configure/access"
        }
      )
      |> submit_form(signed_in)

    assert redirected_to(verified) == ~p"/configure/access"
    {:ok, access, _html} = live(verified, ~p"/configure/access")
    refute has_element?(access, "#access-reauthenticate")
    access |> element("#access-invite-open") |> render_click()
    assert has_element?(access, "#access-create-invitation")
    refute has_element?(access, "#access-create-invitation[disabled]")
  end

  for role <- ~w(analyst member project_admin) do
    @role role
    test "#{role} without project management cannot discover or read Manage access", ctx do
      user = user_fixture(restricted(@role))
      conn = log_in_user(ctx.conn, user)
      {:ok, view, _html} = live(conn, ~p"/workspace")
      refute has_element?(view, "#nav-sidebar a[href='/configure/access']")
      refute has_element?(view, "#user-menu a[href='/configure/access']")
      refute AccessPolicy.allowed?(AccessLive, Scope.for_user(user))
      assert get(conn, ~p"/configure/access") |> redirected_to() == "/me"
    end
  end

  # An operator issues keys and manages the vault on Access,
  # so the page opens on Credentials, with no account, project or audit tab.
  test "an operator opens Access for credentials and the vault, not accounts", ctx do
    user = user_fixture(restricted("operator"))
    {:ok, view, _html} = live(log_in_user(ctx.conn, user), ~p"/configure/access?tab=accounts")

    assert AccessPolicy.allowed?(AccessLive, Scope.for_user(user))
    assert has_element?(view, "#access-credentials-tab")
    assert has_element?(view, "#access-tab-secrets")
    refute has_element?(view, "#access-tab-accounts")
    refute has_element?(view, "#access-tab-projects")
    refute has_element?(view, "#access-tab-audit")
    refute has_element?(view, "#access-accounts-tab")
  end

  test "live owner demotion withdraws access and its navigation", ctx do
    conn = stale_magic_login(ctx.conn, ctx.owner)
    {:ok, view, _html} = live(conn, ~p"/configure/access")

    Repo.update!(
      Ecto.Changeset.change(ctx.owner,
        role: "member",
        access_version: ctx.owner.access_version + 1
      )
    )

    Access.notify_all()
    assert_redirect(view, ~p"/me")
    refute AccessPolicy.allowed?(AccessLive, Scope.for_user(ctx.owner))

    {:ok, workspace, _html} = live(conn, ~p"/workspace")
    refute has_element?(workspace, "#nav-sidebar a[href='/configure/access']")
    refute has_element?(workspace, "#user-menu a[href='/configure/access']")
  end

  test "stale project manager reads only managed scope and fresh writes still cannot cross it",
       ctx do
    manager = user_fixture(restricted("member"))
    own_grant = grant!(manager, ctx.alpha, "project_admin")
    conn = log_in_user(ctx.conn, manager)
    token = get_session(conn, :user_token)
    age_primary(token)
    {:ok, view, html} = live(conn, ~p"/configure/access")

    assert html =~ ctx.recipient.email
    assert html =~ ctx.alpha.name
    assert html =~ ctx.invitation.email
    refute html =~ ctx.hidden.email
    refute html =~ ctx.beta.name
    refute html =~ ctx.hidden_invitation.email
    refute has_element?(view, "#account-update-#{ctx.recipient.id}")
    assert has_element?(view, "#access-reauthenticate")

    now = DateTime.utc_now(:second)

    Repo.update_all(from(t in UserToken, where: t.token == ^token),
      set: [authenticated_at: now, mfa_verified_at: now]
    )

    render_submit(view, "put_grant", %{
      "grant" => %{
        "user_id" => ctx.recipient.id,
        "project_id" => ctx.beta.id,
        "role" => "member"
      }
    })

    refute Repo.get_by(AccessGrant, user_id: ctx.recipient.id, project_id: ctx.beta.id)
    assert Repo.get!(AccessGrant, ctx.hidden_grant.id).user_id == ctx.hidden.id

    Repo.delete!(own_grant)
    Access.notify_all()
    assert_redirect(view, ~p"/me")
    refute AccessPolicy.allowed?(AccessLive, Scope.for_user(manager))
  end

  test "configuration remains discoverable with readable settings and protected changes after expiry",
       ctx do
    owner = user_fixture(%{role: "owner"})
    conn = log_in_user(ctx.conn, owner)
    age_primary(get_session(conn, :user_token))
    {:ok, view, _html} = live(conn, ~p"/workspace")
    assert has_element?(view, "#nav-sidebar a#nav-configure", "Settings")
    assert has_element?(view, "#nav-sidebar a[href='/me/keys']", "Keys & connections")
    {browser_user, _} = Accounts.get_user_by_session_token(get_session(conn, :user_token))
    scope = Scope.for_user(browser_user)
    assert AccessPolicy.discoverable?(IxwayWeb.HarnessLive, scope)
    refute AccessPolicy.allowed?(IxwayWeb.HarnessLive, scope)
    assert AccessPolicy.allowed?(IxwayWeb.SettingsLive, scope)
    refute AccessPolicy.event_allowed?(IxwayWeb.SettingsLive, "save_setting", scope)
    refute Access.allowed?(scope, :operator_manage)
  end

  defp restricted(role),
    do: %{
      role: role,
      people_read: false,
      content_read: false,
      export_aggregate: false,
      export_content: false
    }

  defp project!(suffix) do
    {:ok, project} =
      Execution.create_project(%{
        name: "Access #{suffix} #{System.unique_integer([:positive])}",
        slug: "access-#{suffix}-#{System.unique_integer([:positive])}"
      })

    project
  end

  defp grant!(user, project, role),
    do: Repo.insert!(%AccessGrant{user_id: user.id, project_id: project.id, role: role})

  defp stale_magic_login(conn, user) do
    {token, _stored} = generate_user_magic_link_token(user)
    conn = post(conn, ~p"/users/log-in", %{"user" => %{"token" => token}})
    session = get_session(conn, :user_token)
    assert is_binary(session)
    {current, _} = Accounts.get_user_by_session_token(session)
    assert current.authenticated_method == "magic_link"
    age_primary(session)
    conn
  end

  defp age_primary(token) do
    Repo.update_all(from(t in UserToken, where: t.token == ^token),
      set: [authenticated_method: "magic_link", mfa_verified_at: nil]
    )
  end

  defp allowed_audits,
    do: Repo.aggregate(from(a in AccessAudit, where: a.outcome == "allowed"), :count)
end
