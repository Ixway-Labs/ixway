defmodule IxwayWeb.AccessSigninTest do
  @moduledoc "Security settings use the Access tab and the shared review flow."

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures
  import IxwayWeb.ConfigureReview
  import Phoenix.LiveViewTest

  alias Ixway.Accounts.{AccessGrant, Scope, UserToken}
  alias Ixway.Execution
  alias Ixway.Operator.{Setting, Settings, SettingsCache}
  alias Ixway.Repo
  alias Ixway.Setup.Readiness
  alias IxwayWeb.Configure.{AccessSignin, Search}

  @all "security.require_mfa_for_all_roles"
  @authority "security.require_mfa_for_authority_roles"
  @idle "security.browser_session_idle_minutes"
  @mcp_oauth "security.control_mcp_oauth_enabled"

  setup do
    on_exit(fn ->
      Enum.each([@all, @authority, @idle, @mcp_oauth], &SettingsCache.delete/1)
    end)
  end

  defp signed_in(conn, role) do
    user = user_fixture(%{role: role})
    %{conn: log_in_user(conn, user), user: user}
  end

  defp stage(view, selector, params), do: view |> form(selector, params) |> render_change()

  defp expire(user) do
    Repo.update_all(from(t in UserToken, where: t.user_id == ^user.id),
      set: [authenticated_method: "magic_link", mfa_verified_at: nil]
    )
  end

  defp return_to(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#review-verify-form input[name='user[return_to]']")
    |> LazyHTML.attribute("value")
    |> hd()
  end

  describe "who changes the policy" do
    test "the security.* keys save under configure_signin" do
      for key <- [@all, @authority, @idle, @mcp_oauth],
          do: assert(Settings.authority(key) == :configure_signin)
    end

    test "an operator sees Control MCP OAuth off and enables it through review", %{conn: conn} do
      %{conn: conn} = signed_in(conn, "operator")
      {:ok, view, _} = live(conn, ~p"/configure/access?tab=security")
      row = "#setting-security-control_mcp_oauth_enabled"
      toggle = "#value-security-control_mcp_oauth_enabled"

      assert has_element?(view, row, "Control MCP OAuth")
      assert has_element?(view, toggle)
      refute has_element?(view, toggle <> "[checked]")

      stage(view, row, setting: %{value: "true"})
      refute Settings.control_mcp_oauth_enabled?()

      save_review(view)
      assert Settings.control_mcp_oauth_enabled?()
      assert has_element?(view, toggle <> "[checked]")
    end

    test "a security admin reviews and saves a browser inactivity preset", %{conn: conn} do
      %{conn: conn} = signed_in(conn, "security_admin")
      {:ok, view, _} = live(conn, ~p"/configure/access?tab=security")
      select = "#value-security-browser_session_idle_minutes"

      assert has_element?(view, select <> " option[value='60'][selected]", "1 hour")
      assert has_element?(view, select <> " option[value='240']", "4 hours")

      stage(view, "#setting-security-browser_session_idle_minutes", setting: %{value: "30"})
      assert has_element?(view, "#review-bar-count", "1 unsaved change")
      assert Settings.value!(@idle) == 60

      save_review(view)
      assert Settings.value!(@idle) == 30
      assert has_element?(view, select <> " option[value='30'][selected]", "30 minutes")
    end

    test "owners, operators and security admins hold it; no other role does" do
      for role <- ~w(owner operator security_admin) do
        scope = Scope.for_user(user_fixture(%{role: role}))
        assert Ixway.Access.allowed?(scope, :configure_signin), role
      end

      for role <- ~w(finance leader analyst member) do
        scope = Scope.for_user(user_fixture(%{role: role}))
        refute Ixway.Access.allowed?(scope, :configure_signin), role

        assert {:error, :forbidden} = Settings.put_checked(scope, @authority, true, nil, "test"),
               role
      end
    end

    test "the all-role switch previews, saves and releases the inherited requirement", %{
      conn: conn
    } do
      %{conn: conn} = signed_in(conn, "security_admin")
      {:ok, view, _} = live(conn, ~p"/configure/access?tab=security")
      selector = "#value-security-require_mfa_for_authority_roles"
      refute has_element?(view, selector <> "[checked]")
      refute has_element?(view, "#settings-advanced-security")

      stage(view, "#setting-security-require_mfa_for_authority_roles", setting: %{value: "true"})
      stage(view, "#setting-security-require_mfa_for_all_roles", setting: %{value: "true"})
      assert has_element?(view, selector <> "[checked][disabled]")
      assert has_element?(view, "#review-bar-count", "1 unsaved change")
      save_review(view)
      assert Settings.value!(@all)
      assert has_element?(view, selector <> "[checked][disabled]")

      stage(view, "#setting-security-require_mfa_for_all_roles", setting: %{value: "false"})
      refute has_element?(view, selector <> "[disabled]")
      refute has_element?(view, selector <> "[checked]")
      save_review(view)
      refute Settings.value!(@all)
    end

    test "a draft stays with Security while the reader visits another tab", %{conn: conn} do
      %{conn: conn} = signed_in(conn, "security_admin")
      {:ok, view, _} = live(conn, ~p"/configure/access?tab=security")
      stage(view, "#setting-security-require_mfa_for_authority_roles", setting: %{value: "true"})

      view |> element("#access-tab-secrets") |> render_click()
      refute has_element?(view, "#review-bar")
      assert has_element?(view, "#access-tab-security-staged", "1 unsaved")

      view |> element("#access-tab-security") |> render_click()
      assert has_element?(view, "#review-bar-count", "1 unsaved change")
      refute Repo.get(Setting, @authority)
    end

    test "an operator keeps it", %{conn: conn} do
      %{conn: conn} = signed_in(conn, "operator")
      {:ok, view, _} = live(conn, ~p"/configure/access?tab=security")

      stage(view, "#setting-security-require_mfa_for_authority_roles", setting: %{value: "true"})
      save_review(view)

      assert Settings.value!(@authority)
    end

    test "a project admin, who opens Access, has no Security tab and forged events save nothing",
         %{conn: conn} do
      admin = user_fixture(%{role: "project_admin", people_read: false, content_read: false})
      {:ok, project} = Execution.create_project(%{name: "Signin forged", slug: "signin-forged"})
      Repo.insert!(%AccessGrant{user_id: admin.id, project_id: project.id, role: "project_admin"})

      {:ok, view, _} = live(log_in_user(conn, admin), ~p"/configure/access?tab=security")
      refute has_element?(view, "#access-tab-security")
      refute has_element?(view, "#access-security-settings")

      for event <- ~w(stage_setting save_draft) do
        render_hook(view, event, %{
          "setting" => %{"key" => @authority, "value" => "600", "revision" => "0"}
        })
      end

      refute Repo.get(Setting, @authority)
    end

    test "a setting from another page cannot be staged on Sign-in", %{conn: conn} do
      %{conn: conn} = signed_in(conn, "security_admin")
      {:ok, view, _} = live(conn, ~p"/configure/access?tab=security")

      render_change(view, "stage_setting", %{
        "setting" => %{"key" => "gateway.raw_capture", "value" => "false", "revision" => "0"}
      })

      refute has_element?(view, "#review-bar")

      stage(view, "#setting-security-require_mfa_for_authority_roles", setting: %{value: "true"})
      assert has_element?(view, "#review-bar-count", "1 unsaved change")
      save_review(view)

      assert Settings.value!(@authority)
      refute Repo.get(Setting, "gateway.raw_capture")
    end
  end

  test "Access routes every Sign-in event to its module" do
    source = File.read!("lib/ixway_web/live/access_live.ex")
    [_, list] = Regex.run(~r/@signin_events ~w\(([^)]*)\)/, source)

    assert Enum.sort(String.split(list)) ==
             Enum.sort(AccessSignin.events())
  end

  describe "a lapsed sign-in (ADR-0251 decision 4)" do
    test "Save verifies in place, and the draft saves after it", %{conn: conn} do
      %{conn: conn, user: user} = signed_in(conn, "security_admin")
      user = set_password(user)
      conn = log_in_user(conn, authenticated_fixture(user))

      {:ok, view, _} = live(conn, ~p"/configure/access?tab=security")
      stage(view, "#setting-security-require_mfa_for_authority_roles", setting: %{value: "true"})
      expire(user)

      save_review(view)

      assert has_element?(view, "#review-verify-form")
      refute Repo.get(Setting, @authority)

      verify =
        form(view, "#review-verify-form",
          user: %{email: user.email, return_to: return_to(view), password: valid_user_password()}
        )

      render_submit(verify)
      signed_in = follow_trigger_action(verify, conn)
      destination = redirected_to(signed_in)
      assert destination =~ "/configure/access?draft="
      assert destination =~ "tab=security"

      {:ok, returned, _} = live(signed_in, destination)
      render(returned)

      assert Settings.value!(@authority)
      refute has_element?(returned, "#review-bar")
    end
  end

  describe "where it moved from" do
    setup %{conn: conn}, do: signed_in(conn, "owner")

    test "Instance no longer holds the rows or a Sign-in tab", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/instance")
      refute has_element?(view, "#settings-tab-signin")
      refute has_element?(view, "#setting-security-require_mfa_for_authority_roles")
    end

    test "the tab is named Security, and its old Sign-in address lands on it", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/access?tab=signin")

      assert has_element?(view, "#access-tab-security[aria-current=page]", "Security")
      refute has_element?(view, "#access-tab-signin")
      assert has_element?(view, "#access-tab-security[aria-current=page]", "Security")
      assert has_element?(view, "#access-security-settings")
    end

    test "old addresses open Access › Security", %{conn: conn} do
      assert conn |> get("/settings?section=security") |> redirected_to() ==
               "/configure/access?tab=security"

      for old <- ["/configure/instance?tab=signin", "/configure/instance?section=security"] do
        assert {:error, {:live_redirect, %{to: "/configure/access?tab=security"}}} =
                 live(conn, old),
               old
      end
    end

    test "anchors, search and Setup point to the new place" do
      assert Search.locations()["setting-security-require_mfa_for_authority_roles"] ==
               "/configure/access?tab=security#setting-security-require_mfa_for_authority_roles"

      assert Readiness.where(:sign_in) == {"access", "security"}
    end

    test "a search hit on Configure navigates to Access", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/data")

      assert "/configure/access?tab=security#setting-security-require_mfa_for_authority_roles" in palette_paths(
               view,
               "authenticator"
             )
    end
  end
end
