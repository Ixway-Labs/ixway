defmodule IxwayWeb.ConfigureTest do
  @moduledoc """
  Configure's routes (ADR-0212): the areas open the settings section that
  held their controls, the old addresses redirect, the placeholder pages of
  the restructure render, and the re-authentication allowlist knows every
  address `IxwayWeb.Configure` can produce.
  """

  use IxwayWeb.ConnCase, async: false

  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Accounts.Scope
  alias IxwayWeb.{Configure, UserAuth}

  setup :register_and_log_in_owner

  describe "the old addresses" do
    test "/settings opens the area that holds the section, keeping other parameters", %{
      conn: conn
    } do
      for {old, new} <- [
            {"/settings", "/configure/providers"},
            {"/settings?section=gateway", "/configure/providers"},
            {"/settings?section=routing", "/configure/routing?tab=policy"},
            {"/settings?section=access", "/configure/access?tab=credentials"},
            {"/settings?section=access&keys=revoked",
             "/configure/access?keys=revoked&tab=credentials"},
            {"/settings?section=privacy", "/configure/data"},
            {"/settings?section=insights", "/configure/intelligence?tab=labeling"},
            {"/settings?section=system", "/configure/instance"},
            {"/settings?section=security", "/configure/access?tab=security"},
            {"/settings?section=activity", "/configure/instance?tab=topology"},
            {"/settings?section=operations&q=probe",
             "/configure/instance?q=probe&tab=operations"},
            {"/settings?section=runtime", "/configure/instance"},
            {"/settings?section=people", "/configure/organization"},
            {"/settings?section=nonsense", "/configure/providers"},
            {"/settings?section=gateway&codex_account=abc",
             "/configure/providers?codex_account=abc"}
          ] do
        assert conn |> get(old) |> redirected_to() == new, old
      end
    end

    test "/access, /keys and /connect move", %{conn: conn} do
      assert conn |> get("/access") |> redirected_to() == "/configure/access"
      assert conn |> get("/keys") |> redirected_to() == "/me/keys"
      assert conn |> get("/keys?type=platform") |> redirected_to() == "/me/keys?type=platform"
      assert conn |> get("/connect") |> redirected_to() == "/me/keys/connect"
    end

    test "/configure opens Setup", %{conn: conn} do
      assert conn |> get("/configure") |> redirected_to() == "/configure/setup"
      assert conn |> get("/configure?from=me") |> redirected_to() == "/configure/setup?from=me"

      finance = log_in_user(build_conn(), user_fixture(%{role: "finance"}))
      assert finance |> get("/configure") |> redirected_to() == "/configure/setup"
    end

    # Backends became Providers & Models (ADR-0248 decision 1). A browser keeps
    # the fragment (`#connection-<id>`) across a redirect that names none.
    test "/configure/backends opens Providers & Models with its query intact", %{conn: conn} do
      for {old, new} <- [
            {"/configure/backends", "/configure/providers"},
            {"/configure/backends?new=backend", "/configure/providers?new=backend"},
            {"/configure/backends?codex_account=abc", "/configure/providers?codex_account=abc"},
            {"/configure/backends?section=gateway&from=me",
             "/configure/providers?section=gateway&from=me"}
          ] do
        assert conn |> get(old) |> redirected_to() == new, old
      end
    end

    test "every address an area answered before still opens a page", %{conn: conn} do
      for path <- [
            "/configure/backends?new=backend",
            "/configure/routing?tab=policy",
            "/configure/routing?section=routing",
            "/configure/instance?section=security",
            "/configure/access?tab=audit"
          ] do
        conn = conn |> recycle() |> get(path)

        conn =
          if conn.status == 302, do: conn |> recycle() |> get(redirected_to(conn)), else: conn

        assert html_response(conn, 200) =~ "<main", path
      end
    end

    test "/configure sends a reader with no area to their own usage", %{conn: conn} do
      assert conn |> restricted() |> get("/configure") |> redirected_to() == "/me"
    end

    test "an anonymous visitor is asked to sign in first" do
      conn = Phoenix.ConnTest.build_conn()
      assert redirected_to(get(conn, "/settings")) == "/users/log-in"
    end
  end

  describe "/configure/:area" do
    test "each settings area is titled by its name and never Settings", %{conn: conn} do
      conn = log_in_user(conn, user_fixture(%{role: "owner"}))

      for %{view: :settings, slug: slug, label: label} <- Configure.areas() do
        {:ok, view, _html} = live(conn, "/configure/#{slug}")

        assert has_element?(view, "main h1", label), slug
        assert page_title(view) =~ label, slug
        refute has_element?(view, "main h1", "Settings"), slug

        destination = if slug == "routing", do: "/routing", else: "/configure/#{slug}"
        assert has_element?(view, ~s(#nav-sidebar a[href^="#{destination}"].menu-active)), slug
      end
    end

    test "an area with tabs lists them, at most five, and opens the one asked for", %{conn: conn} do
      for %{view: :settings, slug: slug, tabs: tabs} <- Configure.areas(), tabs != [] do
        assert length(tabs) <= 5, slug
        {:ok, view, _html} = live(conn, "/configure/#{slug}")
        for tab <- tabs, do: assert(has_element?(view, "#settings-tab-#{tab.id}"), tab.id)
        assert has_element?(view, "#settings-tab-#{hd(tabs).id}[aria-current=page]")

        last = List.last(tabs)
        {:ok, view, _html} = live(conn, Configure.tab_path(slug, last.id))
        assert has_element?(view, "#settings-tab-#{last.id}[aria-current=page]")
        refute has_element?(view, "#settings-section-heading")
        assert has_element?(view, "#settings-tab-#{last.id}", last.label)
      end
    end

    test "Instance still reads a section= minted before tabs", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/configure/instance?section=activity")
      assert has_element?(view, "#settings-tab-topology[aria-current=page]")

      # A section another area holds is not Instance's to open.
      {:ok, view, _html} = live(conn, "/configure/instance?section=privacy")
      assert has_element?(view, "#settings-tab-system[aria-current=page]")
    end

    test "Setup is the landing page: a heading and the readiness list", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/configure/setup")

      assert has_element?(view, "main h1", "Setup")
      assert has_element?(view, "#setup-readiness")
      refute has_element?(view, "#settings-reauthenticate")
      assert has_element?(view, ~s(#nav-sidebar a[href^="/configure/setup"].menu-active))
    end

    test "Setup admits whoever may open a settings area", %{conn: _conn} do
      for role <- ~w(owner operator finance security_admin) do
        conn = log_in_user(build_conn(), user_fixture(%{role: role}))
        assert {:ok, view, _html} = live(conn, "/configure/setup"), role
        assert has_element?(view, "#setup-readiness"), role
      end

      assert {:error, {:redirect, _}} = live(restricted(build_conn()), "/configure/setup")
    end

    # A project admin reads Access alone, and `SettingsLive` reads
    # deployment-wide state on mount, so Setup stays closed to them.
    test "a reader of Access alone lands on Access, not Setup", %{conn: _conn} do
      {:ok, project} =
        Ixway.Execution.create_project(%{slug: "cfg-#{Ecto.UUID.generate()}", name: "Scoped"})

      user = user_fixture(%{role: "project_admin"})

      Ixway.Repo.insert!(%Ixway.Accounts.AccessGrant{
        user_id: user.id,
        project_id: project.id,
        role: "project_admin"
      })

      conn = log_in_user(build_conn(), user)
      assert conn |> get("/configure") |> redirected_to() == "/configure/access"
      assert {:error, {:redirect, _}} = live(conn, "/configure/setup")
    end

    test "Access is the accounts-and-roles page", %{conn: conn} do
      {:ok, view, _html} =
        live(log_in_user(conn, user_fixture(%{role: "owner"})), "/configure/access")

      assert has_element?(view, ~s(#nav-sidebar a[href^="/configure/access"].menu-active))
      refute has_element?(view, "#settings-section-heading")
    end

    test "an unknown area goes to /configure", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/configure"}}} = live(conn, "/configure/bogus")
    end

    test "settings patches stay in the area the reader is in", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/configure/pricing")

      assert has_element?(
               view,
               ~s(#settings-tab-prices[href="/configure/pricing"][aria-current="page"])
             )
    end
  end

  describe "the key pages" do
    test "/me/keys is the key page, and /me/keys/connect the connect wizard", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/me/keys")
      assert has_element?(view, ~s(#nav-sidebar a[href="/me/keys"].menu-active))

      {:ok, view, _html} = live(conn, "/me/keys/connect")
      assert has_element?(view, ~s(#nav-sidebar a[href="/me/keys"].menu-active))
    end

    test "Personal is open to any signed-in account, the other spaces are not", %{conn: conn} do
      conn = restricted(conn)
      assert {:ok, _view, _html} = live(conn, "/me")
      assert {:error, {:redirect, %{to: "/me"}}} = live(conn, "/gateway")
    end
  end

  describe "re-authentication return paths" do
    @codex_id "0b1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"

    test "know every address Configure produces" do
      sections =
        ~w(gateway routing access privacy insights security integrations system operations activity)

      tabs =
        for area <- Configure.areas(),
            tab <- Configure.pages(area.slug),
            do: Configure.tab_path(area.slug, tab.id)

      paths =
        for section <- sections, do: Configure.path(section)

      for path <- paths ++ tabs ++ Enum.map(Configure.areas(), &Configure.area_path(&1.slug)) do
        assert UserAuth.safe_return_to(path) == path, path
        assert UserAuth.privileged_return_to?(path), path
      end
    end

    test "keep a ChatGPT reconnect destination and no other id" do
      path = Configure.path("gateway", codex_account: @codex_id)
      assert path == "/configure/providers?codex_account=#{@codex_id}"
      assert UserAuth.safe_return_to(path) == path
      assert UserAuth.privileged_return_to?(path)

      # A link minted before the rename still returns through its redirect.
      old = "/configure/backends?codex_account=#{@codex_id}"
      assert UserAuth.safe_return_to(old) == old

      assert is_nil(UserAuth.safe_return_to("/configure/providers?codex_account=not-an-id"))
      assert is_nil(UserAuth.safe_return_to("/configure/nowhere"))
    end

    test "the connect and key pages keep working as destinations" do
      for path <- ~w(/me/keys /me/keys?type=platform /me/keys/connect) do
        assert UserAuth.safe_return_to(path) == path
        assert UserAuth.privileged_return_to?(path)
      end
    end
  end

  describe "Configure.path/3" do
    test "writes tab= only when the tab is not the area's first" do
      assert Configure.path("gateway") == "/configure/providers"
      assert Configure.path("gateway", [], "pricing") == "/configure/pricing"
      assert Configure.path("routing", [], "optimization") == "/configure/optimization"
      assert Configure.path("routing") == "/configure/routing?tab=policy"
      assert Configure.path("activity") == "/configure/instance?tab=topology"
      assert Configure.path("security") == "/configure/access?tab=security"
      assert Configure.path("system", q: "x") == "/configure/instance?q=x"
      assert Configure.tab_path("pricing", "baseline") == "/configure/pricing?tab=baseline"
      assert Configure.tab_path("pricing", "nonsense") == "/configure/pricing"
    end
  end

  describe "area gating" do
    test "each area admits on its own action (ADR-0214)" do
      owner = Scope.for_user(user_fixture(%{role: "owner"}))
      operator = Scope.for_user(user_fixture(%{role: "operator"}))
      finance = Scope.for_user(user_fixture(%{role: "finance"}))
      security = Scope.for_user(user_fixture(%{role: "security_admin"}))

      for %{view: :settings, slug: slug} <- Configure.areas() do
        assert Configure.viewable?(owner, slug), slug
      end

      refute Configure.viewable?(operator, "data")
      assert Configure.viewable?(operator, "instance")

      assert for(
               %{view: :settings, slug: slug} <- Configure.areas(),
               Configure.viewable?(finance, slug),
               do: slug
             ) ==
               ["setup", "pricing"]

      assert for(
               %{view: :settings, slug: slug} <- Configure.areas(),
               Configure.viewable?(security, slug),
               do: slug
             ) ==
               ["setup", "data"]
    end
  end

  describe "grouping and tabs (ADR-0248 decision 1, ADR-0249 decision 1)" do
    test "the areas sit under three task headings" do
      assert for(
               heading <- IxwayWeb.Layouts.configure_headings(),
               do: {heading.title, Enum.map(heading.entries, & &1.label)}
             ) == [
               {"People & Access", ["Access", "Organization"]},
               {"Data & Intelligence", ["Model Pricing", "Data & Privacy", "Intelligence"]},
               {"Instance", ["Instance", "Setup", "MCP Changes"]}
             ]
    end

    test "a role sees only the headings that hold an area it may open", %{conn: _conn} do
      conn = log_in_user(build_conn(), user_fixture(%{role: "finance"}))
      {:ok, view, _html} = live(conn, "/configure/pricing")

      for heading <- ["Instance", "Data & Intelligence"],
          do: assert(has_element?(view, "#nav-sidebar p.ix-nav-group", heading), heading)

      for heading <- ["People & Access", "Gateway", "Start"],
          do: refute(has_element?(view, "#nav-sidebar p.ix-nav-group", heading), heading)

      refute has_element?(view, ~s(#nav-sidebar a[href^="/configure/providers"]))
    end

    test "Routing's tabs are Profiles, Routing Policy, Judges, Experiments and Advanced", %{
      conn: conn
    } do
      assert Enum.map(Configure.tabs("routing"), & &1.label) ==
               ["Profiles", "Routing Policy", "Judges", "Experiments", "Advanced"]

      {:ok, view, _html} = live(conn, "/configure/routing?tab=policy")
      assert has_element?(view, "#settings-tab-policy[aria-current=page]", "Routing Policy")
      refute has_element?(view, "#settings-section-description")
    end

    test "Access has Projects, Credentials, Secrets and Security beside Accounts & roles", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/configure/access")
      assert has_element?(view, "#access-tab-accounts[aria-current=page]", "Accounts")

      for {id, label} <- [
            {"projects", "Projects"},
            {"credentials", "Credentials"},
            {"secrets", "Secrets"},
            {"security", "Security"}
          ] do
        {:ok, view, _html} = live(conn, Configure.tab_path("access", id))
        assert has_element?(view, "#access-tab-#{id}[aria-current=page]", label), id
        assert has_element?(view, "#access-#{id}-tab"), id
        refute has_element?(view, "#access-accounts-tab"), id
      end
    end
  end

  describe "the sidebar preference" do
    test "stores space or all and refuses anything else", %{user: user} do
      assert {:ok, %{sidebar_mode: "all"}} = Ixway.Accounts.set_sidebar_mode(user, "all")
      assert {:error, changeset} = Ixway.Accounts.set_sidebar_mode(user, "everything")
      assert %{sidebar_mode: [_]} = Ecto.Changeset.traverse_errors(changeset, fn {m, _} -> m end)
      assert Ixway.Repo.reload!(user).sidebar_mode == "all"
    end

    test "a deployment of one account and one project is a single operator's", %{user: _user} do
      assert Ixway.Accounts.single_operator?()
      _second = user_fixture()
      refute Ixway.Accounts.single_operator?()
    end
  end

  defp restricted(conn) do
    log_in_user(
      conn,
      user_fixture(%{
        role: "member",
        people_read: false,
        content_read: false,
        export_aggregate: false,
        export_content: false
      })
    )
  end
end
