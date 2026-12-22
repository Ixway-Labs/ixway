defmodule IxwayWeb.AccessAccountsListTest do
  @moduledoc """
  Settings › Access as one list of accounts: the
  same sidebar as every Configure area, an account's projects and person on
  its row, its project access edited from its own dialog, and each project's
  members on the Projects tab. Every write stays on `Ixway.Access`'s checked
  path, so the forged-event tests here hold whatever the page offers.
  """
  use IxwayWeb.ConnCase, async: false

  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.{Access, Execution, Org, Repo}
  alias Ixway.Accounts.{AccessGrant, Invitation, Scope, User}

  setup %{conn: conn} do
    owner = user_fixture(%{role: "owner"})
    member = user_fixture(%{role: "member", people_read: false, content_read: false})
    loner = user_fixture(%{role: "member"})
    alpha = project!("Alpha")
    beta = project!("Beta")
    grant = Repo.insert!(%AccessGrant{user_id: member.id, project_id: alpha.id, role: "member"})

    %{
      conn: log_in_user(conn, owner),
      owner: owner,
      member: member,
      loner: loner,
      alpha: alpha,
      beta: beta,
      grant: grant
    }
  end

  describe "the page shell" do
    test "draws the Configure sidebar, titled Access, with a Docs button", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/configure/access")

      assert page_title(view) == "Access · ixway"
      assert has_element?(view, "#access-page[class*='lg:grid-cols-[13rem_minmax(0,1fr)]']")
      assert has_element?(view, "#access-page > nav#access-tabs.ix-settings-nav")
      refute has_element?(view, "#access-tabs.tabs")
      assert has_element?(view, "#access-tab-accounts[aria-current=page]", "Accounts")
      assert has_element?(view, "#access-docs[aria-label] .hero-book-open")
      refute has_element?(view, "#access-accounts-tab h2", "Accounts")
    end

    test "the permission matrix covers every role and capability", ctx do
      {:ok, view, _} = live(ctx.conn, ~p"/configure/access")
      assert has_element?(view, "#user-role", "Owner")

      refute has_element?(view, "#role-permissions")
      view |> element("#access-tab-permissions") |> render_click()
      assert_patch(view, "/configure/access?tab=permissions")
      assert has_element?(view, "#access-tab-permissions[aria-current=page]", "Permissions")
      refute has_element?(view, "#access-accounts-tab")

      rows =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#role-permissions tbody tr")

      counts =
        for row <- rows,
            do: row |> LazyHTML.query("td:not([data-permission=unavailable])") |> Enum.count()

      assert counts == Enum.sort(counts, :desc)
      assert hd(counts) > List.last(counts)

      for action <- Access.actions(), role <- Access.roles() do
        assert has_element?(
                 view,
                 "#permission-#{action} td[data-role='#{role}'][data-permission='#{Access.role_permission(role, action)}']"
               )
      end

      assert has_element?(
               view,
               "#permission-configure_gateway td[data-role=operator][data-permission=allowed]"
             )

      assert has_element?(view, "#permission-content_read td[data-role=finance]", "Unavailable")

      assert has_element?(
               view,
               "#permission-content_read td[data-role=analyst][data-permission=grant] .sr-only"
             )
    end

    test "Configure areas share section navigation and Gateway Routing uses page tabs", ctx do
      {:ok, settings, _html} = live(ctx.conn, ~p"/configure/pricing")
      {:ok, access, _html} = live(ctx.conn, ~p"/configure/access")
      {:ok, routing, _html} = live(ctx.conn, ~p"/configure/routing")

      assert has_element?(settings, "nav#settings-sections.ix-settings-nav.xl\\:grid-cols-1")
      assert has_element?(access, "nav#access-tabs.ix-settings-nav.xl\\:grid-cols-1")

      assert has_element?(
               routing,
               "nav#settings-sections.ix-tabs #settings-tab-profiles[aria-current=page]"
             )
    end
  end

  describe "one list of accounts" do
    test "has no separate project access panel, and shows each account's projects", ctx do
      Repo.insert!(%AccessGrant{user_id: ctx.member.id, project_id: ctx.beta.id, role: "analyst"})
      {:ok, view, _html} = live(ctx.conn, ~p"/configure/access")

      refute has_element?(view, "#access-project-panel")
      refute has_element?(view, "#access-grants")

      projects = "#access-user-#{ctx.member.id}-projects"
      assert has_element?(view, projects, ctx.alpha.name)
      assert has_element?(view, projects, "Member")
      assert has_element?(view, projects, ctx.beta.name)
      assert has_element?(view, "#access-user-#{ctx.owner.id}-projects", "All projects")
      assert has_element?(view, "#access-user-#{ctx.loner.id}-projects", "—")
    end

    test "names the person linked to each account, with their unit", ctx do
      admin = Access.scope(ctx.owner)
      {:ok, unit} = Org.create_unit(%{name: "Platform", kind: "team"})
      {:ok, ada} = Org.create_principal(%{kind: "human", display_name: "Ada Lovelace"})
      {:ok, _} = Org.create_membership(%{principal_id: ada.id, org_unit_id: unit.id})
      {:ok, _} = Org.link_account(admin, ada.id, ctx.member.id)

      {:ok, view, _html} = live(ctx.conn, ~p"/configure/access")

      assert has_element?(view, "#access-user-#{ctx.member.id}-person", "Ada Lovelace")
      assert has_element?(view, "#access-user-#{ctx.member.id}-person", "Platform")
      assert has_element?(view, "#access-user-#{ctx.loner.id}-person", "—")
    end

    test "a row's click opens the account dialog and its ⋯ menu holds every act", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/configure/access")

      assert has_element?(view, "#access-user-#{ctx.member.id} a[data-row-link]")
      menu = "#access-user-#{ctx.member.id}-menu"
      assert has_element?(view, "#{menu}-button[aria-label='Actions for #{ctx.member.email}']")
      assert has_element?(view, "#{menu}-items #access-edit-user-#{ctx.member.id}", "Edit access")
      assert has_element?(view, "#{menu}-items #access-add-project-#{ctx.member.id}")
      assert has_element?(view, "#{menu}-items #access-offboarding-#{ctx.member.id}")

      assert has_element?(
               view,
               "#{menu}-items #access-suspend-user-#{ctx.member.id}.text-error[data-confirm]"
             )

      view |> element("#access-user-#{ctx.member.id} a[data-row-link]") |> render_click()
      assert has_element?(view, "dialog#access-account-editor")
      assert has_element?(view, "#account-update-#{ctx.member.id}")
    end

    test "the account dialog lists its project access, and edits and removes it", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/configure/access")
      view |> element("#access-edit-user-#{ctx.member.id}") |> render_click()

      row = "#access-account-grant-#{ctx.grant.id}"
      assert has_element?(view, "#access-account-projects #{row}", ctx.alpha.name)
      assert has_element?(view, row, "Member")
      assert has_element?(view, row, "No expiry")

      view |> element("#access-edit-grant-#{ctx.grant.id}") |> render_click()
      assert has_element?(view, "dialog#access-grant-editor #grant-update-#{ctx.grant.id}")
      view |> form("#grant-update-#{ctx.grant.id}", grant: %{role: "analyst"}) |> render_submit()
      assert Repo.get!(AccessGrant, ctx.grant.id).role == "analyst"
      refute has_element?(view, "dialog#access-grant-editor")
      assert has_element?(view, "dialog#access-account-editor #{row}", "Analyst")

      assert has_element?(view, "#access-revoke-grant-#{ctx.grant.id}.text-error[data-confirm]")
      view |> element("#access-revoke-grant-#{ctx.grant.id}") |> render_click()
      refute Repo.get(AccessGrant, ctx.grant.id)
      refute has_element?(view, row)
      assert has_element?(view, "#access-account-projects-empty")
    end

    test "Add to project opens the grant dialog with the account chosen", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/configure/access")
      refute has_element?(view, "#access-grant-editor")

      view |> element("#access-add-project-#{ctx.loner.id}") |> render_click()

      assert has_element?(
               view,
               "dialog#access-grant-editor #access-grant-account",
               ctx.loner.email
             )

      assert has_element?(
               view,
               "#access-grant input[type=hidden][name='grant[user_id]'][value='#{ctx.loner.id}']"
             )

      view
      |> form("#access-grant", grant: %{project_id: ctx.beta.id, role: "analyst"})
      |> render_submit()

      assert Repo.get_by!(AccessGrant, user_id: ctx.loner.id, project_id: ctx.beta.id).role ==
               "analyst"

      refute has_element?(view, "#access-grant-editor")
      assert has_element?(view, "#access-user-#{ctx.loner.id}-projects", ctx.beta.name)
    end

    test "the account dialog's Add to project preselects the account", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/configure/access")
      view |> element("#access-edit-user-#{ctx.member.id}") |> render_click()
      view |> element("#access-account-add-project") |> render_click()

      assert has_element?(
               view,
               "#access-grant input[type=hidden][name='grant[user_id]'][value='#{ctx.member.id}']"
             )

      view |> element("#access-close-grant") |> render_click()
      refute has_element?(view, "#access-grant-editor")
      assert has_element?(view, "dialog#access-account-editor")
    end

    test "an unlinked account's dialog points to People rather than linking here", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/configure/access")
      view |> element("#access-edit-user-#{ctx.loner.id}") |> render_click()

      assert has_element?(view, "#access-account-person", "Not linked to a person")

      assert has_element?(
               view,
               "#access-account-person a[href='/configure/organization?tab=people']"
             )
    end

    test "Invite opens the invitation form in a dialog", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/configure/access")

      refute has_element?(view, "#access-invite")
      assert has_element?(view, "#access-account-panel #access-invite-open", "Invite")
      view |> element("#access-invite-open") |> render_click()
      assert has_element?(view, "dialog#access-invite-dialog #access-invite")

      email = unique_user_email()

      view
      |> form("#access-invite", invite: %{email: email, role: "member", project_id: ctx.alpha.id})
      |> render_submit()

      assert Repo.get_by!(Invitation, email: email)
      refute has_element?(view, "#access-invite-dialog")
      assert has_element?(view, "#access-invitation-link-value")
    end

    test "each pending invitation revokes from its ⋯ menu", ctx do
      {:ok, {invitation, _token}} =
        Access.invite(Scope.for_user(ctx.owner), %{email: unique_user_email()})

      {:ok, view, _html} = live(ctx.conn, ~p"/configure/access")

      assert has_element?(
               view,
               "#pending-invite-#{invitation.id}-menu-items #access-revoke-invite-#{invitation.id}[data-confirm]"
             )

      view |> element("#access-revoke-invite-#{invitation.id}") |> render_click()
      assert Repo.get!(Invitation, invitation.id).revoked_at
    end

    test "Suspend from the menu suspends the account", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/configure/access")
      view |> element("#access-suspend-user-#{ctx.member.id}") |> render_click()
      assert Repo.get!(User, ctx.member.id).status == "suspended"
    end

    test "Offboarding impact opens the account with its impact shown", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/configure/access")
      view |> element("#access-offboarding-#{ctx.member.id}") |> render_click()

      assert has_element?(view, "dialog#access-account-editor #access-offboarding-summary")
    end
  end

  describe "project members on the Projects tab" do
    test "lists each project's members and adds one with the project chosen", ctx do
      {:ok, view, _html} = live(ctx.conn, "/configure/access?tab=projects")
      view |> element("#project-item-#{ctx.alpha.id} button") |> render_click()

      members = "#project-members-#{ctx.alpha.id}"
      assert has_element?(view, "#{members} summary", "Members (1)")
      assert has_element?(view, "#project-member-#{ctx.grant.id}", ctx.member.email)
      assert has_element?(view, "#project-member-#{ctx.grant.id}", "Member")

      assert has_element?(
               view,
               "#project-member-#{ctx.grant.id}-menu-items #project-member-#{ctx.grant.id}-role"
             )

      assert has_element?(view, "#project-member-#{ctx.grant.id}-remove.text-error[data-confirm]")

      view |> element("#project-members-add-#{ctx.alpha.id}") |> render_click()

      assert has_element?(
               view,
               "dialog#access-grant-editor #access-grant-project",
               ctx.alpha.name
             )

      view
      |> form("#access-grant", grant: %{user_id: ctx.loner.id, role: "member"})
      |> render_submit()

      assert Repo.get_by!(AccessGrant, user_id: ctx.loner.id, project_id: ctx.alpha.id)
      assert has_element?(view, "#{members} summary", "Members (2)")
    end

    test "changes a member's role and removes a member", ctx do
      {:ok, view, _html} = live(ctx.conn, "/configure/access?tab=projects")
      view |> element("#project-item-#{ctx.alpha.id} button") |> render_click()

      view |> element("#project-member-#{ctx.grant.id}-role") |> render_click()
      view |> form("#grant-update-#{ctx.grant.id}", grant: %{role: "analyst"}) |> render_submit()
      assert Repo.get!(AccessGrant, ctx.grant.id).role == "analyst"
      assert has_element?(view, "#project-member-#{ctx.grant.id}", "Analyst")

      view |> element("#project-member-#{ctx.grant.id}-remove") |> render_click()
      refute Repo.get(AccessGrant, ctx.grant.id)
      refute has_element?(view, "#project-member-#{ctx.grant.id}")
    end
  end

  describe "forged events" do
    setup ctx do
      admin = user_fixture(%{role: "member", people_read: false, content_read: false})

      Repo.insert!(%AccessGrant{
        user_id: admin.id,
        project_id: ctx.alpha.id,
        role: "project_admin"
      })

      %{admin_conn: log_in_user(build_conn(), admin), admin: admin}
    end

    test "a project admin cannot open a grant dialog on another project or its grants", ctx do
      outside =
        Repo.insert!(%AccessGrant{user_id: ctx.loner.id, project_id: ctx.beta.id, role: "member"})

      {:ok, view, _html} = live(ctx.admin_conn, ~p"/configure/access")

      render_click(view, "open_grant", %{"project_id" => ctx.beta.id})
      refute has_element?(view, "#access-grant-editor")

      render_click(view, "open_grant", %{"id" => outside.id})
      refute has_element?(view, "#grant-update-#{outside.id}")

      render_click(view, "open_grant", %{"user_id" => ctx.owner.id})
      refute has_element?(view, "#access-grant-editor")

      render_click(view, "revoke_grant", %{"id" => outside.id, "version" => "1"})
      assert Repo.get(AccessGrant, outside.id)
    end

    test "a project admin cannot add a member beyond their project or the bits they hold", ctx do
      {:ok, view, _html} = live(ctx.admin_conn, "/configure/access?tab=projects")
      assert has_element?(view, "#project-members-add-#{ctx.alpha.id}")
      refute has_element?(view, "#project-members-#{ctx.beta.id}")

      view |> element("#project-members-add-#{ctx.alpha.id}") |> render_click()

      render_submit(view, "put_grant", %{
        "grant" => %{"user_id" => ctx.loner.id, "project_id" => ctx.beta.id, "role" => "member"}
      })

      render_submit(view, "put_grant", %{
        "grant" => %{
          "user_id" => ctx.loner.id,
          "project_id" => ctx.alpha.id,
          "role" => "member",
          "people_read" => "true"
        }
      })

      refute Repo.get_by(AccessGrant, user_id: ctx.loner.id, project_id: ctx.beta.id)
      refute Repo.get_by(AccessGrant, user_id: ctx.loner.id, project_id: ctx.alpha.id)
    end

    test "an account that does not manage access cannot open or submit the new dialogs", ctx do
      operator = user_fixture(%{role: "operator"})
      {:ok, view, _html} = live(log_in_user(build_conn(), operator), ~p"/configure/access")
      before = Repo.aggregate(AccessGrant, :count)

      render_click(view, "open_invite", %{})
      refute has_element?(view, "#access-invite-dialog")
      render_click(view, "open_grant", %{"project_id" => ctx.alpha.id})
      refute has_element?(view, "#access-grant-editor")
      render_click(view, "open_grant", %{"id" => ctx.grant.id})
      refute has_element?(view, "#access-grant-editor")
      render_click(view, "select", %{"kind" => "account", "id" => ctx.member.id})
      refute has_element?(view, "#access-account-editor")

      render_submit(view, "put_grant", %{
        "grant" => %{"user_id" => ctx.loner.id, "project_id" => ctx.alpha.id, "role" => "member"}
      })

      render_click(view, "revoke_grant", %{"id" => ctx.grant.id, "version" => "1"})

      assert Repo.aggregate(AccessGrant, :count) == before
      assert Repo.get(AccessGrant, ctx.grant.id)
    end
  end

  defp project!(name) do
    {:ok, project} =
      Execution.create_project(%{
        name: "#{name} #{System.unique_integer([:positive])}",
        slug: "access-list-#{System.unique_integer([:positive])}"
      })

    project
  end
end
