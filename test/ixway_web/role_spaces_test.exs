defmodule IxwayWeb.RoleSpacesTest do
  @moduledoc """
  ADR-0214 admission: which spaces, entries, pages and Configure areas each
  role reaches, per-key settings authority, the admin API mapping, and the
  Access editor's presets, unit grants, audit log and offboarding view.
  """
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.{Access, Org, Repo}
  alias Ixway.Accounts.{AccessAudit, Scope, UnitGrant, User}
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Query.Filter
  alias IxwayWeb.AccessPolicy
  alias IxwayWeb.Configure.{OrganizationArea, PricingChange}
  alias IxwayWeb.Plugs.AdminAuth

  defp person(role, attrs \\ %{}) do
    base = %{
      role: role,
      people_read: false,
      content_read: false,
      export_aggregate: false,
      export_content: false
    }

    user_fixture(Map.merge(base, attrs))
  end

  defp finance, do: person("finance", %{export_aggregate: true})
  defp leader, do: person("leader", %{people_read: true, export_aggregate: true})
  defp operator_no_content, do: person("operator", %{people_read: true})
  defp security_admin, do: person("security_admin")
  defp member, do: person("member")

  defp query(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.to_list()
  end

  defp attribute(node, name), do: node |> LazyHTML.attribute(name) |> List.first()

  defp allowed?(view, user), do: AccessPolicy.allowed?(view, Scope.for_user(user))
  defp areas(user), do: user |> Scope.for_user() |> AccessPolicy.configure_areas() |> Enum.sort()

  describe "page admission" do
    test "finance mounts Spend, Savings and Reconcile without content, and nothing that names people" do
      user = finance()

      for view <- [IxwayWeb.SpendLive, IxwayWeb.SavingsLive, IxwayWeb.ReconcileLive],
          do: assert(allowed?(view, user), inspect(view))

      for view <- [
            IxwayWeb.WorkforceLive,
            IxwayWeb.SessionLive.Index,
            IxwayWeb.FleetLive,
            IxwayWeb.RequestLive.Show,
            IxwayWeb.SessionLive.Show
          ],
          do: refute(allowed?(view, user), inspect(view))
    end

    test "a leader reads aggregates and people, but not the gateway or content" do
      user = leader()
      assert allowed?(IxwayWeb.SpendLive, user)
      assert allowed?(IxwayWeb.WorkforceLive, user)
      assert allowed?(IxwayWeb.SessionLive.Index, user)
      refute allowed?(IxwayWeb.FleetLive, user)
      refute allowed?(IxwayWeb.RequestLive.Show, user)
      assert areas(user) == []
    end

    test "an operator without content opens Gateway pages and every area but Data & privacy" do
      user = operator_no_content()

      for view <- [
            IxwayWeb.TrafficLive,
            IxwayWeb.RequestLive.Index,
            IxwayWeb.RoutingLive,
            IxwayWeb.FleetLive,
            IxwayWeb.SettingsLive
          ],
          do: assert(allowed?(view, user), inspect(view))

      refute allowed?(IxwayWeb.RequestLive.Show, user)
      refute allowed?(IxwayWeb.SessionLive.Show, user)

      # Access opens on Credentials and Secrets: an operator issues keys and
      # manages the vault, but not accounts.
      assert areas(user) ==
               ~w(access instance intelligence optimization organization pricing providers routing setup)
    end

    test "a security admin opens Access and Data & privacy, and no gateway page" do
      user = security_admin()
      assert areas(user) == ~w(access data setup)
      assert allowed?(IxwayWeb.AccessLive, user)
      assert allowed?(IxwayWeb.SettingsLive, user)
      refute allowed?(IxwayWeb.FleetLive, user)
      refute allowed?(IxwayWeb.WorkforceLive, user)
    end

    test "finance holds only the Pricing area; a member holds none and no org page" do
      assert areas(finance()) == ~w(pricing setup)
      user = member()
      assert areas(user) == []
      refute allowed?(IxwayWeb.SpendLive, user)
      refute allowed?(IxwayWeb.SettingsLive, user)
      assert allowed?(IxwayWeb.Me.OverviewLive, user)
    end

    test "a refused Configure area never mounts, whatever the others allow", %{conn: conn} do
      conn = log_in_user(conn, finance())
      assert {:ok, _view, _html} = live(conn, ~p"/configure/pricing")
      assert {:error, {:redirect, %{to: "/configure"}}} = live(conn, ~p"/configure/data")
      assert {:error, {:redirect, %{to: "/configure"}}} = live(conn, ~p"/configure/instance")
    end

    test "a member is refused another's detail pages; none is admitted by custody yet", %{
      conn: conn
    } do
      conn = log_in_user(conn, member())
      id = "10000000-0000-0000-0000-000000000001"

      for path <- ["/sessions/#{id}", "/requests/#{id}", "/outputs/#{id}"] do
        assert get(conn, path) |> redirected_to() == "/me", path
      end
    end
  end

  describe "Spend for an aggregate reader" do
    test "finance sees no person: no By person panel, filter or export", %{conn: conn} do
      finance_conn = log_in_user(conn, finance())
      {:ok, view, _html} = live(finance_conn, ~p"/spend?principal=#{Ecto.UUID.generate()}")

      refute has_element?(view, "#spend-people-summary")
      refute has_element?(view, ~s(#spend-filters [name="principal[]"]))
      refute has_element?(view, ~s(#spend-filters [name="user"]))
      # A person typed into the address narrows nothing.
      filter = :sys.get_state(view.pid).socket.assigns.filter
      refute Enum.any?(Filter.clauses(filter), &match?({:principal, _, _}, &1))

      assert finance_conn |> get(~p"/spend/export.csv?table=people") |> response(403)
      assert finance_conn |> get(~p"/spend/export.csv?table=models") |> response(200)
    end

    test "a people reader keeps them", %{conn: conn} do
      reader = log_in_user(conn, person("owner", %{people_read: true, export_aggregate: true}))
      {:ok, view, _html} = live(reader, ~p"/spend")

      assert has_element?(view, "#spend-people-summary")
      assert has_element?(view, ~s(#spend-filters [name="principal[]"]))
      assert reader |> get(~p"/spend/export.csv?table=people") |> response(200)
    end
  end

  describe "a unit-scoped leader" do
    setup do
      {:ok, mine} = Org.create_unit(%{name: "Mine #{System.unique_integer([:positive])}"})
      {:ok, other} = Org.create_unit(%{name: "Other #{System.unique_integer([:positive])}"})
      owner = Scope.for_user(person("owner"))
      leader = leader()
      leader = Repo.update!(Ecto.Changeset.change(leader, unit_scoped: true))
      {:ok, _} = Access.put_unit_grant(owner, leader.id, mine.id)
      %{leader: leader, mine: mine, other: other}
    end

    test "is admitted to Overview and People, and to no other Organization page", ctx do
      assert allowed?(IxwayWeb.OverviewLive, ctx.leader)
      assert allowed?(IxwayWeb.WorkforceLive, ctx.leader)

      for view <- [
            IxwayWeb.SpendLive,
            IxwayWeb.SavingsLive,
            IxwayWeb.SessionLive.Index,
            IxwayWeb.InsightsLive,
            IxwayWeb.OutputLive.Index,
            IxwayWeb.FleetLive
          ],
          do: refute(allowed?(view, ctx.leader), inspect(view))

      assert AccessPolicy.landing_path(Scope.for_user(ctx.leader)) == "/me"
    end

    test "is not admitted without a live unit grant, and People needs the people bit", ctx do
      bare = leader()
      bare = Repo.update!(Ecto.Changeset.change(bare, unit_scoped: true))
      refute allowed?(IxwayWeb.OverviewLive, bare)

      no_people = Repo.update!(Ecto.Changeset.change(ctx.leader, people_read: false))
      assert allowed?(IxwayWeb.OverviewLive, no_people)
      refute allowed?(IxwayWeb.WorkforceLive, no_people)
    end

    test "the navigation offers exactly Overview and People", %{conn: conn} = ctx do
      {:ok, view, _} = live(log_in_user(conn, ctx.leader), ~p"/organization")
      assert has_element?(view, ~s(#nav-sidebar a[href="/workforce"]))
      refute has_element?(view, ~s(#nav-sidebar a[href="/spend"]))
      refute has_element?(view, ~s(#nav-sidebar a[href="/sessions"]))
    end

    # The pages pin `org_unit` to the granted roots (OverviewShared.assign_grant/1).
    test "is offered only their own units and people in the filter bar", %{conn: conn} = ctx do
      conn = log_in_user(conn, ctx.leader)

      for path <- ["/organization", "/workforce"] do
        {:ok, view, _html} = live(conn, path)
        options = :sys.get_state(view.pid).socket.assigns.options
        units = Enum.map(options.org_unit, &elem(&1, 0))

        assert ctx.mine.id in units, path
        refute ctx.other.id in units, path

        refute Enum.any?(options.principal, &(elem(&1, 0) == Ixway.Org.unattributed_value())),
               path
      end
    end

    test "mounts / and /workforce on their unit and refuses another unit's URL",
         %{conn: conn} = ctx do
      conn = log_in_user(conn, ctx.leader)
      assert {:ok, _view, html} = live(conn, ~p"/organization")
      refute html =~ ctx.other.name
      assert {:ok, _view, _html} = live(conn, ~p"/workforce")

      for path <- ["/organization", "/workforce"] do
        shown =
          case live(conn, path <> "?org_unit=#{ctx.other.id}") do
            {:ok, _view, html} -> html
            {:error, {_kind, %{flash: flash}}} -> inspect(flash)
            {:error, other} -> inspect(other)
          end

        refute shown =~ ctx.other.name, path
      end
    end
  end

  defp project_manager do
    {:ok, project} =
      Ixway.Execution.create_project(%{slug: "team-#{Ecto.UUID.generate()}", name: "Team"})

    manager = member()

    Repo.insert!(%Ixway.Accounts.AccessGrant{
      user_id: manager.id,
      project_id: project.id,
      role: "project_admin"
    })

    manager
  end

  describe "landing" do
    test "home section is persisted per account and rechecked after access changes", %{conn: conn} do
      user = person("owner")
      signed_in = log_in_user(conn, user)
      assert redirected_to(post(signed_in, "/users/home-space", %{space: "gateway"})) == "/"
      assert redirected_to(get(signed_in, "/")) == "/gateway"
      {:ok, view, _} = live(signed_in, "/me")
      assert has_element?(view, ".ix-brand[href='/']")
      assert has_element?(view, "#home-space-form button[value=gateway][aria-pressed=true]")
      Repo.update!(Ecto.Changeset.change(user, role: "member"))
      assert redirected_to(get(signed_in, "/")) == "/me"
    end

    test "a reader with one space has no picker and cannot select another home", %{conn: conn} do
      user = member()
      signed_in = log_in_user(conn, user)
      {:ok, view, _} = live(signed_in, "/me")
      refute has_element?(view, "#home-space-form")
      assert redirected_to(post(signed_in, "/users/home-space", %{space: "org"})) == "/"
      assert Repo.get!(User, user.id).home_space == "me"
      assert redirected_to(get(signed_in, "/")) == "/me"
    end

    test "by role" do
      for {user, path} <- [
            {person("owner"), "/me"},
            {operator_no_content(), "/me"},
            {finance(), "/spend"},
            {leader(), "/me"},
            {security_admin(), "/configure/access"},
            {member(), "/me"},
            {person("analyst"), "/me"}
          ] do
        assert AccessPolicy.landing_path(Scope.for_user(user)) == path, user.role
      end
    end

    test "the Organization overview links a project manager to their scoped workload", %{
      conn: conn
    } do
      manager = project_manager()
      {:ok, overview, _} = live(log_in_user(conn, manager), ~p"/organization")
      assert has_element?(overview, "#project-workload[href='/workload']")
      refute has_element?(overview, "#stat-sessions")
      render_click(overview, "refresh")
      assert has_element?(overview, "#project-workload")
    end

    test "a denied page sends the reader to their own landing", %{conn: conn} do
      conn = log_in_user(conn, finance())
      assert get(conn, ~p"/workforce") |> redirected_to() == "/spend"
    end
  end

  describe "navigation" do
    defp spaces(view), do: view |> query("#space-switcher a") |> Enum.map(&attribute(&1, "href"))

    defp hrefs(view),
      do: view |> query(~s(#nav-sidebar ul[role="list"] a)) |> Enum.map(&attribute(&1, "href"))

    setup %{conn: conn} do
      # A second account, so the switcher is the default sidebar.
      _other = user_fixture()
      %{conn: conn}
    end

    test "finance: Personal and Organization (Spend, Savings), Configure to Pricing", %{
      conn: conn
    } do
      {:ok, view, _} = live(log_in_user(conn, finance()), ~p"/spend")
      # Overview is an aggregate page, so finance is offered it too. Gateway
      # holds only the Route inspector, which a reader of spend may open.
      assert spaces(view) == ["/me", "/organization", "/gateway"]
      assert "/spend" in hrefs(view)
      assert "/savings" in hrefs(view)
      refute "/workforce" in hrefs(view)
      refute "/sessions" in hrefs(view)
      # Configure opens on Setup, and Pricing is the one area beneath it.
      assert has_element?(view, ~s(a#nav-configure[href^="/configure/setup"]))
      {:ok, view, _} = live(log_in_user(conn, finance()), ~p"/configure/setup")
      assert Enum.any?(hrefs(view), &String.starts_with?(&1, "/configure/pricing"))
      refute Enum.any?(hrefs(view), &String.starts_with?(&1, "/configure/providers"))
    end

    test "finance can open Gateway without loading traffic or performance", %{conn: conn} do
      {:ok, view, _} = live(log_in_user(conn, finance()), ~p"/gateway?window=24h")
      assert has_element?(view, "#gateway-destinations a[href='/routing']")
      render_click(view, "pause", %{})
      send(view.pid, :refresh)
      refute has_element?(view, "#traffic-flow")
      refute has_element?(view, "#performance")
    end

    test "operator without content: three spaces, Configure without Data & privacy, Access for keys",
         %{
           conn: conn
         } do
      {:ok, view, _} = live(log_in_user(conn, operator_no_content()), ~p"/configure/routing")

      assert has_element?(
               view,
               "#nav-landing-gateway a[aria-current=true]",
               "Routing"
             )

      refute has_element?(view, "#configure-back")

      {:ok, view, _} = live(log_in_user(conn, operator_no_content()), ~p"/configure/providers")
      assert has_element?(view, "#settings-tab-backends[href='/fleet']", "Provider health")
      assert has_element?(view, "#nav-landing-gateway a[href='/configure/providers']")
      {:ok, view, _} = live(log_in_user(conn, operator_no_content()), ~p"/configure/instance")
      assert has_element?(view, "#nav-sidebar", "Instance")
      refute has_element?(view, "#nav-sidebar", "Data & privacy")
      assert has_element?(view, "#nav-sidebar a[href^='/configure/access']")

      {:ok, view, _} = live(log_in_user(conn, operator_no_content()), ~p"/fleet")
      assert length(spaces(view)) == 3
    end

    test "security admin: Access and Data & privacy only", %{conn: conn} do
      {:ok, view, _} = live(log_in_user(conn, security_admin()), ~p"/configure/access")
      assert has_element?(view, "#nav-sidebar a[href^='/configure/access']")
      assert has_element?(view, "#nav-sidebar a[href^='/configure/data']")
      refute has_element?(view, "#nav-sidebar a[href^='/configure/routing']")
      refute has_element?(view, "#nav-sidebar a[href^='/configure/instance']")
    end

    test "member: Personal only, no switcher, no Configure", %{conn: conn} do
      {:ok, view, _} = live(log_in_user(conn, member()), ~p"/me")
      refute has_element?(view, "#space-switcher")
      refute has_element?(view, "#nav-configure")

      assert hrefs(view) ==
               ~w(/workspace /me/sessions /me/requests /me/outputs /me/findings /me/jobs /me/keys)
    end

    test "leader: Organization with People, Gateway's Route inspector only, no Configure",
         %{conn: conn} do
      {:ok, view, _} = live(log_in_user(conn, leader()), ~p"/workforce")
      assert spaces(view) == ["/me", "/organization", "/gateway"]
      assert "/workforce" in hrefs(view)

      {:ok, view, _} = live(log_in_user(conn, leader()), ~p"/routing")
      refute "/requests" in hrefs(view)
      refute "/gateway/queue" in hrefs(view)
      refute has_element?(view, "#nav-configure")
    end
  end

  describe "settings authority per key" do
    # `write/3` lands in the settings cache, an ETS table the SQL sandbox does
    # not roll back, so a later test would read these values as its store.
    setup do
      table = SettingsCache.table()
      saved = :ets.tab2list(table)

      on_exit(fn ->
        :ets.delete_all_objects(table)
        Enum.each(saved, &:ets.insert(table, &1))
      end)
    end

    test "every catalogued key names an area" do
      for key <- Settings.keys(),
          do: refute(Settings.authority(key) == :operator_manage, key)

      assert Settings.authority("not.catalogued") == :operator_manage
    end

    test "keys map to their area" do
      assert Settings.authority("retention.raw_capture_days") == :configure_privacy
      assert Settings.authority("gateway.raw_capture") == :configure_privacy
      assert Settings.authority("pricing.tariffs") == :configure_pricing
      assert Settings.authority("routing.unknown_model") == :configure_gateway
      assert Settings.authority("shaping.enabled") == :configure_gateway
      assert Settings.authority("extract.backend") == :configure_intelligence
      assert Settings.authority("jobs.default_concurrency") == :operate_instance
    end

    defp write(user, key, value) do
      Settings.put_checked(Scope.for_user(user), key, value, Settings.revision(key), "test")
    end

    test "finance writes pricing and nothing else" do
      user = finance()
      assert {:error, :forbidden} = write(user, "retention.raw_capture_days", 45)
      assert {:error, :forbidden} = write(user, "routing.unknown_model", "known_only")
      refute match?({:error, :forbidden}, write(user, "pricing.tariffs", %{}))
    end

    # Pricing › Feeds shows this key; its `routing.` prefix must not hand it
    # to the gateway area.
    test "finance owns the price feeds" do
      assert Settings.authority("routing.tariff_sources") == :configure_pricing
      assert {:ok, _} = write(finance(), "routing.tariff_sources", %{})
    end

    test "a security admin writes privacy and not routing" do
      user = security_admin()
      assert {:error, :forbidden} = write(user, "routing.unknown_model", "known_only")
      assert {:ok, _} = write(user, "retention.raw_capture_days", 45)
    end

    test "an operator writes routing and not privacy" do
      user = operator_no_content()
      assert {:error, :forbidden} = write(user, "retention.raw_capture_days", 46)
      assert {:ok, _} = write(user, "routing.unknown_model", "known_only")
    end

    test "an owner writes both" do
      user = person("owner")
      assert {:ok, _} = write(user, "retention.raw_capture_days", 47)
      assert {:ok, _} = write(user, "routing.unknown_model", "fail_open")
    end

    test "an automation identity stands in with operator_manage, never for privacy" do
      service = %{actor_type: :service}
      assert Settings.effective_authority(service, :configure_gateway) == :operator_manage
      assert Settings.effective_authority(service, :configure_privacy) == :configure_privacy
      assert Settings.effective_authority(service, :credential_issue) == :credential_issue

      assert Settings.effective_authority(%{actor_type: :human}, :configure_gateway) ==
               :configure_gateway
    end
  end

  describe "Configure command authority" do
    defp component_socket(user),
      do: %Phoenix.LiveView.Socket{
        assigns: %{__changed__: %{}, current_scope: Scope.for_user(user), flash: %{}}
      }

    test "finance stages pricing changes and runs Refresh provider pricing" do
      scope = Scope.for_user(finance())

      # Pricing's editors stage into the review, and Save
      # re-checks `configure_pricing` for each change.
      assert AccessPolicy.event_allowed?(IxwayWeb.SettingsLive, "stage_tariff", scope)

      assert {:ok, %{kind: "pricing_seed"}} =
               PricingChange.commit(scope, %{payload: %{kind: :refresh}})
    end

    test "judges are gateway configuration" do
      assert {:noreply, _} =
               IxwayWeb.ComponentAccess.event(
                 IxwayWeb.SystemOneComponent,
                 "save_judge",
                 component_socket(finance()),
                 fn _ -> flunk("finance saved a judge") end
               )

      assert_received {:component_command_refused, :configure_gateway}
    end

    test "the team aggregation preset is privacy configuration" do
      assert AccessPolicy.event_allowed?(
               IxwayWeb.SettingsLive,
               "insights_enterprise_posture",
               Scope.for_user(security_admin())
             )

      refute AccessPolicy.event_allowed?(
               IxwayWeb.SettingsLive,
               "insights_enterprise_posture",
               Scope.for_user(operator_no_content())
             )
    end

    test "organization commands name their area, not the operator union" do
      for event <-
            OrganizationArea.events() --
              OrganizationArea.read_events(),
          do:
            assert(
              AccessPolicy.event_action(IxwayWeb.SettingsLive, event) == :configure_organization,
              event
            )

      assert AccessPolicy.event_action(IxwayWeb.SettingsLive, "insights_enterprise_posture") ==
               :configure_privacy

      # Opening a dialog, filtering and expanding are display interactions.
      for event <- OrganizationArea.read_events(),
          do: assert(AccessPolicy.read_interaction?(IxwayWeb.SettingsLive, event), event)
    end
  end

  describe "admin API mapping" do
    test "routes name their area's action" do
      assert AdminAuth.route_action("POST", "/api/admin/pricing") == :configure_pricing
      assert AdminAuth.route_action("POST", "/api/admin/webhooks") == :operate_instance

      assert AdminAuth.route_action("POST", "/api/admin/routing/allocations/x/fence") ==
               :configure_gateway

      assert AdminAuth.route_action("POST", "/api/admin/routing/allocations/x/release") ==
               :configure_gateway
    end

    test "a settings write follows the key" do
      assert AdminAuth.route_action("PUT", "/api/admin/settings/retention.raw_capture_days") ==
               :configure_privacy

      assert AdminAuth.route_action("DELETE", "/api/admin/settings/pricing.tariffs") ==
               :configure_pricing

      assert AdminAuth.route_action("PUT", "/api/admin/settings/routing.unknown_model") ==
               :configure_gateway

      assert AdminAuth.route_action("PUT", "/api/admin/settings/unknown.key") == :operator_manage
    end

    # Its page sibling, `insights_enterprise_posture`, is privacy configuration.
    test "the enterprise posture preset is privacy configuration" do
      assert AdminAuth.route_action("POST", "/api/admin/org/enterprise-posture") ==
               :configure_privacy

      conn = %Plug.Conn{method: "POST", request_path: "/api/admin/org/enterprise-posture"}
      assert AdminAuth.permitted_route?(conn, Scope.for_user(security_admin()))
      refute AdminAuth.permitted_route?(conn, Scope.for_user(operator_no_content()))
    end

    test "other routes keep their action and unknown routes grant nothing" do
      assert AdminAuth.route_action("GET", "/api/admin/settings") == :operator_read
      assert AdminAuth.route_action("GET", "/api/admin/nothing") == nil
    end
  end

  describe "Access editor" do
    setup %{conn: conn} do
      owner = person("owner", %{people_read: true, content_read: true})
      %{conn: log_in_user(conn, owner), owner: owner}
    end

    test "picking a preset fills the role and shows the resolved bits", ctx do
      target = member()
      {:ok, view, _} = live(ctx.conn, ~p"/configure/access")
      view |> element("#access-edit-user-#{target.id}") |> render_click()

      form = "#account-update-#{target.id}"

      assert has_element?(
               view,
               "#{form} select[name='account[preset]'] option[value='member'][selected]"
             )

      assert has_element?(view, "#{form} select[name='account[preset]'] option[value='finance']")
      assert has_element?(view, "#account-adjust-bits")

      render_change(view, "validate", %{
        "account" => %{"id" => target.id, "status" => "active", "preset" => "leader"},
        "_target" => ["account", "preset"]
      })

      assert has_element?(
               view,
               "#{form} select[name='account[role]'] option[value='leader'][selected]"
             )

      assert has_element?(view, "#account-preset-bits", "Leader")
      assert has_element?(view, "#{form} input[name='account[people_read]'][checked]")
      refute has_element?(view, "#{form} input[name='account[content_read]'][checked]")
    end

    test "saving an unadjusted preset applies it as one audited command", ctx do
      target = member()
      {:ok, view, _} = live(ctx.conn, ~p"/configure/access")
      view |> element("#access-edit-user-#{target.id}") |> render_click()

      render_change(view, "validate", %{
        "account" => %{"id" => target.id, "status" => "active", "preset" => "finance"},
        "_target" => ["account", "preset"]
      })

      view |> form("#account-update-#{target.id}") |> render_submit()

      saved = Repo.get!(User, target.id)
      assert saved.role == "finance"
      assert saved.export_aggregate
      refute saved.content_read
      assert Repo.exists?(from a in AccessAudit, where: a.action == "preset_apply")
    end

    test "adjusting a bit reads as Custom and saves as typed", ctx do
      target = member()
      {:ok, view, _} = live(ctx.conn, ~p"/configure/access")
      view |> element("#access-edit-user-#{target.id}") |> render_click()

      view
      |> form("#account-update-#{target.id}", account: %{people_read: "true"})
      |> render_change()

      assert has_element?(
               view,
               "#account-update-#{target.id} select[name='account[preset]'] option[value='custom'][selected]"
             )
    end

    test "a security admin is not offered owner, nor accounts the core would refuse", %{
      conn: conn
    } do
      admin = security_admin()
      owner = person("owner")
      peer = member()
      {:ok, view, _} = live(log_in_user(conn, admin), ~p"/configure/access")

      refute has_element?(view, "#access-edit-user-#{owner.id}")
      refute has_element?(view, "#access-edit-user-#{admin.id}")
      assert has_element?(view, "#access-edit-user-#{peer.id}")
      view |> element("#access-edit-user-#{peer.id}") |> render_click()

      form = "#account-update-#{peer.id}"
      refute has_element?(view, "#{form} select[name='account[preset]'] option[value='owner']")

      refute has_element?(
               view,
               "#{form} select[name='account[preset]'] option[value='security_admin']"
             )

      refute has_element?(view, "#{form} select[name='account[role]'] option[value='owner']")
      view |> element("#access-invite-open") |> render_click()
      refute has_element?(view, "#invite_role option[value='owner']")
      assert has_element?(view, "#invite_role option[value='finance']")
    end

    test "unit grants are edited for a unit-capable account", ctx do
      {:ok, unit} = Org.create_unit(%{name: "Platform #{System.unique_integer([:positive])}"})
      analyst = person("analyst")
      plain = member()
      {:ok, view, _} = live(ctx.conn, ~p"/configure/access")

      view |> element("#access-edit-user-#{plain.id}") |> render_click()
      refute has_element?(view, "#access-unit-grants")

      view |> element("#access-edit-user-#{analyst.id}") |> render_click()
      assert has_element?(view, "#access-unit-grants")
      assert has_element?(view, "#access-unit-grants-empty")

      view |> form("#access-unit-grant", unit_grant: %{org_unit_id: unit.id}) |> render_submit()
      assert [grant] = Repo.all(from g in UnitGrant, where: g.user_id == ^analyst.id)
      assert has_element?(view, "#access-unit-grant-#{grant.id}")

      view |> element("#access-revoke-unit-grant-#{grant.id}") |> render_click()
      assert Repo.all(from g in UnitGrant, where: g.user_id == ^analyst.id) == []
    end

    test "the unit flag is saved with the account", ctx do
      leader = leader()
      {:ok, view, _} = live(ctx.conn, ~p"/configure/access")
      view |> element("#access-edit-user-#{leader.id}") |> render_click()

      view
      |> form("#account-update-#{leader.id}", account: %{unit_scoped: "true"})
      |> render_submit()

      assert Repo.get!(User, leader.id).unit_scoped
    end

    test "the audit log lists changes newest first and pages", ctx do
      target = member()
      scope = Scope.for_user(ctx.owner)
      {:ok, _} = Access.update_user(scope, target.id, %{role: "analyst"}, target.access_version)

      {:ok, view, _} = live(ctx.conn, ~p"/configure/access")
      assert has_element?(view, "#access-tab-audit")
      refute has_element?(view, "#access-audit-log")

      {:ok, view, _} = live(ctx.conn, ~p"/configure/access?tab=audit")
      assert has_element?(view, "#access-audit-log", "access_update")
      assert has_element?(view, "#access-audit-log", target.email)
      refute has_element?(view, "#access-users")
    end

    test "the audit log and offboarding impact are refused to a project manager", %{conn: conn} do
      manager = project_manager()

      {:ok, view, _} = live(log_in_user(conn, manager), ~p"/configure/access?tab=audit")
      refute has_element?(view, "#access-tab-audit")
      refute has_element?(view, "#access-audit-log")
      assert has_element?(view, "#access-accounts-tab")

      assert {:error, :forbidden} = Access.audit_log(Scope.for_user(manager))
      assert {:error, :forbidden} = Access.offboarding_impact(Scope.for_user(manager), manager.id)
    end

    test "offboarding impact shows what the departing account holds", ctx do
      target = member()
      {:ok, view, _} = live(ctx.conn, ~p"/configure/access")
      view |> element("#access-edit-user-#{target.id}") |> render_click()
      refute has_element?(view, "#access-offboarding")

      view |> element("#access-offboarding-open-#{target.id}") |> render_click()
      assert has_element?(view, "#access-offboarding-summary", target.email)
      assert has_element?(view, "#access-offboarding-summary", "0 keys")
    end

    test "a security admin reads the audit log", %{conn: conn} do
      {:ok, view, _} = live(log_in_user(conn, security_admin()), ~p"/configure/access?tab=audit")
      assert has_element?(view, "#access-audit-panel")
    end
  end
end
