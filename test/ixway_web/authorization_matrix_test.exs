defmodule IxwayWeb.AuthorizationMatrixTest do
  use IxwayWeb.ConnCase, async: false
  import Ecto.Query
  import Ixway.AccountsFixtures

  alias Ixway.{Access, Automation, Execution, Repo}
  alias Ixway.Accounts.{AccessGrant, Scope, UserToken}
  alias IxwayWeb.{AccessPolicy, Router}
  alias IxwayWeb.Plugs.AdminAuth

  @scoped ~w(/news /workspace /workspace/requests/:id /explore /views /dashboards /dashboards/:id /ask /api-docs /docs /docs/ixway /docs/:page /me /me/sessions /me/requests /me/outputs /me/findings /applications /me/jobs /workload /workload/jobs /me/keys /efficiency /efficiency/library /efficiency/:id)
  @personal ~w(/users/security /users/security/passkeys /users/settings /users/settings/confirm-email/:token)
  # Control-MCP approval and credential entry (ADR-0281): any signed-in person
  # mounts them; each shows only the person's own plans and entries, and every
  # decision re-checks the holder and assurance in its context.
  @mcp ~w(/configure/mcp-changes /configure/mcp-changes/:plan_id /configure/mcp-changes/credential/:token)
  @access ["/configure/access"]
  @owner_only ["/me/jobs/cloud-agent"]
  # ADR-0214: legacy pages are admitted by the disclosure they need.
  @aggregate ~w(/organization /spend /spend/reconcile /agents/composition /agents/skills /agents/skills/:skill /agents/mcp-servers /agents/mcp-servers/:server /agents/network /agents/network/hosts/:host /agents/network/categories/:category /agents/bill-of-materials /cache /savings /waste)
  @people ~w(/sessions /insights /inference-debt /workforce /outputs)
  @gateway ~w(/requests /fleet /gateway/queue)
  # Rates, spend and savings: a reader of organization spend, or a pricing editor.
  @pricing_read ~w(/routing /gateway)
  @configure ["/configure/:area"]
  @legacy ~w(/organization /requests /requests/:id /sessions /sessions/:id /turns /applications/:app_id/runs /applications/:app_id/runs/:trace_id /insights /agents/composition /agents/skills /agents/skills/:skill /agents/mcp-servers /agents/mcp-servers/:server /agents/network /agents/network/hosts/:host /agents/network/categories/:category /agents/bill-of-materials /routing /fleet /spend /spend/reconcile /cache /savings /billing /waste /inference-debt /configure/:area /me/keys/connect /gateway/queue /gateway /workforce /outputs /outputs/:id)

  # Independent expected capabilities for every routed controller action.
  # Adding a new route requires an explicit security expectation here.
  @admin_actions %{
    {IxwayWeb.AdminController, :keys} => :credential_issue,
    {IxwayWeb.AdminController, :create_key} => :credential_issue,
    {IxwayWeb.AdminController, :create_harness_bundle} => :credential_issue,
    {IxwayWeb.AdminController, :update_key} => :credential_issue,
    {IxwayWeb.AdminController, :revoke_key} => :credential_issue,
    {IxwayWeb.AdminController, :create_price} => :operator_manage,
    {IxwayWeb.AdminController, :create_webhook} => :operator_manage,
    {IxwayWeb.AdminController, :settings} => :operator_read,
    {IxwayWeb.AdminController, :update_setting} => :operator_manage,
    {IxwayWeb.AdminController, :reset_setting} => :operator_manage,
    {IxwayWeb.AdminController, :secrets} => :operator_read,
    {IxwayWeb.AdminController, :create_secret} => :secret_manage,
    {IxwayWeb.AdminController, :delete_secret} => :secret_manage,
    {IxwayWeb.AdminController, :operations} => :maintenance_run,
    {IxwayWeb.AdminController, :create_operation} => :maintenance_run,
    {IxwayWeb.AdminController, :cancel_operation} => :maintenance_run,
    {IxwayWeb.AdminController, :projects} => :project_configure,
    {IxwayWeb.AdminController, :create_project} => :operator_manage,
    {IxwayWeb.AdminController, :update_project} => :project_configure,
    {IxwayWeb.AdminController, :create_telemetry_credential} => :credential_issue,
    {IxwayWeb.AdminController, :telemetry_credentials} => :credential_issue,
    {IxwayWeb.AdminController, :revoke_telemetry_credential} => :credential_issue,
    {IxwayWeb.AllocationController, :show} => :operator_read,
    {IxwayWeb.AllocationController, :fence} => :operator_manage,
    {IxwayWeb.AllocationController, :release} => :operator_manage,
    {IxwayWeb.BillingController, :index} => :operator_read,
    {IxwayWeb.BillingController, :show} => :operator_read,
    {IxwayWeb.BillingController, :create} => :operator_manage,
    {IxwayWeb.BillingController, :preview} => :operator_manage,
    {IxwayWeb.BillingController, :transition} => :operator_manage,
    {IxwayWeb.SubscriptionController, :index} => :operator_read,
    {IxwayWeb.SubscriptionController, :observe} => :operator_manage,
    {IxwayWeb.CodexAccountController, :index} => :operator_read,
    {IxwayWeb.CodexAccountController, :create} => :operator_manage,
    {IxwayWeb.CodexAccountController, :replace} => :operator_manage,
    {IxwayWeb.CodexAccountController, :policy} => :operator_manage,
    {IxwayWeb.CodexAccountController, :transition} => :operator_manage,
    {IxwayWeb.QueryController, :describe} => :query_read,
    {IxwayWeb.QueryController, :run} => :query_read,
    {IxwayWeb.OrgAdminController, :tree} => :project_configure,
    {IxwayWeb.OrgAdminController, :principals} => :project_configure,
    {IxwayWeb.OrgAdminController, :create_principal} => :project_configure,
    {IxwayWeb.OrgAdminController, :update_principal} => :project_configure,
    {IxwayWeb.OrgAdminController, :units} => :project_configure,
    {IxwayWeb.OrgAdminController, :create_unit} => :project_configure,
    {IxwayWeb.OrgAdminController, :update_unit} => :project_configure,
    {IxwayWeb.OrgAdminController, :memberships} => :project_configure,
    {IxwayWeb.OrgAdminController, :create_membership} => :project_configure,
    {IxwayWeb.OrgAdminController, :end_membership} => :project_configure,
    {IxwayWeb.OrgAdminController, :identities} => :project_configure,
    {IxwayWeb.OrgAdminController, :claim_identity} => :project_configure,
    {IxwayWeb.OrgAdminController, :release_identity} => :project_configure,
    {IxwayWeb.OrgAdminController, :enterprise_posture} => :configure_privacy
  }

  setup do
    {:ok, project} =
      Execution.create_project(%{slug: "web-matrix-#{Ecto.UUID.generate()}", name: "Granted"})

    %{project: project}
  end

  test "every authenticated LiveView route is classified independently" do
    assert Enum.sort(Enum.map(live_routes(), & &1.path)) ==
             Enum.sort(@scoped ++ @personal ++ @mcp ++ @access ++ @legacy ++ @owner_only)
  end

  test "every live route obeys role, disclosure, persisted MFA and session boundaries", ctx do
    routes = live_routes()

    for role <- ~w(owner operator project_admin analyst member) do
      user = user_fixture(%{role: role, people_read: false, content_read: false})

      if role not in ~w(owner operator),
        do: Repo.insert!(%AccessGrant{user_id: user.id, project_id: ctx.project.id, role: role})

      scope = Scope.for_user(user)

      for route <- routes do
        # Without people or content, an owner or operator still reads the
        # org-wide aggregates and opens Configure; nothing that names people.
        global = role in ~w(owner operator)

        # Access opens to account managers and, for Access › Credentials,
        # to whoever administers a project's keys.
        allowed =
          route.path in (@scoped ++ @personal ++ @mcp) or
            owner_route?(route.path, role) or
            (route.path in @access and role in ~w(owner operator project_admin)) or
            (global and route.path in (@aggregate ++ @pricing_read ++ @configure)) or
            (route.path == "/organization" and role in ~w(project_admin analyst))

        assert AccessPolicy.allowed?(view(route), scope) == allowed, "#{role}: #{route.path}"
      end

      if role in ~w(owner operator) do
        # People disclosure opens the people and gateway pages and nothing
        # that needs content.
        user = Repo.update!(Ecto.Changeset.change(user, people_read: true))
        scope = Scope.for_user(user)

        for route <- routes do
          allowed =
            route.path in (@scoped ++
                             @personal ++
                             @mcp ++
                             @aggregate ++ @pricing_read ++ @configure ++ @people ++ @gateway) or
              (route.path in @access and role in ~w(owner operator))

          allowed = allowed or owner_route?(route.path, role)

          assert AccessPolicy.allowed?(view(route), scope) == allowed,
                 "people-only #{role}: #{route.path}"
        end

        user = Repo.update!(Ecto.Changeset.change(user, content_read: true))
        scope = Scope.for_user(user)

        for route <- routes do
          allowed = route.path not in @owner_only or owner_route?(route.path, role)

          assert AccessPolicy.allowed?(view(route), scope) == allowed,
                 "disclosed #{role}: #{route.path}"
        end

        Repo.update_all(from(t in UserToken, where: t.id == ^user.auth_session_id),
          set: [mfa_verified_at: nil]
        )

        scope = Scope.for_user(user)

        for route <- routes do
          denied =
            route.path == "/me/keys/connect" or
              (route.path in @owner_only and not owner_route?(route.path, role))

          assert AccessPolicy.allowed?(view(route), scope) == not denied,
                 "without MFA #{role}: #{route.path}"
        end

        refute Access.allowed?(scope, :access_manage)
      end

      stale = Scope.for_user(user)
      Repo.delete_all(from t in UserToken, where: t.id == ^user.auth_session_id)

      for route <- routes do
        refute AccessPolicy.allowed?(view(route), stale), "revoked #{role}: #{route.path}"
        refute AccessPolicy.allowed?(view(route), nil), "anonymous: #{route.path}"
      end
    end
  end

  test "every protected LiveView HTTP deep link refuses before rendering private data", ctx do
    user = user_fixture(%{role: "analyst", people_read: false, content_read: false})
    Repo.insert!(%AccessGrant{user_id: user.id, project_id: ctx.project.id, role: "analyst"})
    logged_in = log_in_user(ctx.conn, user)

    for route <- live_routes() do
      path = concrete_path(route.path)
      anonymous = get(ctx.conn, path)
      assert redirected_to(anonymous) == "/users/log-in", path

      if route.path in ((@legacy -- ["/organization"]) ++ @access ++ @owner_only) do
        refused = get(logged_in, path)
        assert redirected_to(refused) == "/me", path
        refute refused.resp_body =~ "Granted"
      end
    end
  end

  # A disabled project withdraws its own rows,
  # not every deployment-wide page from everyone.
  test "a disabled deployment project withdraws only its own rows, not the deployment-wide pages",
       ctx do
    Repo.update!(Ecto.Changeset.change(ctx.project, status: "disabled"))

    for role <- ~w(owner operator) do
      user = user_fixture(%{role: role, people_read: true, content_read: true})
      scope = Scope.for_user(user)

      for route <- live_routes() do
        expected = route.path not in @owner_only or owner_route?(route.path, role)

        assert AccessPolicy.allowed?(view(route), scope) == expected,
               "disabled project #{role}: #{route.path}"
      end

      assert AccessPolicy.org_aggregate?(scope)
      assert AccessPolicy.full_dashboard?(scope)
      refute Access.allowed?(scope, :query_read, ctx.project.id)
      refute ctx.project.id in Ixway.Query.Scope.for_caller(scope).projects
    end

    finance = user_fixture(%{role: "finance"}) |> Scope.for_user()
    assert AccessPolicy.allowed?(IxwayWeb.SpendLive, finance)
    assert AccessPolicy.landing_path(finance) == "/spend"
  end

  defp owner_route?(path, role), do: path in @owner_only and role == "owner"

  # ADR-0253 rests on this: the deployment-wide gates skip a disabled
  # project, so whoever passes them must already cover it. They do by
  # construction: `Access.read_population/1` is `:org` only for an owner,
  # operator or not-unit-scoped org reader, and for exactly those roles
  # `permitted?/5` sets `membership` for every project id, grants or none.
  # `permitted_for?/3` is that status-blind check; `allowed?/3` would refuse
  # the disabled project on its status alone.
  test "whoever passes a deployment-wide gate covers every project, disabled ones included",
       ctx do
    Repo.update!(Ecto.Changeset.change(ctx.project, status: "disabled"))
    projects = Execution.deployment_projects()
    active = for p <- projects, p.status == "active", do: p.id
    assert ctx.project.id in Enum.map(projects, & &1.id) and ctx.project.id not in active

    readers =
      for role <- Access.roles(),
          unit_scoped <- [false, true],
          granted <- [false, true] do
        user = user_fixture(%{role: role})
        if unit_scoped, do: Repo.update!(Ecto.Changeset.change(user, unit_scoped: true))

        # Grants on every active project, never on the disabled one.
        if granted,
          do:
            Enum.each(
              active,
              &Repo.insert!(%AccessGrant{user_id: user.id, project_id: &1, role: "analyst"})
            )

        {"#{role} unit_scoped=#{unit_scoped} granted=#{granted}", Scope.for_user(user)}
      end

    passing =
      for {label, scope} <- readers,
          AccessPolicy.org_aggregate?(scope) or AccessPolicy.full_dashboard?(scope),
          do: {label, scope}

    assert Enum.map(passing, &elem(&1, 0)) |> Enum.filter(&String.ends_with?(&1, "granted=false")) ==
             for(
               role <- ~w(owner operator finance leader security_admin),
               unit <-
                 if(role in ~w(owner operator security_admin), do: [false, true], else: [false]),
               do: "#{role} unit_scoped=#{unit} granted=false"
             )

    for {label, scope} <- passing, project <- projects do
      assert Access.permitted_for?(Access.current(scope), :query_read, project.id),
             "#{label} passes a deployment-wide gate without covering #{project.slug}"
    end

    # A project-scoped reader covering every active project, never the disabled one.
    {_, analyst} = Enum.find(readers, &(elem(&1, 0) == "analyst unit_scoped=false granted=true"))
    assert Enum.all?(active, &Access.allowed?(analyst, :query_read, &1))
    refute Access.permitted_for?(Access.current(analyst), :query_read, ctx.project.id)
    refute AccessPolicy.org_aggregate?(analyst)
    refute AccessPolicy.full_dashboard?(analyst)
  end

  test "project administrators can inspect access but need current primary and factor assurance for changes",
       ctx do
    user = user_fixture(%{role: "project_admin"})

    Repo.insert!(%AccessGrant{
      user_id: user.id,
      project_id: ctx.project.id,
      role: "project_admin"
    })

    scope = Scope.for_user(user)
    assert AccessPolicy.allowed?(IxwayWeb.AccessLive, scope)

    now = DateTime.utc_now(:second)

    for updates <- [
          [mfa_verified_at: nil],
          [mfa_verified_at: now, authenticated_method: "magic_link"],
          [mfa_verified_at: DateTime.add(now, -7201), authenticated_method: "password"]
        ] do
      Repo.update_all(from(t in UserToken, where: t.id == ^user.auth_session_id), set: updates)
      assert AccessPolicy.allowed?(IxwayWeb.AccessLive, scope)
      refute Access.allowed?(scope, :access_manage, ctx.project.id)
      assert AccessPolicy.allowed?(IxwayWeb.WorkspaceLive, scope)
    end
  end

  test "every admin action has an explicit capability and rejects missing bearer authentication",
       ctx do
    routes = admin_routes()
    routed_actions = MapSet.new(Enum.map(routes, &{&1.plug, &1.plug_opts}))
    assert routed_actions == MapSet.new(Map.keys(@admin_actions))

    for route <- routes do
      response = dispatch(ctx.conn, @endpoint, route.verb, concrete_path(route.path), %{})
      assert response.status == 401, "#{route.verb} #{route.path}"
    end
  end

  test "every automation route enforces its capability, global scope and independent disclosures",
       ctx do
    {:ok, identity, _token} =
      Automation.provision(
        "matrix-#{Ecto.UUID.generate()}",
        [:query_read],
        [ctx.project.id],
        DateTime.add(DateTime.utc_now(:second), 3600),
        global: true
      )

    for route <- admin_routes() do
      action = Map.fetch!(@admin_actions, {route.plug, route.plug_opts})

      needs_disclosure =
        route.verb == :get and action not in [:query_read, :credential_issue, :project_configure] and
          route.path not in ["/api/admin/settings", "/api/admin/secrets"]

      for actions <- [
            [],
            [action],
            [action, :people_read],
            [action, :content_read],
            [action, :people_read, :content_read]
          ] do
        Repo.update!(
          Ecto.Changeset.change(Repo.reload!(identity),
            actions: Enum.map(actions, &to_string/1),
            global: true
          )
        )

        scope = Automation.current_scope(identity.id)
        conn = Plug.Test.conn(route.verb, concrete_path(route.path))

        expected =
          action in actions and
            (not needs_disclosure or (:people_read in actions and :content_read in actions))

        assert AdminAuth.permitted_route?(conn, scope) == expected,
               "#{route.path}: #{inspect(actions)}"
      end

      Repo.update!(
        Ecto.Changeset.change(Repo.reload!(identity),
          actions: [to_string(action), "people_read", "content_read"],
          global: false
        )
      )

      scope = Automation.current_scope(identity.id)
      conn = Plug.Test.conn(route.verb, concrete_path(route.path))
      project_allowed = action in [:query_read, :credential_issue, :project_configure]

      assert AdminAuth.permitted_route?(conn, scope) == project_allowed,
             "project-only: #{route.path}"
    end

    stale = Automation.current_scope(identity.id)
    {:ok, _} = Automation.revoke(identity.id, identity.revision)

    for route <- admin_routes() do
      conn = Plug.Test.conn(route.verb, concrete_path(route.path))
      refute AdminAuth.permitted_route?(conn, stale), "revoked: #{route.path}"
    end
  end

  test "every admin endpoint enforces valid named bearer permissions and current expiry through HTTP",
       ctx do
    {:ok, identity, token} =
      Automation.provision(
        "http-matrix-#{Ecto.UUID.generate()}",
        [:query_read],
        [ctx.project.id],
        DateTime.add(DateTime.utc_now(:second), 3600),
        global: true
      )

    Repo.update!(Ecto.Changeset.change(identity, actions: []))
    authenticated = put_req_header(ctx.conn, "authorization", "Bearer " <> token)

    for route <- admin_routes() do
      response = dispatch(authenticated, @endpoint, route.verb, concrete_path(route.path), %{})
      assert response.status == 403, "named permission: #{route.verb} #{route.path}"
    end

    Repo.update!(
      Ecto.Changeset.change(identity, expires_at: DateTime.add(DateTime.utc_now(:second), -1))
    )

    # Failed credentials are budgeted per source (30 per window), and this walks
    # every route, so each refusal comes from its own address.
    for {route, index} <- Enum.with_index(admin_routes()) do
      source = %{authenticated | remote_ip: {10, 82, div(index, 256), rem(index, 256)}}
      response = dispatch(source, @endpoint, route.verb, concrete_path(route.path), %{})
      assert response.status == 401, "expired: #{route.verb} #{route.path}"
    end
  end

  defp live_routes do
    Enum.filter(Router.__routes__(), fn route ->
      case route.metadata[:phoenix_live_view] do
        {_, _, _, %{name: :require_authenticated_user}} -> true
        _ -> false
      end
    end)
  end

  defp admin_routes,
    do: Enum.filter(Router.__routes__(), &String.starts_with?(&1.path, "/api/admin/"))

  defp view(route), do: elem(route.metadata.phoenix_live_view, 0)

  defp concrete_path("/configure/:area"), do: "/configure/providers"

  defp concrete_path(path),
    do: Regex.replace(~r/:[a-z_]+/, path, "10000000-0000-0000-0000-000000000001")
end
