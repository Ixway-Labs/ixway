defmodule IxwayWeb.ShellTest do
  @moduledoc """
  The signed-in shell every dashboard page renders inside
  (`IxwayWeb.Layouts.app/1`), read the way a keyboard and a screen reader
  read it: where focus can go first, what the current page is called, and
  whether the link, the tab title and the heading all name it the same way.

  Sync, because the last test mounts every page in the nav, and the overview
  and spend pages read named singletons that outlive the SQL sandbox.
  """

  use IxwayWeb.ConnCase, async: false

  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Accounts
  alias IxwayWeb.{Filters, Layouts}

  setup :register_and_log_in_user

  # Most of these read the one-space sidebar, which is also the default for
  # any deployment bigger than one person.
  defp one_space(%{user: user}) do
    {:ok, _user} = Accounts.set_sidebar_mode(user, "space")
    :ok
  end

  # The entries of the space lists, in order, with the Configure link last.
  defp entries(view) do
    view
    |> query(~s(#nav-sidebar ul[role="list"] a))
    |> Enum.map(&{attribute(&1, "href"), &1 |> LazyHTML.text() |> String.trim()})
  end

  describe "navigation (one space at a time)" do
    setup :one_space

    test "the root and brand open Personal", %{conn: conn} do
      assert redirected_to(get(conn, "/")) == "/me"
      {:ok, view, _} = live(conn, "/me")
      assert has_element?(view, "#nav-sidebar .ix-brand[href='/']")
      assert has_element?(view, "#nav-home-me[aria-current='page']", "Home")
    end

    test "the current page is marked for a screen reader as well as for the eye", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/fleet")

      assert has_element?(
               view,
               ~s(#nav-sidebar a[href="/configure/providers"][aria-current="true"].menu-active)
             )

      assert has_element?(view, ~s(#settings-tab-backends[aria-current="page"][href="/fleet"]))
    end

    test "the switcher offers the three spaces and marks the current one", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/fleet")

      assert view |> query("#space-switcher a") |> Enum.map(&attribute(&1, "href")) ==
               ["/me", "/organization", "/gateway"]

      assert view
             |> query("#space-switcher a")
             |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim())) ==
               ["Personal", "Organization", "Gateway"]

      assert [current] = query(view, ~s(#space-switcher [aria-current="location"]))
      assert attribute(current, "href") == "/gateway"
    end

    test "global pages use the tab's permitted space and switch modes in place", %{conn: conn} do
      conn = put_connect_params(conn, %{"last_space" => "gateway"})

      for path <- ~w(/users/settings /views /explore /docs) do
        {:ok, view, _} = live(conn, path)
        assert has_element?(view, "#space-switcher summary", "Gateway")
        assert has_element?(view, "#nav-sidebar a[href='/gateway/queue']")
      end

      {:ok, view, _} = live(conn, "/users/settings")
      render_submit(element(view, "#sidebar-mode-form"), %{"mode" => "all"})
      assert has_element?(view, "#sidebar-mode-all[aria-pressed=true]")
      refute has_element?(view, "#space-switcher")
      render_submit(element(view, "#sidebar-mode-form"), %{"mode" => "space"})
      assert has_element?(view, "#space-switcher summary", "Gateway")
      assert has_element?(view, "#usage-preference:last-child")
    end

    test "the Gateway space has one flat list", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/fleet")

      assert entries(view) == [
               {"/routing", "Routing"},
               {"/requests", "Requests"},
               {"/gateway/queue", "Jobs"},
               {"/configure/providers", "Providers & Models"},
               {"/configure/optimization", "Optimization"},
               {"/configure/setup?from=gateway", "Settings"}
             ]
    end

    test "the Organization space groups its entries under Observe and Money", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/organization")

      assert entries(view) == [
               {"/workforce", "People"},
               {"/sessions", "Sessions"},
               {"/insights", "Work"},
               {"/agents/composition", "Agents"},
               {"/spend", "Spend"},
               {"/savings", "Savings"},
               {"/efficiency", "Efficiency"},
               {"/configure/setup?from=org", "Settings"}
             ]
    end

    test "Personal is a space of its own", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/me")

      assert entries(view) == [
               {"/workspace", "Workspace"},
               {"/me/sessions", "Sessions"},
               {"/me/requests", "Requests"},
               {"/me/outputs", "Outputs"},
               {"/me/findings", "Findings"},
               {"/me/jobs", "Jobs"},
               {"/me/keys", "Keys & connections"},
               {"/configure/setup?from=me", "Settings"}
             ]
    end

    test "every heading names its list, and the landing page has none", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/organization")

      for {heading, id} <- [{"Observe", "observe"}, {"Money", "money"}] do
        assert has_element?(view, "p#nav-section-#{id}", heading)
        assert has_element?(view, ~s(ul[aria-labelledby="nav-section-#{id}"] a))
      end

      assert has_element?(view, ~s(a#nav-home-org[aria-current=page][href="/organization"]))
    end

    test "every entry has an icon, and two entries share one only when they share a name", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/organization")

      for link <- query(view, ~s(#nav-sidebar ul[role="list"] a)) do
        assert [_icon] =
                 link |> LazyHTML.query(~s(span[class*="hero-"])) |> Enum.to_list(),
               LazyHTML.text(link)
      end

      entries =
        for space <- Layouts.nav_spaces(),
            heading <- space.headings,
            entry <- heading.entries,
            do: entry

      configure = for heading <- Layouts.configure_headings(), entry <- heading.entries, do: entry

      for {icon, shared} <- Enum.group_by(entries ++ configure, & &1.icon),
          labels = shared |> Enum.map(& &1.label) |> Enum.uniq(),
          length(labels) > 1 do
        flunk("#{icon} is shared by #{inspect(labels)}")
      end
    end

    test "no space has more than eight entries and no heading fewer than two", %{conn: _conn} do
      for space <- Layouts.nav_spaces() do
        assert Enum.sum(for h <- space.headings, do: length(h.entries)) <= 8, space.label
        assert [%{title: nil, entries: landing} | titled] = space.headings

        assert Enum.map(landing, & &1.id) ==
                 %{
                   gateway: [
                     :gateway_overview,
                     :routing,
                     :requests,
                     :queue,
                     :cfg_providers,
                     :cfg_optimization
                   ],
                   org: [:overview],
                   me: [:my_overview, :workspace]
                 }[
                   space.id
                 ]

        for heading <- titled do
          assert length(heading.entries) >= 2, "#{space.label} › #{heading.title}"
        end
      end

      for heading <- Layouts.configure_headings(), do: assert(length(heading.entries) <= 8)
    end

    # Written out rather than read from `Layouts.nav_spaces/0`, so a page
    # that drifts out of its group, or a group that loses a page, fails here.
    @groups [
      {"/insights", ["/insights", "/outputs", "/workload"]},
      {"/spend", ["/spend", "/cache", "/waste", "/spend/reconcile"]},
      {"/agents/composition",
       [
         "/agents/composition",
         "/agents/skills",
         "/agents/mcp-servers",
         "/agents/network",
         "/applications",
         "/agents/bill-of-materials"
       ]},
      {"/efficiency", ["/efficiency", "/inference-debt", "/efficiency/library"]}
    ]

    test "a grouped page lights its group's entry and marks its own tab as the page", %{
      conn: conn
    } do
      for {entry, tabs} <- @groups, tab <- tabs do
        {:ok, view, _html} = live(conn, tab)

        # One entry lit in the sidebar, and it is the group's. It is the
        # current page only on its own path; from another tab it is the
        # current item of the set, and the strip says which page this is.
        assert [lit] = query(view, "#nav-sidebar ul[role=list] .menu-active"), tab
        assert attribute(lit, "href") == entry, tab
        assert attribute(lit, "aria-current") == if(tab == entry, do: "page", else: "true"), tab

        assert [strip] = query(view, "main nav#page-tabs"), tab
        assert attribute(strip, "aria-label") =~ "pages"
        assert query(view, "#page-tabs [role=tab], #page-tabs[role=tablist]") == []
        assert [current] = query(view, ~s(#page-tabs [aria-current="page"])), tab
        assert attribute(current, "href") == tab
        assert [_only] = query(view, "#page-tabs .tab-active")
      end
    end

    test "the strip keeps the window and lists every page of its group", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spend")

      assert view |> query("#page-tabs a") |> Enum.map(&attribute(&1, "href")) ==
               ["/spend", "/cache", "/waste", "/spend/reconcile"]

      # Recurring work's two methods are one tab; its own tab keeps the week
      # that is not its default, and leaves the method to its switch.
      {:ok, view, _html} = live(conn, ~p"/inference-debt?method=repeats&window=week")

      assert view |> query("#page-tabs a") |> Enum.map(&attribute(&1, "href")) ==
               ["/efficiency", "/inference-debt?window=week", "/efficiency/library"]
    end

    test "the Turns landing is off the nav and still lights Sessions", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/turns")

      assert [lit] = query(view, "#nav-sidebar ul[role=list] .menu-active")
      assert attribute(lit, "href") == "/sessions"
      refute has_element?(view, ~s(#nav-sidebar a[href="/turns"]))
    end

    test "a page in no group renders no tab strip", %{conn: conn} do
      for path <- [
            ~p"/organization",
            ~p"/requests",
            ~p"/fleet",
            ~p"/workforce",
            ~p"/me",
            ~p"/savings"
          ] do
        {:ok, view, _html} = live(conn, path)
        refute has_element?(view, "#page-tabs"), path
      end
    end

    test "retired entries are gone from the sidebar", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/spend")

      for path <- ~w(/tail /billing /workspace /keys /access /settings /connect /explore /ask) do
        refute has_element?(view, ~s(#nav-sidebar ul[role=list] a[href="#{path}"])), path
      end
    end

    test "every page a tab or archive reaches is still a drill origin" do
      ids = Enum.map(Layouts.nav_pages(), & &1.id)

      for id <-
            [:turns, :outputs, :applications, :composition, :routing, :cache, :billing, :tail] do
        assert id in ids
        assert Filters.via(%{"via" => Atom.to_string(id)}) == id
      end
    end

    test "on a narrow screen the drawer opens from a focusable button, not a label", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/fleet")

      assert has_element?(view, ~s(button#nav-open[type="button"][aria-label="Open navigation"]))
      assert has_element?(view, ~s(button#nav-close[aria-label="Close navigation"]))
      assert has_element?(view, ~s(label.drawer-overlay[for="nav-drawer"][aria-hidden="true"]))
      refute has_element?(view, ".drawer-overlay[aria-label]")
      # The checkbox is the CSS's state, not a second tab stop.
      assert has_element?(view, ~s(input#nav-drawer[tabindex="-1"]))
      refute has_element?(view, ~s(header label[for="nav-drawer"]))
      # Labels remain available to assistive technology when the narrow
      # header presents these global tools as icons on its second row.
      assert has_element?(view, ~s(#top-bar a#explore-open[aria-label="Data Explorer"]))

      assert has_element?(
               view,
               ~s(#top-bar summary#saved-views-open[aria-label="Saved views"])
             )

      assert has_element?(view, ~s(#top-bar button#search-ask-open[aria-label="Search / Ask"]))
      assert has_element?(view, ~s(#top-bar [data-jumon-open]))
    end
  end

  describe "Configure" do
    setup :one_space

    test "is the bottom entry, and opens the first area from the space it was reached from", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/fleet")

      assert has_element?(
               view,
               ~s(#nav-account a#nav-configure[href="/configure/setup?from=gateway"]),
               "Settings"
             )

      assert has_element?(view, "header #user-menu")
    end

    test "replaces the sidebar with its headings and a way back", %{conn: conn} do
      {:ok, view, _html} = live(owner_conn(conn), ~p"/configure/pricing?from=gateway")

      assert has_element?(view, ~s(a#configure-back[href="/gateway"]), "Back to Gateway")

      assert entries(view) ==
               [
                 {"/configure/access?from=gateway", "Access"},
                 {"/configure/organization?from=gateway", "Organization"},
                 {"/configure/pricing?from=gateway", "Model Pricing"},
                 {"/configure/data?from=gateway", "Data & Privacy"},
                 {"/configure/intelligence?from=gateway", "Intelligence"},
                 {"/configure/instance?from=gateway", "Instance"},
                 {"/configure/setup?from=gateway", "Setup"},
                 {"/configure/mcp-changes?from=gateway", "MCP Changes"},
                 {"/configure/setup?from=gateway", "Settings"}
               ]

      for heading <- ["People & Access", "Data & Intelligence", "Instance"] do
        assert has_element?(view, "#nav-sidebar p.ix-nav-group", heading)
      end

      assert [lit] = query(view, "#nav-sidebar ul[role=list] .menu-active:not(#nav-configure)")
      assert attribute(lit, "href") == "/configure/pricing?from=gateway"
      # The switcher stays, with no space lit: Configure is not one.
      assert has_element?(view, "#space-switcher")
      refute has_element?(view, ~s(#space-switcher [aria-current="location"]))
    end

    test "returns to Organization when it is not known where the reader came from", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/configure/pricing")

      assert has_element?(
               view,
               ~s(a#configure-back[href="/organization"]),
               "Back to Organization"
             )
    end

    test "remembers the space across a patch that drops the parameter", %{conn: conn} do
      {:ok, view, _html} = live(owner_conn(conn), ~p"/configure/data?from=me")
      assert has_element?(view, ~s(a#configure-back[href="/me"]), "Back to Personal")

      render_patch(view, "/configure/data?q=retention")
      assert has_element?(view, ~s(a#configure-back[href="/me"]))
    end

    test "is not offered to a reader who may open no area", %{conn: conn} do
      {:ok, view, _html} = live(restricted_conn(conn), ~p"/efficiency")
      refute has_element?(view, "#nav-configure")
    end
  end

  describe "All spaces" do
    test "lists every space as a disclosure, open for the current one, with no switcher", %{
      conn: conn,
      user: user
    } do
      {:ok, _user} = Accounts.set_sidebar_mode(user, "all")
      {:ok, view, _html} = live(conn, ~p"/spend")

      refute has_element?(view, "#space-switcher")

      for {space, open?} <- [me: false, org: true, gateway: false] do
        assert has_element?(view, "#nav-sidebar details#nav-space-#{space}")
        assert has_element?(view, "#nav-space-#{space}[name][data-disclosure-group]")
        assert has_element?(view, "details#nav-space-#{space}[open]") == open?, "#{space}"
      end

      # The organization groups its links and Gateway has one flat list.
      assert has_element?(view, "#nav-space-org-links p#nav-section-money", "Money")
      refute has_element?(view, "#nav-space-gateway-links .ix-nav-group")
      assert has_element?(view, ~s(#nav-space-me-links a[href="/me/keys"]))

      assert [lit] = query(view, "#nav-sidebar ul[role=list] .menu-active:not(#nav-configure)")
      assert attribute(lit, "href") == "/spend"
      assert [_only] = query(view, ~s(#nav-sidebar [aria-current="page"]))
      assert has_element?(view, ~s(#nav-space-org summary[aria-controls="nav-space-org-links"]))
    end

    test "is the default for a deployment of one person", %{conn: conn, user: user} do
      assert is_nil(user.sidebar_mode)
      {:ok, view, _html} = live(conn, ~p"/spend")
      assert has_element?(view, "details#nav-space-org")
    end

    test "gives way to the switcher once there is a second account", %{conn: conn} do
      _second = user_fixture()
      {:ok, view, _html} = live(conn, ~p"/spend")
      assert has_element?(view, "#space-switcher")
      refute has_element?(view, "details#nav-space-org")
    end

    test "the user menu stores the choice and returns to the page", %{conn: conn, user: user} do
      conn = Plug.Conn.put_req_header(conn, "referer", "http://localhost/spend?window=24h")
      conn = post(conn, ~p"/users/sidebar-mode", %{"mode" => "space"})

      assert redirected_to(conn) == "/spend?window=24h"
      assert Ixway.Repo.reload!(user).sidebar_mode == "space"

      conn = post(conn, ~p"/users/sidebar-mode", %{"mode" => "bogus"})
      assert Ixway.Repo.reload!(user).sidebar_mode == "space"
      assert redirected_to(conn) == "/"
    end

    test "a referer that is not a local path goes home", %{conn: conn} do
      conn = Plug.Conn.put_req_header(conn, "referer", "http://evil.example")
      conn = post(conn, ~p"/users/sidebar-mode", %{"mode" => "all"})
      assert redirected_to(conn) == "/"
    end
  end

  describe "a reader without the full dashboard" do
    test "sees Personal and nothing else", %{conn: conn} do
      {:ok, view, _html} = live(restricted_conn(conn), ~p"/efficiency")

      assert entries(view) == [
               {"/workspace", "Workspace"},
               {"/me/sessions", "Sessions"},
               {"/me/requests", "Requests"},
               {"/me/outputs", "Outputs"},
               {"/me/findings", "Findings"},
               {"/me/jobs", "Jobs"},
               {"/me/keys", "Keys & connections"}
             ]

      refute has_element?(view, "#space-switcher")
      refute has_element?(view, "#nav-sidebar details[id^=nav-space]")
    end
  end

  describe "the first tab stop" do
    test "is a skip link to the page's main content", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/fleet")

      assert has_element?(view, ~s(a#skip-to-content[href="#main-content"]), "Skip to content")
      assert has_element?(view, ~s(main#main-content[tabindex="-1"]))

      # Before the drawer, the header and the sidebar — otherwise it skips
      # nothing.
      {skip, _} = :binary.match(html, ~s(id="skip-to-content"))
      {drawer, _} = :binary.match(html, ~s(id="nav-drawer"))
      assert skip < drawer
    end
  end

  describe "the header" do
    setup :one_space

    test "keeps the space switcher in the sidebar and global tools in the header", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/fleet")

      assert has_element?(view, "#nav-sidebar #space-switcher")
      refute has_element?(view, "header #space-switcher")

      assert has_element?(
               view,
               ~s(header [data-jumon-open="platform-commands"])
             )

      assert has_element?(view, ~s(header a#explore-open[href="/explore"]))
      assert has_element?(view, ~s(header a#docs-open[href="/docs"]))
      refute has_element?(view, "#nav-account #user-menu")
    end

    # LiveViewTest cannot lay a page out; actual browser review covers that.
    # The switcher takes its own row on phones, and tools keep their names
    # in aria-label while remaining compact through tablet widths. Showing
    # tool labels at sm crowds the one-space switcher out of the header.
    test "fits a phone: the switcher fills the sidebar and header tools are icons",
         %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/fleet")
      doc = LazyHTML.from_document(html)
      classes = fn selector -> doc |> LazyHTML.query(selector) |> LazyHTML.attribute("class") end

      assert [bar] = classes.("header#top-bar")
      assert bar =~ "flex-wrap" and bar =~ "sm:flex-nowrap" and bar =~ "min-h-13"
      refute bar =~ ~r/(^| )h-13/
      assert [switcher] = classes.("#space-switcher")
      assert switcher =~ "w-full"

      for id <- ~w(explore-open saved-views-open docs-open) do
        assert [tool] = classes.("##{id}")
        assert tool =~ "max-xl:btn-square", id
        assert has_element?(view, "##{id}[aria-label]")
        assert has_element?(view, "##{id} span.hidden.xl\\:inline")
      end
    end

    test "command search lists every permitted destination once", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/fleet")
      actions = Jumon.Test.actions(view, id: "platform-commands")
      pages = Enum.filter(actions, &String.starts_with?(&1["id"], "page:"))
      paths = Enum.map(pages, & &1["perform"]["to"])

      for path <- ~w(/spend /waste /me/sessions /gateway /configure/pricing),
          do: assert(path in paths)

      assert length(paths) == length(Enum.uniq(paths))
    end

    test "the theme buttons have names and a pressed state", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/fleet")

      assert has_element?(view, ~s(#theme-toggle[phx-update="ignore"][role="group"]))

      for {theme, label, pressed} <- [
            {"system", "System theme", "true"},
            {"light", "Light theme", "false"},
            {"dark", "Dark theme", "false"}
          ] do
        assert has_element?(
                 view,
                 ~s(#theme-toggle button[data-phx-theme="#{theme}"][aria-label="#{label}"][aria-pressed="#{pressed}"])
               )
      end
    end
  end

  describe "the account menu" do
    setup :one_space

    test "opens from the top header as a native disclosure", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/fleet")

      assert has_element?(view, "header details#user-menu > summary[aria-label]")
      assert has_element?(view, "details#user-menu .menu-title", user.email)
      refute has_element?(view, ~s(header div[role="button"][tabindex="0"]))
    end

    test "aligns the account menu to the right and contains its quick settings", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/fleet")

      assert has_element?(view, "#user-menu.dropdown-end > ul.menu.w-72")
      refute has_element?(view, "#user-menu > ul.w-full")
      assert has_element?(view, "#user-menu li.ix-menu-row > #theme-toggle")
      assert has_element?(view, "#user-menu li.ix-menu-row > #home-space-form")
    end

    test "holds the person and nothing else", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/fleet")

      links =
        view
        |> query("details#user-menu a")
        |> Enum.map(&{attribute(&1, "href"), &1 |> LazyHTML.text() |> String.trim()})

      assert links == [
               {"/users/settings", "Account settings"},
               {"/me/keys?type=mcp&preset=setup", "Set up MCP"},
               {"/users/log-out", "Log out"}
             ]

      assert has_element?(view, "details#user-menu #theme-toggle")
      refute has_element?(view, ~s(details#user-menu a[href="/workspace"]))
      refute has_element?(view, ~s(details#user-menu a[href="/keys"]))
    end

    test "offers MCP setup to an account that cannot open Configure", %{conn: conn} do
      conn = restricted_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/me")

      refute has_element?(view, "#nav-configure")

      assert has_element?(
               view,
               ~s(details#user-menu a#user-menu-mcp[href="/me/keys?type=mcp&preset=setup"]),
               "Set up MCP"
             )

      {:ok, view, _html} =
        view |> element("#user-menu-mcp") |> render_click() |> follow_redirect(conn)

      assert has_element?(view, ~s(input[name="mcp[name]"][value="Setup harness"]))
    end

    test "offers One space and All spaces, with the current choice pressed", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/fleet")

      assert has_element?(
               view,
               ~s(form#sidebar-mode-form[action="/users/sidebar-mode"][method="post"])
             )

      assert has_element?(
               view,
               ~s(button#sidebar-mode-space[value="space"][aria-pressed="true"]),
               "One space"
             )

      assert has_element?(
               view,
               ~s(button#sidebar-mode-all[value="all"][aria-pressed="false"]),
               "All spaces"
             )
    end
  end

  describe "every page in the nav" do
    setup :one_space

    # The link a reader clicks, the tab title they land in and the heading
    # they read name the page the same way. A page behind a
    # tab is held to the same rule, and its tab says the same words too.

    # Not pages of their own: the retired Settings address redirects.
    @not_pages ~w(settings)a

    # Configure's areas all open `SettingsLive`, which still calls itself
    # Settings until it is restructured area by area.
    defp configure?(page), do: String.starts_with?(Atom.to_string(page.id), "cfg_")

    test "is called the same thing in the nav, the tab and the heading", %{conn: conn} do
      # An owner, because Access opens only to those who manage it.
      conn = owner_conn(conn)

      grouped =
        for space <- Layouts.nav_spaces(),
            heading <- space.headings,
            entry <- heading.entries,
            tab <- entry.tabs,
            into: MapSet.new(),
            do: tab.id

      for page <- Layouts.nav_pages(), page.id not in @not_pages do
        {:ok, view, _html} = live(conn, page.path)

        unless configure?(page) do
          assert page_title(view) == "#{page.label} · ixway",
                 "#{page.path}: tab title #{inspect(page_title(view))}, nav label #{inspect(page.label)}"

          heading = view |> query("main h1") |> List.first() |> LazyHTML.text() |> String.trim()

          assert heading == page.label,
                 "#{page.path}: heading #{inspect(heading)}, nav label #{inspect(page.label)}"
        end

        cond do
          page.id == :cfg_providers ->
            assert has_element?(view, "main h1", page.label)

            assert has_element?(
                     view,
                     "#settings-tab-subscriptions[aria-current=page]",
                     "Subscription Management"
                   )

          page.id == :backends ->
            assert has_element?(view, "main h2", "Backends")

            assert has_element?(
                     view,
                     "#settings-tab-backends[aria-current=page]",
                     "Provider health"
                   )

          page.id in grouped ->
            assert has_element?(
                     view,
                     ~s(#page-tabs a[href="#{page.path}"][aria-current="page"]),
                     page.label
                   ),
                   "#{page.path}: no current tab named #{inspect(page.label)}"

          true ->
            :ok
        end
      end
    end
  end

  # An owner may manage access, so Configure offers every area.
  defp owner_conn(conn), do: log_in_user(conn, user_fixture(%{role: "owner"}))

  # A signed-in account that is not an operator reads the restricted
  # navigation (`full_dashboard?/1` is false for it).
  defp restricted_conn(conn) do
    user =
      user_fixture(%{
        role: "member",
        people_read: false,
        content_read: false,
        export_aggregate: false,
        export_content: false
      })

    log_in_user(conn, user)
  end

  defp query(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.to_list()
  end

  defp attribute(node, name), do: node |> LazyHTML.attribute(name) |> List.first()
end
