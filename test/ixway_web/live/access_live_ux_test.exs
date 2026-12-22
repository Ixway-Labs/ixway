defmodule IxwayWeb.AccessLiveUXTest do
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ecto.Changeset
  alias Ixway.{Access, Execution, Repo}
  alias Ixway.Accounts.{AccessAudit, AccessGrant, Invitation, Scope, User, UserToken}

  setup %{conn: conn} do
    owner = user_fixture(%{role: "owner"})
    recipient = user_fixture(%{role: "member", people_read: false, content_read: false})
    alpha = project!("Alpha")
    beta = project!("Beta")

    %{
      conn: log_in_user(conn, owner),
      owner: owner,
      recipient: recipient,
      alpha: alpha,
      beta: beta
    }
  end

  test "dashboard structure is responsive and starts with compact lists instead of account forms",
       ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/configure/access")

    assert page_title(view) == "Access · ixway"
    assert has_element?(view, "#access-page.grid-cols-1")
    assert has_element?(view, "#access-account-panel.min-w-0")
    assert has_element?(view, "#access-users[phx-update='stream']", ctx.owner.email)
    assert has_element?(view, "#access-edit-user-#{ctx.recipient.id}", "Edit access")
    refute has_element?(view, "form[id^='account-update-']")
    refute has_element?(view, "#access-invite")
    assert has_element?(view, "#access-invitations-empty", "No pending invitations")
    view |> element("#access-invite-open") |> render_click()
    assert has_element?(view, "#invite-disclosures summary", "Disclosure permissions")
    assert has_element?(view, "#invite-disclosures", "Read captured request content")
    assert has_element?(view, "#invite-disclosures", "Roles do not automatically grant")

    assert has_element?(
             view,
             "#invite_project_id option[value='#{ctx.alpha.id}']",
             ctx.alpha.name
           )

    refute has_element?(view, "input[name='invite[project_id]'][type='text']")
  end

  test "the Docs button opens the open tab's section of the guide", ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/configure/access")

    assert has_element?(
             view,
             ~s(#access-docs[href="/docs/access#accounts-and-roles"] .hero-book-open)
           )

    {:ok, view, _html} = live(ctx.conn, ~p"/configure/access?tab=secrets")
    assert has_element?(view, ~s(#access-docs[href="/docs/access#secrets"]))
  end

  test "own account has no suspension action and its status cannot be selected away from active",
       ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/configure/access")
    refute has_element?(view, "#access-suspend-user-#{ctx.owner.id}")
    assert has_element?(view, "#access-suspend-user-#{ctx.recipient.id}[data-confirm]")
    view |> element("#access-edit-user-#{ctx.owner.id}") |> render_click()

    form = "#account-update-#{ctx.owner.id}"
    assert has_element?(view, form <> " select[name='account[status]'][disabled]")
    assert has_element?(view, form <> " select[name='account[status]'] option[value='active']")
    refute has_element?(view, form <> " select[name='account[status]'] option[value='suspended']")
    refute has_element?(view, form <> " select[name='account[status]'] option[value='closed']")
    refute has_element?(view, form <> " select[name='account[status]'] option[value='pending']")

    assert has_element?(
             view,
             form <> " input[type='hidden'][name='account[status]'][value='active']"
           )

    assert has_element?(view, "#access-self-status", "Another owner")
    assert has_element?(view, "#account-#{ctx.owner.id}_role-label", "Organization role")
    assert has_element?(view, "#access-save-account[data-confirm]")
  end

  test "disclosure checkboxes take their change", ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/configure/access")
    view |> element("#access-invite-open") |> render_click()
    view |> element("#access-edit-user-#{ctx.recipient.id}") |> render_click()
    view |> element("#access-account-add-project") |> render_click()

    for {details, form_id, params, field} <- [
          {"invite-disclosures", "access-invite", %{invite: %{people_read: "true"}},
           "invite[people_read]"},
          {"account-disclosures", "account-update-#{ctx.recipient.id}",
           %{account: %{content_read: "true"}}, "account[content_read]"},
          {"grant-disclosures", "access-grant", %{grant: %{export_aggregate: "true"}},
           "grant[export_aggregate]"}
        ] do
      view |> form("##{form_id}", params) |> render_change()
      assert has_element?(view, "##{details} input[name='#{field}'][checked]")
    end
  end

  test "selecting another account resets the editor to that account's current persisted permissions",
       ctx do
    other = user_fixture(%{role: "analyst", content_read: false})
    {:ok, view, _html} = live(ctx.conn, ~p"/configure/access")
    view |> element("#access-edit-user-#{ctx.recipient.id}") |> render_click()

    view
    |> form("#account-update-#{ctx.recipient.id}",
      account: %{role: "operator", content_read: "true"}
    )
    |> render_change()

    assert has_element?(
             view,
             "#account-update-#{ctx.recipient.id} input[name='account[content_read]'][checked]"
           )

    view |> element("#access-edit-user-#{other.id}") |> render_click()
    refute has_element?(view, "#account-update-#{ctx.recipient.id}")

    assert has_element?(
             view,
             "#account-update-#{other.id} select[name='account[role]'] option[value='analyst'][selected]"
           )

    refute has_element?(
             view,
             "#account-update-#{other.id} input[name='account[content_read]'][checked]"
           )

    view |> element("#access-close-account") |> render_click()
    refute has_element?(view, "#access-account-editor")
  end

  test "account save uses the selected version and refused changes preserve entered values",
       ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/configure/access")
    view |> element("#access-edit-user-#{ctx.recipient.id}") |> render_click()
    assert has_element?(view, "dialog#access-account-editor[phx-hook=EditDialog]")
    form_id = "#account-update-#{ctx.recipient.id}"

    render_submit(view, "update_user", %{
      "account" => %{
        "id" => ctx.recipient.id,
        "role" => "analyst",
        "content_read" => "true",
        "version" => to_string(ctx.recipient.access_version + 100)
      }
    })

    assert Repo.get!(User, ctx.recipient.id).role == "member"

    assert has_element?(
             view,
             form_id <> " select[name='account[role]'] option[value='analyst'][selected]"
           )

    assert has_element?(view, form_id <> " input[name='account[content_read]'][checked]")

    assert has_element?(
             view,
             "dialog#access-account-editor [role=alert]",
             "Your entries have been kept"
           )

    assert has_element?(
             view,
             form_id <> " input[name='account[version]'][value='#{ctx.recipient.access_version}']"
           )

    view |> form(form_id, account: %{role: "analyst", content_read: "true"}) |> render_submit()
    current = Repo.get!(User, ctx.recipient.id)
    assert current.role == "analyst"
    assert current.content_read
    assert current.access_version == ctx.recipient.access_version + 1

    refute has_element?(view, "dialog#access-account-editor")
    assert render(view) =~ "Account permissions saved."
  end

  test "invitation role changes guide the project scope and a created link can be copied and dismissed",
       ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/configure/access")
    view |> element("#access-invite-open") |> render_click()
    view |> form("#access-invite", invite: %{role: "project_admin"}) |> render_change()
    assert has_element?(view, "#invite_project_id[required]")
    assert has_element?(view, "#invite_project_id-label", "Project")

    email = unique_user_email()

    view
    |> form("#access-invite", invite: %{email: email, role: "project_admin", project_id: ""})
    |> render_submit()

    refute Repo.get_by(Invitation, email: email)
    assert render(view) =~ "Choose a project for this invitation"
    assert has_element?(view, "#invite_email[value='#{email}']")

    view
    |> form("#access-invite",
      invite: %{email: email, role: "project_admin", project_id: ctx.alpha.id}
    )
    |> render_submit()

    assert Repo.get_by!(Invitation, email: email).project_id == ctx.alpha.id

    assert has_element?(
             view,
             "#access-invitation-link-copy[data-copy-target='access-invitation-link-value']"
           )

    assert has_element?(view, "#access-invitation-link-value", "/users/register?invitation=")
    assert has_element?(view, "#access-invitations", email)
    refute has_element?(view, "#access-invitations a[href*='invitation=']")

    view |> element("#access-dismiss-invitation") |> render_click()
    refute has_element?(view, "#access-invitation")
    {:ok, reloaded, _html} = live(ctx.conn, ~p"/configure/access")
    refute has_element?(reloaded, "#access-invitation")
    assert has_element?(reloaded, "#access-invitations", email)

    reloaded |> element("#access-invite-open") |> render_click()
    reloaded |> form("#access-invite", invite: %{role: "owner"}) |> render_change()
    assert has_element?(reloaded, "#invite_project_id[disabled]")

    assert has_element?(
             reloaded,
             "#access-invite input[type='hidden'][name='invite[project_id]'][value='']"
           )
  end

  test "project grant creation, selected editing, and revocation use the account's dialog", ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/configure/access")
    view |> element("#access-edit-user-#{ctx.recipient.id}") |> render_click()
    view |> element("#access-account-add-project") |> render_click()

    view
    |> form("#access-grant",
      grant: %{
        user_id: ctx.recipient.id,
        project_id: ctx.alpha.id,
        role: "member",
        content_read: "true"
      }
    )
    |> render_submit()

    grant = Repo.get_by!(AccessGrant, user_id: ctx.recipient.id, project_id: ctx.alpha.id)
    assert grant.content_read
    assert has_element?(view, "#access-account-grant-#{grant.id}", ctx.alpha.name)
    view |> element("#access-edit-grant-#{grant.id}") |> render_click()
    refute has_element?(view, "#access-grant")
    assert has_element?(view, "#grant-update-#{grant.id} input[name='grant[version]'][value='1']")
    view |> form("#grant-update-#{grant.id}", grant: %{role: "analyst"}) |> render_submit()
    assert Repo.get!(AccessGrant, grant.id).role == "analyst"
    assert Repo.get!(AccessGrant, grant.id).lock_version == 2

    assert has_element?(
             view,
             "#access-revoke-grant-#{grant.id}[data-confirm][phx-value-version='2']"
           )

    view |> element("#access-revoke-grant-#{grant.id}") |> render_click()
    refute Repo.get(AccessGrant, grant.id)
    assert has_element?(view, "#access-account-projects-empty")
    refute has_element?(view, "#access-grant-editor")
  end

  test "sender sees provider acceptance or a manual fallback and only the real recipient is emailed",
       ctx do
    alias Ixway.AccountMailClient
    previous = Application.fetch_env!(:ixway, Ixway.Mailer)
    client = Application.fetch_env!(:swoosh, :api_client)

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Mailer, previous)
      Application.put_env(:swoosh, :api_client, client)
      Application.delete_env(:ixway, AccountMailClient)
    end)

    Application.put_env(:ixway, Ixway.Mailer, adapter: Swoosh.Adapters.Resend, api_key: "fixture")
    Application.put_env(:swoosh, :api_client, AccountMailClient)
    Application.put_env(:ixway, AccountMailClient, {self(), 422})
    {:ok, view, _} = live(ctx.conn, ~p"/configure/access")
    email = unique_user_email()
    view |> element("#access-invite-open") |> render_click()

    view
    |> form("#access-invite", invite: %{email: email, role: "member", email_link: true})
    |> render_submit()

    assert has_element?(view, "#access-invitation", "Email submission failed")
    assert has_element?(view, "#access-invitation-link-value")
    previous_invite = Repo.get_by!(Invitation, email: email)
    assert_receive {:probe_mail, %{to: [{"", ^email}]}}
    Application.put_env(:ixway, AccountMailClient, {self(), 200})
    view |> element("#access-replace-invite-#{previous_invite.id}") |> render_click()
    assert has_element?(view, "#access-invite-dialog", email)
    refute Repo.reload!(previous_invite).revoked_at
    view |> form("#access-invite", invite: %{email_link: true}) |> render_submit()
    assert has_element?(view, "#access-invitation", "Mail provider accepted")
    assert Repo.reload!(previous_invite).revoked_at
    assert_receive {:probe_mail, %{to: [{"", ^email}], text_body: body}}
    assert body =~ "/users/register?invitation="
    refute_receive {:probe_mail, _}
  end

  test "expired invitations remain revocable and do not inflate the pending count", ctx do
    {:ok, {invitation, _token}} =
      Access.invite(Scope.for_user(ctx.owner), %{email: unique_user_email()})

    Repo.update!(
      Changeset.change(invitation, expires_at: DateTime.add(DateTime.utc_now(:second), -60))
    )

    {:ok, view, _html} = live(ctx.conn, ~p"/configure/access")

    assert has_element?(view, "#access-expired-invitations", invitation.email)
    refute has_element?(view, "#access-invitations", invitation.email)
    assert has_element?(view, "#access-invitations-empty", "No pending invitations")

    assert render(view) =~ "0 pending"
    assert has_element?(view, "#access-revoke-invite-#{invitation.id}[data-confirm]")
    view |> element("#access-revoke-invite-#{invitation.id}") |> render_click()
    assert Repo.get!(Invitation, invitation.id).revoked_at
    assert has_element?(view, "#access-invitations-empty")
  end

  test "pending invitations use the shared grid across the full admitted population", ctx do
    serial = System.unique_integer([:positive])

    for n <- 1..26 do
      email = "grid-#{serial}-#{String.pad_leading(to_string(n), 2, "0")}@example.com"

      assert {:ok, {_invitation, _token}} =
               Access.invite(Scope.for_user(ctx.owner), %{email: email})
    end

    {:ok, view, _html} = live(ctx.conn, ~p"/configure/access")
    grid = IxwayWeb.GridHelpers.grid_id(view, "access-invitations")
    assert Masu.Test.total(view, grid) == 26
    Masu.Test.sort(view, grid, {:email, :asc})
    assert length(Masu.Test.page(view, grid, 2)) == 1
    assert [%{"email" => email}] = IxwayWeb.GridHelpers.page_rows(view, "access-invitations")
    assert email == "grid-#{serial}-26@example.com"
    Masu.Test.filter(view, grid, [{:email, :contains, "-26@"}])
    assert Masu.Test.total(view, grid) == 1
    assert [%{"email" => ^email}] = IxwayWeb.GridHelpers.page_rows(view, "access-invitations")
  end

  test "account search spans the scoped corpus and pagination keeps the table compact", ctx do
    for number <- 1..28 do
      Repo.insert!(%User{
        email: "team-#{number}-#{System.unique_integer([:positive])}@example.com",
        role: "member",
        status: "active",
        confirmed_at: DateTime.utc_now(:second)
      })
    end

    {:ok, view, _html} = live(ctx.conn, ~p"/configure/access")
    assert has_element?(view, "#access-users-pager", "1–25 of 30")
    view |> element("#access-users-pager-next") |> render_click()
    assert has_element?(view, "#access-users-pager", "26–30 of 30")
    view |> form("#access-search", search: %{query: ctx.recipient.email}) |> render_change()
    assert has_element?(view, "#access-users", ctx.recipient.email)
    refute has_element?(view, "#access-users", ctx.owner.email)
    refute has_element?(view, "#access-users-pager")
    view |> form("#access-search", search: %{query: "no-such-account"}) |> render_change()
    assert has_element?(view, "#access-accounts-empty", "No matching accounts")
  end

  test "project administrators see human project choices and cannot inspect outside accounts or grants",
       ctx do
    manager = user_fixture(%{role: "member"})
    outsider = user_fixture(%{role: "member"})

    Repo.insert!(%AccessGrant{
      user_id: manager.id,
      project_id: ctx.alpha.id,
      role: "project_admin"
    })

    managed =
      Repo.insert!(%AccessGrant{
        user_id: ctx.recipient.id,
        project_id: ctx.alpha.id,
        role: "member"
      })

    outside =
      Repo.insert!(%AccessGrant{user_id: outsider.id, project_id: ctx.beta.id, role: "member"})

    {:ok, view, html} = live(log_in_user(build_conn(), manager), ~p"/configure/access")
    refute html =~ outsider.email
    refute html =~ ctx.beta.name
    view |> element("#access-invite-open") |> render_click()

    assert has_element?(
             view,
             "#invite_project_id[required] option[value='#{ctx.alpha.id}']",
             ctx.alpha.name
           )

    refute has_element?(view, "#invite_role option[value='owner']")
    refute has_element?(view, "#invite_role option[value='operator']")
    view |> element("#access-close-invite") |> render_click()
    render_click(view, "select", %{"kind" => "account", "id" => ctx.owner.id})
    refute has_element?(view, "#access-account-editor")
    render_click(view, "select", %{"kind" => "grant", "id" => outside.id})
    refute has_element?(view, "#grant-update-#{outside.id}")

    # A project administrator opens an account for its project access only.
    view |> element("#access-edit-user-#{ctx.recipient.id}") |> render_click()
    refute has_element?(view, "#account-update-#{ctx.recipient.id}")
    refute has_element?(view, "#access-account-person")
    view |> element("#access-edit-grant-#{managed.id}") |> render_click()
    assert has_element?(view, "#grant-update-#{managed.id}")
  end

  test "stale sessions can search and open editors while mutation controls request reauthentication",
       ctx do
    token = get_session(ctx.conn, :user_token)

    Repo.update_all(from(t in UserToken, where: t.token == ^token),
      set: [authenticated_method: "magic_link", mfa_verified_at: nil]
    )

    {:ok, view, _html} = live(ctx.conn, ~p"/configure/access")
    assert has_element?(view, "#access-reauthenticate a", "Sign in again")
    view |> form("#access-search", search: %{query: ctx.recipient.email}) |> render_change()
    view |> element("#access-edit-user-#{ctx.recipient.id}") |> render_click()
    assert has_element?(view, "#access-save-account[disabled]")
    view |> element("#access-account-add-project") |> render_click()
    assert has_element?(view, "#access-save-grant[disabled]")
    view |> element("#access-invite-open") |> render_click()
    assert has_element?(view, "#access-create-invitation[disabled]")
    assert Process.alive?(view.pid)
  end

  test "malformed events keep the connection and authority state intact and valid forms still work",
       ctx do
    grant =
      Repo.insert!(%AccessGrant{
        user_id: ctx.recipient.id,
        project_id: ctx.alpha.id,
        role: "member"
      })

    {:ok, {invitation, _token}} =
      Access.invite(Scope.for_user(ctx.owner), %{email: unique_user_email()})

    {:ok, view, _html} = live(ctx.conn, ~p"/configure/access")
    view |> element("#access-edit-user-#{ctx.recipient.id}") |> render_click()
    before = Repo.get!(User, ctx.recipient.id)
    allowed = Repo.aggregate(from(a in AccessAudit, where: a.outcome == "allowed"), :count)

    # Form events URL-encode values: numbers become strings and empty maps/lists
    # disappear. Hook events preserve the literal types a forged socket frame can send.
    for query <- [nil, 42, [], %{}] do
      render_hook(view, "filter", %{"search" => %{"query" => query}})
    end

    for field <- ~w(invite account grant),
        params <- [nil, [], %{"role" => []}, %{"role" => %{}}] do
      render_hook(view, "validate", %{field => params})
    end

    for {event, field} <- [
          {"invite", "invite"},
          {"update_user", "account"},
          {"put_grant", "grant"}
        ] do
      render_hook(view, event, %{field => []})
    end

    render_hook(view, "paginate", %{"table" => "access-users", "page" => []})
    render_hook(view, "page_size", %{"table" => "access-users", "per_page" => %{}})

    for version <- [nil, ctx.recipient.access_version, [], %{}, "0", "invalid"] do
      render_hook(view, "suspend", %{"id" => ctx.recipient.id, "version" => version})
      render_hook(view, "revoke_grant", %{"id" => grant.id, "version" => version})

      render_hook(view, "update_user", %{
        "account" => %{"id" => ctx.recipient.id, "version" => version, "role" => "owner"}
      })

      render_hook(view, "put_grant", %{
        "grant" => %{
          "user_id" => ctx.recipient.id,
          "project_id" => ctx.beta.id,
          "version" => version,
          "role" => "member"
        }
      })
    end

    assert Repo.get!(User, ctx.recipient.id) == before
    assert Repo.get!(AccessGrant, grant.id) == grant
    refute Repo.get_by(AccessGrant, user_id: ctx.recipient.id, project_id: ctx.beta.id)
    assert is_nil(Repo.get!(Invitation, invitation.id).revoked_at)

    assert Repo.aggregate(from(a in AccessAudit, where: a.outcome == "allowed"), :count) ==
             allowed

    assert Process.alive?(view.pid)

    view
    |> form("#account-update-#{ctx.recipient.id}", account: %{role: "analyst"})
    |> render_submit()

    assert Repo.get!(User, ctx.recipient.id).role == "analyst"
    assert Process.alive?(view.pid)
  end

  test "clearing another account's role or status fails safely and a valid native form still saves",
       ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/configure/access")
    view |> element("#access-edit-user-#{ctx.recipient.id}") |> render_click()
    before = Repo.get!(User, ctx.recipient.id)
    sessions = Repo.all(from t in UserToken, where: t.user_id == ^before.id, order_by: t.id)
    allowed = Repo.aggregate(from(a in AccessAudit, where: a.outcome == "allowed"), :count)

    render_hook(view, "validate", %{"account" => %{"role" => "", "content_read" => "true"}})
    assert has_element?(view, "#account-#{before.id}_role[aria-invalid=true]")

    assert has_element?(
             view,
             "#account-update-#{before.id} .ix-field:has(#account-#{before.id}_role) > p.text-error"
           )

    assert has_element?(
             view,
             "#account-update-#{before.id} input[name='account[content_read]'][checked]"
           )

    for field <- ~w(role status), value <- [nil, "", " "] do
      render_hook(view, "update_user", %{
        "account" => %{
          "id" => before.id,
          "version" => to_string(before.access_version),
          "content_read" => "true",
          field => value
        }
      })

      assert Repo.get!(User, before.id) == before

      assert Repo.all(from t in UserToken, where: t.user_id == ^before.id, order_by: t.id) ==
               sessions

      assert Repo.aggregate(from(a in AccessAudit, where: a.outcome == "allowed"), :count) ==
               allowed

      # Role is a picker (its error state is on its summary); status is a select.
      assert has_element?(view, "#account-#{before.id}_#{field}.select-error") or
               has_element?(view, "#account-#{before.id}_#{field} .select-error")

      assert has_element?(
               view,
               "#account-update-#{before.id} label[for='account-#{before.id}_#{field}'] + p.text-error"
             ) or
               has_element?(
                 view,
                 "#account-update-#{before.id} .ix-field:has(#account-#{before.id}_#{field}) > p.text-error"
               )

      assert has_element?(
               view,
               "#account-update-#{before.id} input[name='account[content_read]'][checked]"
             )

      assert render(view) =~ "Check the highlighted fields"
      assert Process.alive?(view.pid)
    end

    view
    |> form("#account-update-#{before.id}", account: %{role: "analyst", status: "active"})
    |> render_submit()

    current = Repo.get!(User, before.id)
    assert current.role == "analyst"
    assert current.status == "active"
    assert current.access_version == before.access_version + 1
    assert current.content_read

    assert Repo.all(from t in UserToken, where: t.user_id == ^before.id, order_by: t.id) ==
             sessions

    assert Process.alive?(view.pid)
  end

  defp project!(name) do
    {:ok, project} =
      Execution.create_project(%{
        name: "#{name} #{System.unique_integer([:positive])}",
        slug: "access-ux-#{System.unique_integer([:positive])}"
      })

    project
  end
end
