defmodule IxwayWeb.AccessPolicy do
  @moduledoc "Browser authorization, shared by HTTP, mounts and live callbacks."
  alias Ixway.{Access, Accounts}
  alias Ixway.Codex.Login, as: CodexLogin
  alias Ixway.Operator.SettingsCache
  alias Ixway.Query.{ReadPolicy, Scope}
  alias IxwayWeb.AccessPolicy.Interactions
  alias IxwayWeb.{BrowserSession, UserAuth}
  alias Phoenix.LiveView.Socket

  @type event_result :: {:noreply, Socket.t()} | {:reply, map(), Socket.t()}

  # "Personal" shows the viewer their own work, so any signed-in account may
  # open it. The `Me.*` pages read personal custody through `Ixway.MyUsage`;
  # the other entries apply their own project, query or credential scope.
  @scoped [
    IxwayWeb.NewsLive,
    IxwayWeb.WorkspaceLive,
    IxwayWeb.Me.OverviewLive,
    IxwayWeb.Me.SessionsLive,
    IxwayWeb.Me.RequestsLive,
    IxwayWeb.Me.OutputsLive,
    IxwayWeb.Me.FindingsLive,
    IxwayWeb.Me.JobsLive,
    IxwayWeb.WorkloadLive,
    IxwayWeb.ProjectJobsLive,
    IxwayWeb.ExploreLive,
    IxwayWeb.SavedViewsLive,
    IxwayWeb.DashboardLive.Index,
    IxwayWeb.DashboardLive.Show,
    IxwayWeb.AskLive,
    IxwayWeb.ApiKeysLive,
    IxwayWeb.EfficiencyLive
  ]
  # Detail pages a signed-in human may mount, admitted *row by row* by custody
  # or a leader's reach (`Ixway.MyUsage.admit/2`, ADR-0214, ADR-0301): the
  # mount decides from the row, and `check/1` repeats the decision on every
  # tick, event and async result. An org-wide (`full_dashboard?/1`) reader is
  # admitted as before, whatever the row. A page of these that has no
  # `:custody` assign admits only that reader.
  @custody_details [
    IxwayWeb.RequestLive.Show,
    IxwayWeb.SessionLive.Show,
    IxwayWeb.OutputLive.Show,
    IxwayWeb.ApplicationLive.Runs,
    IxwayWeb.ApplicationLive.Show
  ]
  @nested [IxwayWeb.AskDrawerLive, IxwayWeb.PinnedQueriesLive]
  @personal [IxwayWeb.UserLive.Settings, IxwayWeb.UserLive.Passkeys]
  @administration [IxwayWeb.AccessLive]
  # Control-MCP approval and credential entry (ADR-0281 decisions 5 and 6).
  # Any signed-in person may mount them: each lists only the person's own
  # plans and entries, and every decision re-checks the holder and fresh
  # assurance in `Ixway.Admin.Plans` and `Ixway.MCP.CredentialEntries`, so
  # their events are admitted by the page, not by `operator_manage`.
  @self_checked [IxwayWeb.MCPChangesLive, IxwayWeb.MCPCredentialEntryLive]
  @configuration [
    IxwayWeb.MCPChangesLive,
    IxwayWeb.MCPCredentialEntryLive,
    IxwayWeb.UserLive.Settings,
    IxwayWeb.UserLive.Passkeys,
    IxwayWeb.AccessLive,
    IxwayWeb.ApiKeysLive,
    IxwayWeb.SettingsLive,
    IxwayWeb.HarnessLive,
    IxwayWeb.APIReferenceLive,
    IxwayWeb.DocsLive
  ]
  @drawer_caller_fields ~w(actor_type actor_id role access_version permissions self_content authenticated_at authenticated_method mfa_verified_at auth_session_id)a
  @drawer_user_fields ~w(id email hashed_password confirmed_at status role access_version self_content people_read content_read export_aggregate export_content totp_secret totp_last_step invitation_id)a

  # ADR-0214 decision 4: a page is admitted by the disclosure it needs, never
  # by content by default. The classification of every legacy page is here;
  # a page named in none of these lists stays at `full_dashboard?/1`.
  #
  # Aggregate: figures with no identities.
  @aggregate [
    IxwayWeb.OverviewLive,
    IxwayWeb.SpendLive,
    IxwayWeb.CompositionLive,
    IxwayWeb.SkillsLive,
    IxwayWeb.SkillLive,
    IxwayWeb.MCPLive,
    IxwayWeb.MCPServerLive,
    IxwayWeb.NetworkLive,
    IxwayWeb.NetworkTargetLive,
    IxwayWeb.AIBOMLive,
    IxwayWeb.CacheLive,
    IxwayWeb.WasteLive,
    IxwayWeb.ReconcileLive,
    IxwayWeb.SavingsLive
  ]
  # People: named people, sessions, outputs and work, under the aggregation gate.
  @people [
    IxwayWeb.WorkforceLive,
    IxwayWeb.SessionLive.Index,
    IxwayWeb.OutputLive.Index,
    IxwayWeb.InsightsLive,
    IxwayWeb.InferenceDebtLive
  ]
  # Gateway: operator reads of routing and backend state plus request metadata.
  @gateway [
    IxwayWeb.QueueLive,
    IxwayWeb.RequestLive.Index,
    IxwayWeb.FleetLive
  ]

  @doc "Allows route prices to readers of organization spend and to pricing administrators."
  @spec routing_prices?(caller :: struct() | nil) :: boolean()
  def routing_prices?(caller), do: org_aggregate?(caller) or configure_pricing?(caller)

  # Configure area slug to the capability that opens it. `access` follows
  # `AccessLive`'s own gate, and `setup` opens with any settings area.
  @area_action %{
    "providers" => :configure_gateway,
    "routing" => :configure_gateway,
    "optimization" => :configure_gateway,
    "pricing" => :configure_pricing,
    "organization" => :configure_organization,
    "data" => :configure_privacy,
    "intelligence" => :configure_intelligence,
    "instance" => :operate_instance
  }

  @doc """
  Owner or operator holding every disclosure on every active project: the
  reader the legacy, deployment-wide pages were written for. Pages not
  classified as aggregate, people, content or gateway still admit exactly this
  reader. A disabled project is not asked about: nobody holds `query_read` on
  it, so requiring it would withdraw these pages from everyone.
  """
  @spec full_dashboard?(caller :: struct() | nil) :: boolean()
  def full_dashboard?(nil), do: false

  def full_dashboard?(caller), do: Access.pass(fn -> full_dashboard_now?(caller) end)

  defp full_dashboard_now?(caller) do
    caller = Access.current(caller)

    not is_nil(caller) and caller.role in ~w(owner operator deployment_operator) and
      Access.allowed?(caller, :operator_read) and
      Access.allowed?(caller, :people_read) and Access.allowed?(caller, :content_read) and
      Enum.all?(
        active_projects(),
        &Access.allowed?(caller, :query_read, &1.id)
      )
  end

  @doc """
  Reads every project and unit (not a project- or unit-scoped reader) with
  aggregate authority. Like the legacy gate it replaces, it also needs
  `query_read` on every active deployment project. A disabled project
  withdraws only its own rows (`Ixway.Access.projects/2` lists active projects
  only); it does not withdraw the deployment-wide pages.
  """
  @spec org_aggregate?(caller :: struct() | nil) :: boolean()
  def org_aggregate?(nil), do: false

  def org_aggregate?(caller), do: Access.pass(fn -> org_aggregate_now?(caller) end)

  defp org_aggregate_now?(caller, projects \\ nil) do
    caller = Access.current(caller)
    projects = projects || active_projects()

    not is_nil(caller) and Access.read_population(caller) == :org and
      Access.allowed?(caller, :aggregate_read) and
      Enum.all?(
        projects,
        &Access.allowed?(caller, :query_read, &1.id)
      )
  end

  @doc """
  A unit-scoped reader with at least one live unit grant and aggregate
  authority (ADR-0215). Admitted only to the pages that pin `org_unit` to the
  granted roots: Overview and People.
  """
  @spec unit_aggregate?(caller :: struct() | nil) :: boolean()
  def unit_aggregate?(nil), do: false

  def unit_aggregate?(caller) do
    caller = Access.current(caller)

    not is_nil(caller) and match?({:units, [_ | _]}, Access.read_population(caller)) and
      Access.allowed?(caller, :aggregate_read)
  end

  defp active_projects,
    do: Enum.filter(Ixway.Execution.deployment_projects(), &(&1.status == "active"))

  @doc "A unit-scoped reader who may also see people named."
  @spec unit_people?(caller :: struct() | nil) :: boolean()
  def unit_people?(caller), do: unit_aggregate?(caller) and Access.allowed?(caller, :people_read)

  @doc "Org-wide, and may see people, sessions and keys named (`people_read`)."
  @spec org_people?(caller :: struct() | nil) :: boolean()
  def org_people?(caller),
    do: Access.pass(fn -> org_aggregate?(caller) and Access.allowed?(caller, :people_read) end)

  @doc """
  Org-wide, and holds `content_read` on every active project: the same bar
  `Ixway.Query.Scope` applies before content fields may be selected, grouped
  or filtered.
  """
  @spec org_content?(caller :: struct() | nil) :: boolean()
  def org_content?(nil), do: false

  def org_content?(caller) do
    Access.pass(fn ->
      org_aggregate?(caller) and
        Enum.all?(active_projects(), &Access.allowed?(caller, :content_read, &1.id))
    end)
  end

  @doc """
  What an aggregate page may offer its reader as filter dimensions:
  `{people?, content?}`. People dimensions (`:user`, `:principal`) need
  `people_read`; work-context content (`:work_repository`) needs
  `content_read`. A unit-scoped reader (Overview only) is judged on the
  grants they hold, as for people.
  """
  @spec dimension_disclosure(caller :: term()) :: {boolean(), boolean()}
  def dimension_disclosure(nil), do: {false, false}

  def dimension_disclosure(caller) do
    Access.pass(fn ->
      # One pass over the active projects: `org_aggregate?/1`, `org_people?/1`
      # and `org_content?/1` each list them and ask per project, and this runs
      # on every `handle_params` of an aggregate page.
      projects = active_projects()
      org? = org_aggregate_now?(caller, projects)
      unit? = not org? and unit_aggregate?(caller)

      people? = (org? or unit?) and Access.allowed?(caller, :people_read)

      content? =
        (org? and Enum.all?(projects, &Access.allowed?(caller, :content_read, &1.id))) or
          (unit? and Access.allowed?(caller, :content_read))

      {people?, content?}
    end)
  end

  @doc "Org-wide gateway metadata: `operator_read` and named people, never content."
  @spec gateway_metadata?(caller :: struct() | nil) :: boolean()
  def gateway_metadata?(caller),
    do: org_people?(caller) and Access.allowed?(caller, :operator_read)

  @doc "Providers & Models, Routing and Optimization."
  @spec configure_gateway?(caller :: struct() | nil) :: boolean()
  def configure_gateway?(caller), do: holds?(caller, :configure_gateway)
  @doc "Pricing."
  @spec configure_pricing?(caller :: struct() | nil) :: boolean()
  def configure_pricing?(caller), do: holds?(caller, :configure_pricing)
  @doc "Access: accounts, roles and grants."
  @spec configure_access?(caller :: struct() | nil) :: boolean()
  def configure_access?(caller), do: access_management_read?(caller)

  @doc """
  Access › Credentials: the role issues keys (`credential_issue`) and
  administers a project's (`project_configure`). Members issue their own on
  Personal › Keys & connections. A lapsed sign-in keeps the tab readable, as Configure does.
  """
  @spec credential_admin?(caller :: struct() | nil) :: boolean()
  def credential_admin?(caller),
    do:
      role_holds?(caller, :credential_issue) and Access.projects(caller, :project_configure) != []

  @doc "Access › Secrets: the role holds `secret_manage`, as a security administrator does."
  @spec secret_manager?(caller :: struct() | nil) :: boolean()
  def secret_manager?(caller), do: role_holds?(caller, :secret_manage)

  @doc "Access › Security: the role holds `configure_signin` (owner, operator, security admin)."
  @spec signin_manager?(caller :: struct() | nil) :: boolean()
  def signin_manager?(caller), do: role_holds?(caller, :configure_signin)

  @doc "Whether the Access page opens: for accounts and grants, credentials, the vault or sign-in."
  @spec access_page?(caller :: struct() | nil) :: boolean()
  def access_page?(caller),
    do:
      access_management_read?(caller) or credential_admin?(caller) or secret_manager?(caller) or
        signin_manager?(caller)

  defp role_holds?(caller, action) do
    case Access.current(caller) do
      %Ixway.Accounts.Scope{} = fresh -> Access.permitted_for?(fresh, action, nil)
      _no_account -> false
    end
  end

  @doc "The slugs of the Configure areas (`IxwayWeb.Configure`) the reader may open."
  @spec configure_areas(caller :: struct() | nil) :: [String.t()]
  def configure_areas(caller) do
    case Access.current(caller) do
      %{actor_type: :human} = fresh ->
        open =
          for {slug, action} <- @area_action, Access.permitted_for?(fresh, action, nil), do: slug

        open = with_setup(open)
        if access_page?(fresh), do: ["access" | open], else: open

      %{actor_type: :system} ->
        ["access" | with_setup(Map.keys(@area_action))]

      _ ->
        []
    end
  end

  # Setup is Configure's landing page (ADR-0248 decision 7): whoever may open
  # a settings area may open it. A reader of Access alone (a project admin)
  # lands on Access, and `SettingsLive`, which reads deployment-wide state on
  # mount, stays closed to them.
  defp with_setup([]), do: []
  defp with_setup(areas), do: ["setup" | areas]

  @doc "Whether the reader may open the Configure area at `slug`."
  @spec configure_area?(slug :: String.t(), caller :: struct() | nil) :: boolean()
  def configure_area?(slug, caller), do: slug in configure_areas(caller)

  @doc "Whether any Configure area is open to the reader."
  @spec configure_any?(caller :: struct() | nil) :: boolean()
  def configure_any?(caller), do: configure_areas(caller) != []

  # The areas `SettingsLive` renders: every one but Access.
  defp settings_area_open?(caller), do: configure_areas(caller) -- ["access"] != []

  @aggregate_nav ~w(overview spend composition skills mcp network aibom cache waste reconcile savings)a
  @people_nav ~w(workforce sessions insights outputs efficiency debt library)a
  @gateway_nav ~w(traffic requests queue backends performance)a

  @doc """
  What the navigation may offer this reader, resolved once per render. Pass it
  to `nav_entry?/2` for each entry. It decides discoverability only; every page
  still admits itself on mount and on every event.
  """
  @spec nav_admission(caller :: struct() | nil) :: map()
  def nav_admission(caller), do: Access.pass(fn -> read_nav_admission(caller) end)

  defp read_nav_admission(caller) do
    aggregate = org_aggregate?(caller)
    full = full_dashboard?(caller)
    people = aggregate and Access.allowed?(caller, :people_read)

    %{
      signed_in: match?(%{user: %{}}, caller) or not is_nil(Access.current(caller)),
      aggregate: aggregate,
      people: people,
      unit_aggregate: unit_aggregate?(caller),
      unit_people: unit_people?(caller),
      gateway: people and Access.allowed?(caller, :operator_read),
      full: full,
      applications: full or Ixway.MyUsage.has_applications?(caller),
      workload: aggregate or project_workload?(caller),
      areas: nav_areas(configure_areas(caller))
    }
  end

  @doc "Resolves the saved home section against the spaces available now."
  @spec home_space(saved :: String.t() | nil, admission :: map()) :: :org | :me | :gateway
  def home_space("org", admission), do: if(nav_entry?(admission, :overview), do: :org, else: :me)

  def home_space("gateway", admission),
    do: if(nav_entry?(admission, :gateway_overview), do: :gateway, else: :me)

  def home_space(_, _), do: :me

  @doc "The currently available destination for the signed-in account’s logo and root."
  @spec home_path(caller :: Ixway.Accounts.Scope.t()) :: String.t()
  def home_path(%{user: %{home_space: "me"}}), do: "/me"

  def home_path(scope) do
    case home_space(scope.user.home_space, nav_admission(scope)) do
      :org -> "/organization"
      :gateway -> "/gateway"
      :me -> "/me"
    end
  end

  defp project_workload?(caller),
    do:
      not match?({:units, _}, Access.read_population(caller)) and
        Access.aggregate_projects(caller) != []

  @doc "Whether the Organization overview may show aggregate reports to this reader."
  @spec organization_report?(caller :: struct() | nil) :: boolean()
  def organization_report?(caller), do: org_aggregate?(caller) or unit_aggregate?(caller)

  # MCP Changes is offered beside Setup: whoever may open Setup holds a
  # Configure action, which every plan operation needs. It is not a settings
  # area, so `configure_areas/1` does not list it; anyone else who holds a
  # plan reaches it by its link.
  defp nav_areas(areas),
    do: if("setup" in areas, do: List.insert_at(areas, 1, "mcp-changes"), else: areas)

  # Navigation admission is display-only. Reuse it for one authority-check
  # interval while refreshing the shell. Mounts and events check separately.
  @nav_cache {__MODULE__, :nav_admission}
  @nav_cache_ms 15_000
  @nav_cacheable {__MODULE__, :nav_cacheable}

  @doc "`nav_admission/1`, held for the calling process for up to one authority-check interval."
  @spec nav_admission_cached(caller :: term()) :: map()
  def nav_admission_cached(caller) do
    if Process.get(@nav_cacheable, false),
      do: held_nav_admission(caller),
      else: nav_admission(caller)
  end

  # Only a connected LiveView marks itself cacheable (in `attach/2`); a dead
  # render runs in the request's process and reads fresh every time.
  defp held_nav_admission(caller) do
    key = nav_cache_key(caller)
    now = System.monotonic_time(:millisecond)

    case Process.get(@nav_cache) do
      {^key, at, admission} when now - at < @nav_cache_ms ->
        admission

      _stale_or_absent ->
        admission = nav_admission(caller)
        Process.put(@nav_cache, {key, now, admission})
        admission
    end
  end

  defp nav_cache_key(%{user: %{id: id}} = scope),
    do: {id, Map.get(scope, :access_version), Map.get(scope, :auth_session_id)}

  defp nav_cache_key(other), do: other

  @doc "Whether the navigation entry `id` is offered under `admission` (see `nav_admission/1`)."
  @spec nav_entry?(admission :: map(), id :: atom()) :: boolean()
  def nav_entry?(adm, :overview),
    do: adm.aggregate or adm.unit_aggregate or adm.workload or adm.applications

  def nav_entry?(adm, :workforce), do: adm.people or adm.unit_people
  def nav_entry?(adm, id) when id in @aggregate_nav, do: adm.aggregate
  def nav_entry?(adm, id) when id in @people_nav, do: adm.people
  def nav_entry?(adm, id) when id in @gateway_nav, do: adm.gateway

  def nav_entry?(adm, :settings), do: adm.areas != []

  def nav_entry?(adm, :routing),
    do: adm.aggregate or "pricing" in adm.areas or "routing" in adm.areas

  def nav_entry?(adm, :gateway_overview), do: nav_entry?(adm, :routing) or "routing" in adm.areas
  def nav_entry?(adm, :workload), do: adm.workload
  def nav_entry?(adm, :workspace), do: adm.signed_in
  def nav_entry?(adm, :applications), do: adm.applications

  def nav_entry?(adm, id) do
    cond do
      String.starts_with?(Atom.to_string(id), "my_") -> adm.signed_in
      area = IxwayWeb.Configure.area_by_id(id) -> area.slug in adm.areas
      true -> false
    end
  end

  # Holding is not assurance: navigation stays discoverable when a permitted
  # reader must refresh authentication, and every command re-checks assurance.
  defp holds?(nil, _action), do: false

  defp holds?(caller, action) do
    case Access.current(caller) do
      %{actor_type: :human} = fresh -> Access.permitted_for?(fresh, action, nil)
      %{actor_type: :system} -> true
      _ -> false
    end
  end

  @doc "Default post-login destination, with role-specific homes for finance and security."
  @spec landing_path(caller :: struct() | nil) :: String.t()
  def landing_path(caller) do
    case Access.current(caller) do
      %{role: "finance"} = fresh ->
        if org_aggregate?(fresh), do: "/spend", else: "/me"

      %{role: "security_admin"} = fresh ->
        if configure_access?(fresh), do: "/configure/access", else: "/me"

      _ ->
        "/me"
    end
  end

  @doc "Checks the page’s admission requirements against the current caller."
  @spec allowed?(view :: module(), caller :: struct() | nil) :: boolean()
  def allowed?(view, caller) when view in @personal, do: not is_nil(Access.current(caller))

  def allowed?(view, caller) when view in @administration,
    do: access_page?(caller)

  def allowed?(view, caller) when view in @scoped,
    do: not is_nil(Access.current(caller))

  def allowed?(view, caller) when view in @self_checked,
    do: match?(%{actor_type: :human}, Access.current(caller))

  def allowed?(IxwayWeb.APIReferenceLive, caller), do: not is_nil(Access.current(caller))
  def allowed?(IxwayWeb.ApplicationLive.Index, caller), do: not is_nil(Access.current(caller))
  def allowed?(IxwayWeb.DocsLive, caller), do: not is_nil(Access.current(caller))
  def allowed?(IxwayWeb.CloudAgentLive, caller), do: Ixway.CloudAgents.available?(caller)

  def allowed?(IxwayWeb.OverviewLive, caller),
    do:
      organization_report?(caller) or project_workload?(caller) or
        Ixway.MyUsage.has_applications?(caller)

  def allowed?(IxwayWeb.WorkforceLive, caller),
    do: org_people?(caller) or unit_people?(caller)

  def allowed?(view, caller) when view in @aggregate, do: org_aggregate?(caller)
  def allowed?(view, caller) when view in @people, do: org_people?(caller)
  def allowed?(view, caller) when view in @gateway, do: gateway_metadata?(caller)

  def allowed?(IxwayWeb.RoutingLive, caller),
    do: routing_prices?(caller) or configure_gateway?(caller)

  def allowed?(IxwayWeb.TrafficLive, caller),
    do: routing_prices?(caller) or configure_gateway?(caller)

  def allowed?(IxwayWeb.SettingsLive, caller), do: settings_area_open?(caller)

  # Ask's drawer: every page for an org-wide reader, and the Configure areas
  # a Configure-only reader may open (the drawer decides per page).
  def allowed?(IxwayWeb.AskDrawerLive, caller),
    do: full_dashboard?(caller) or configure_any?(caller)

  def allowed?(IxwayWeb.HarnessLive, caller),
    do: full_dashboard?(caller) && Access.authorize(caller, :credential_issue) == :ok

  def allowed?(_view, caller), do: full_dashboard?(caller)

  @doc """
  Whether `caller` may open the detail page for `ref` (see `Ixway.MyUsage.ref`),
  and whether it may show content there. An org-wide reader is admitted to any
  row with content, exactly as before; everyone else by custody, or a leader by
  reach (`Ixway.MyUsage.admit/2`). `:error`
  is the answer for a row that is missing and for one that is not theirs.
  """
  @spec admit_detail(caller :: struct() | nil, ref :: Ixway.MyUsage.ref()) ::
          {:ok, %{content?: boolean()}} | :error
  def admit_detail(caller, ref) do
    if full_dashboard?(caller),
      do: {:ok, %{content?: true}},
      else: Ixway.MyUsage.admit(caller, ref)
  end

  @doc """
  Which of a list's request, session and output `refs` `admit_detail/2` would
  open for `caller`: `:all` for an org-wide reader, otherwise the custody and
  reach set (`Ixway.MyUsage.admitted/2`). A list links only these, so a reader is never
  offered a detail page that then refuses them (`IxwayWeb.Drill`'s `:admitted`).
  """
  @spec admitted_details(
          caller :: struct() | nil,
          refs :: [{:request | :session | :output, term()}]
        ) :: :all | MapSet.t()
  def admitted_details(caller, refs) do
    if full_dashboard?(caller),
      do: :all,
      else: Ixway.MyUsage.admitted(caller, refs)
  end

  @doc """
  What a page's links may lead to for `caller`: the navigation's admission
  (`nav_admission_cached/1`), resolved once where the page mounts and handed
  to `IxwayWeb.Drill` as `reader:` or asked directly through `opens?/2`. Like
  the navigation, it decides only what is offered. Every page still admits
  itself on mount and on every event.
  """
  @spec link_admission(caller :: term()) :: map()
  def link_admission(caller), do: nav_admission_cached(caller)

  @doc """
  Whether the page at `path` opens for a reader with `admission`
  (`link_admission/1`): the answer `allowed?/2` gives on that page, read from
  the admission rather than the database, so a page can ask it of every link
  it renders.

  A custody detail page (`@custody_details`) answers `true` here only for an
  org-wide reader. For anyone else it is admitted row by row: a list passes
  `admitted_details/2` to `IxwayWeb.Drill`. A path that is not a live page
  (an export, a redirect) carries its own check and is not judged here.
  """
  @spec opens?(admission :: map(), path :: String.t()) :: boolean()
  def opens?(admission, path) when is_binary(path) do
    case live_route(path) do
      {view, params} -> page_opens?(admission, view, params)
      nil -> true
    end
  end

  defp live_route(path) do
    route_path = URI.parse(path).path || "/"

    case Phoenix.Router.route_info(IxwayWeb.Router, "GET", route_path, nil) do
      %{phoenix_live_view: {view, _action, _opts, _live_session}, path_params: params} ->
        {view, params}

      _not_live ->
        nil
    end
  end

  defp page_opens?(adm, view, _params) when view in @custody_details, do: adm.full

  defp page_opens?(adm, IxwayWeb.SettingsLive, %{"area" => slug}),
    do: slug in adm.areas

  defp page_opens?(adm, view, _params), do: admission_allows?(adm, view)

  # `allowed?/2`, clause for clause, answered from `nav_admission/1`. A page
  # this does not name is held to the same default as `allowed?/2`: the
  # org-wide reader. `IxwayWeb.AccessPolicyLinkTest` holds the two in step.
  defp admission_allows?(adm, view) when view in @personal, do: adm.signed_in
  defp admission_allows?(adm, view) when view in @administration, do: "access" in adm.areas
  defp admission_allows?(adm, view) when view in @scoped, do: adm.signed_in
  defp admission_allows?(adm, view) when view in @self_checked, do: adm.signed_in

  defp admission_allows?(adm, view)
       when view in [IxwayWeb.APIReferenceLive, IxwayWeb.ApplicationLive.Index, IxwayWeb.DocsLive],
       do: adm.signed_in

  defp admission_allows?(_adm, IxwayWeb.CloudAgentLive), do: false
  defp admission_allows?(adm, IxwayWeb.OverviewLive), do: nav_entry?(adm, :overview)
  defp admission_allows?(adm, IxwayWeb.WorkforceLive), do: adm.people or adm.unit_people
  defp admission_allows?(adm, view) when view in @aggregate, do: adm.aggregate
  defp admission_allows?(adm, view) when view in @people, do: adm.people
  defp admission_allows?(adm, view) when view in @gateway, do: adm.gateway

  defp admission_allows?(adm, view) when view in [IxwayWeb.RoutingLive, IxwayWeb.TrafficLive],
    do: nav_entry?(adm, :routing)

  defp admission_allows?(adm, IxwayWeb.SettingsLive), do: adm.areas -- ["access"] != []
  # Connect a harness: offered as its navigation offers it (`discoverable?/2`).
  defp admission_allows?(adm, IxwayWeb.HarnessLive), do: adm.full
  defp admission_allows?(adm, _view), do: adm.full

  # The row a custody detail page was mounted on is re-admitted here, so a
  # revoked grant or a withdrawn content disclosure closes the page.
  defp custody_current?(%{view: view} = socket, caller) when view in @custody_details do
    case socket.assigns[:custody] do
      nil ->
        full_dashboard?(caller)

      ref ->
        case admit_detail(caller, ref) do
          {:ok, %{content?: content?}} -> content? or socket.assigns[:content_disclosed?] != true
          :error -> false
        end
    end
  end

  # Once shown, request-level decisions continue to require gateway metadata access,
  # even if this account can still open the pricing section on the same page.
  defp custody_current?(%{view: IxwayWeb.RoutingLive, assigns: %{decisions?: true}}, caller),
    do: gateway_metadata?(caller)

  defp custody_current?(%{view: IxwayWeb.RoutingLive, assigns: %{inspector: _}}, caller),
    do: routing_prices?(caller)

  defp custody_current?(
         %{view: IxwayWeb.ApplicationLive.Index, assigns: %{mine?: false}},
         caller
       ),
       do: full_dashboard?(caller)

  defp custody_current?(
         %{view: IxwayWeb.TrafficLive, assigns: %{traffic_visible?: true}},
         caller
       ),
       do: gateway_metadata?(caller)

  defp custody_current?(%{view: IxwayWeb.OverviewLive, assigns: %{report?: true}}, caller),
    do: organization_report?(caller)

  defp custody_current?(_socket, _caller), do: true

  @doc """
  Whether the page may mount at all. This is `allowed?/2`, and for the custody
  detail pages also any signed-in human, who is then admitted (or sent away
  exactly as for a missing row) by `admit_detail/2` on the row. It widens no
  page-level predicate: `allowed?/2` and the navigation stay as they were.
  """
  @spec mountable?(view :: module(), caller :: struct() | nil) :: boolean()
  # One authority pass: the page's predicates share one read of the account.
  def mountable?(view, caller), do: Access.pass(fn -> view_mountable?(view, caller) end)

  defp view_mountable?(view, caller) when view in @custody_details,
    do: allowed?(view, caller) or match?(%{actor_type: :human}, Access.current(caller))

  defp view_mountable?(view, caller), do: allowed?(view, caller)

  @doc """
  Where a custody detail page sends a reader whose row is missing or not theirs,
  and the flash it shows. An org-wide reader keeps the page's own `fallback`;
  anyone else gets the ordinary denial, identical for a miss and a refusal.
  """
  @spec detail_refusal(
          view :: module(),
          caller :: struct() | nil,
          fallback :: {path :: String.t(), message :: String.t()}
        ) :: {String.t(), String.t()}
  def detail_refusal(view, caller, fallback) do
    if full_dashboard?(caller), do: fallback, else: denial_response(view, caller)
  end

  @doc "Navigation remains discoverable when a permitted operator must refresh authentication."
  @spec discoverable?(view :: module(), caller :: struct() | nil) :: boolean()
  def discoverable?(IxwayWeb.SettingsLive, caller), do: settings_area_open?(caller)
  def discoverable?(IxwayWeb.HarnessLive, caller), do: full_dashboard?(caller)

  def discoverable?(view, caller), do: allowed?(view, caller)

  @doc "Explain expired privileged assurance separately from withdrawn read permissions."
  @spec denial_response(view :: module(), caller :: struct() | nil) :: {String.t(), String.t()}
  def denial_response(view, caller) do
    if view == IxwayWeb.HarnessLive and
         discoverable?(view, caller) and not allowed?(view, caller) do
      {authentication_path(caller, "/me/keys/connect"), "This page needs recent authentication."}
    else
      {if(Access.current(caller), do: landing_path(caller), else: "/users/log-in"),
       "This page is outside your permissions."}
    end
  end

  @doc """
  Current authentication destination for privileged actions.

  External accounts verify with the identity provider. Local accounts refresh their password,
  with a second factor when enrolled. Both keep the validated return destination.
  """
  @spec authentication_path(caller :: struct() | nil, destination :: String.t() | nil) ::
          String.t()
  def authentication_path(caller, destination \\ nil)

  def authentication_path(%{user: %{identity_source: "external"}}, destination) do
    case UserAuth.safe_return_to(destination) do
      nil -> "/auth/oidc_step_up"
      path -> "/auth/oidc_step_up?" <> URI.encode_query(%{return_to: path})
    end
  end

  def authentication_path(_caller, destination), do: UserAuth.login_path(destination)

  @doc "Current access-management roles may inspect their scope before authenticating for a change."
  @spec access_management_read?(caller :: struct() | nil) :: boolean()
  def access_management_read?(caller),
    do:
      Access.delegation_allowed?(caller, nil) or
        Enum.any?(
          Access.projects(caller, :access_manage),
          &Access.delegation_allowed?(caller, &1)
        )

  @doc "Install current-authority checks before events, navigation and result delivery."
  @spec attach(socket :: Socket.t(), session :: map(), static_deadlines :: map() | nil) ::
          Socket.t()
  def attach(socket, session, static_deadlines \\ nil)

  def attach(
        %{assigns: %{current_scope: %{authenticated_at: %DateTime{}}}} = socket,
        %{"user_token" => token},
        static_deadlines
      )
      when is_binary(token) do
    socket =
      socket
      |> Phoenix.Component.assign(:authorization_session, token)
      |> Phoenix.Component.assign(
        :authorization_read_scope,
        Scope.for_caller(socket.assigns.current_scope)
      )

    if Phoenix.LiveView.connected?(socket) do
      Phoenix.PubSub.subscribe(Ixway.PubSub, Access.topic())
      Phoenix.PubSub.subscribe(Ixway.PubSub, "ixway:projects")

      if socket.view not in @configuration,
        do: Phoenix.PubSub.subscribe(Ixway.PubSub, ReadPolicy.topic())

      Process.send_after(self(), :authorization_refresh, 15_000)

      # Warm the navigation's admission before `handle_params` can start a
      # read: the first render then reads no row of its own.
      Process.put(@nav_cacheable, true)
      _ = nav_admission_cached(socket.assigns.current_scope)
    end

    socket =
      if root?(socket),
        do:
          Phoenix.LiveView.attach_hook(socket, :access_params, :handle_params, fn params,
                                                                                  uri,
                                                                                  socket ->
            check_params(params, uri, socket, static_deadlines)
          end),
        else: socket

    socket
    |> Phoenix.LiveView.attach_hook(:access_event, :handle_event, &handle_event/3)
    |> Phoenix.LiveView.attach_hook(:access_async, :handle_async, fn _, _, socket ->
      check(socket)
    end)
    |> Phoenix.LiveView.attach_hook(:access_info, :handle_info, fn
      {:timeout, ref, :browser_session_deadline}, socket ->
        case BrowserSession.take_timer(socket, ref) do
          {:ok, socket} -> halt_checked(socket)
          :stale -> {:halt, socket}
        end

      {:component_command_refused, action}, socket ->
        component_refused(socket, action)

      :authorization_refresh, socket ->
        Process.send_after(self(), :authorization_refresh, 15_000)

        case check(socket) do
          {:cont, socket} -> {:halt, socket}
          denied -> denied
        end

      {:access_changed, _, _}, socket ->
        halt_checked(socket)

      {:project_changed, _}, socket ->
        halt_checked(socket)

      # The pages that render setting rows re-read them; Access › Security is one.
      {SettingsCache, _origin, {:changed, _key}}, socket ->
        if socket.view in [IxwayWeb.SettingsLive, IxwayWeb.AccessLive],
          do: check(socket),
          else: halt_checked(socket)

      _, socket ->
        check(socket)
    end)
  end

  # A nested LiveView may connect after the root's HTTP render has gone stale.
  # Render it empty and keep it inert. The dashboard root owns expiry navigation.
  def attach(%{view: view} = socket, _session, _static_deadlines) when view in @nested do
    socket
    |> clear_nested()
    |> Phoenix.LiveView.attach_hook(:access_event, :handle_event, fn _, _, socket ->
      {:halt, socket}
    end)
    |> Phoenix.LiveView.attach_hook(:access_info, :handle_info, fn _, socket ->
      {:halt, socket}
    end)
    |> Phoenix.LiveView.attach_hook(:access_async, :handle_async, fn _, _, socket ->
      {:halt, socket}
    end)
  end

  def attach(socket, _session, _static_deadlines),
    do: Phoenix.LiveView.redirect(socket, to: "/users/log-in")

  defp root?(socket), do: socket.view not in @nested and is_nil(socket.parent_pid)

  defp handle_event("browser_activity", payload, socket) do
    if payload == %{} and root?(socket) and Phoenix.LiveView.connected?(socket) do
      socket
      |> check(Accounts.record_browser_activity(socket.assigns.authorization_session))
      |> halted()
    else
      {:halt, socket}
    end
  end

  defp handle_event(event, _params, socket), do: check_event(event, socket)

  defp halted({_status, socket}), do: {:halt, socket}

  defp component_refused(socket, action) do
    case check(socket) do
      {:cont, socket} -> {:halt, command_refused(socket, action)}
      denied -> denied
    end
  end

  # The Configure area a settings page was asked for. The router hands every
  # area but Access to `SettingsLive`, so its area is admitted here, on mount,
  # on every patch and on every later check.
  defp area(IxwayWeb.SettingsLive, %{"area" => slug}) when is_binary(slug), do: slug
  defp area(_view, _params), do: nil

  defp check_params(params, uri, socket, static_deadlines) do
    path = URI.parse(uri)
    destination = path.path <> if(path.query, do: "?" <> path.query, else: "")
    section = if path.query, do: URI.decode_query(path.query)["section"]
    section_path = if section, do: path.path <> "?section=" <> section

    browser_destination = BrowserSession.path(destination)

    destination =
      UserAuth.safe_return_to(destination) || UserAuth.safe_return_to(section_path) ||
        UserAuth.safe_return_to(path.path)

    socket =
      socket
      |> Phoenix.Component.assign(:reauthentication_return_to, destination)
      |> Phoenix.Component.assign(:browser_session_return_to, browser_destination)
      |> Phoenix.Component.assign(:authorization_area, area(socket.view, params))

    if static_deadlines do
      check_scope(socket, socket.assigns.current_scope, static_deadlines)
    else
      check(socket)
    end
  end

  defp halt_checked(socket) do
    case check(socket) do
      {:cont, socket} -> {:halt, socket}
      denied -> denied
    end
  end

  @read_events ~w(filter clear share sort paginate page_size refresh composition_bucket zoom fit tool_detail toggle_product group pause display select page composition_group inspect_request toggle_disclosure density clock timezone focus_turn toggle_panel toggle scope kind inspect draft validate upload download filter_keys minted_view dismiss_token codex_dismiss_minted codex_models_all codex_models_none clear_codex_login cancel_codex_login use_client_login)
  @doc "Read interactions keep disclosure checks; commands require current authentication assurance."
  @spec event_allowed?(view :: module(), event :: String.t(), caller :: struct() | nil) ::
          boolean()
  def event_allowed?(view, "jumon:" <> _event, caller), do: mountable?(view, caller)

  def event_allowed?(view, "tayori:" <> event, caller)
      when event in ~w(open close more back filter show),
      do: mountable?(view, caller)

  def event_allowed?(IxwayWeb.RoutingLive, event, caller)
      when event in ~w(filter clear toggle select paginate page_size),
      do: gateway_metadata?(caller)

  def event_allowed?(IxwayWeb.RoutingLive, "inspect", caller), do: routing_prices?(caller)

  def event_allowed?(IxwayWeb.ReconcileLive, "download", caller),
    do: allowed?(IxwayWeb.ReconcileLive, caller) and Access.allowed?(caller, :export_aggregate)

  def event_allowed?(IxwayWeb.SessionLive.Show, event, caller)
      when event in ~w(window check_ins include_unplaced),
      do: mountable?(IxwayWeb.SessionLive.Show, caller)

  def event_allowed?(IxwayWeb.SettingsLive, "validate_codex", caller),
    do: allowed?(IxwayWeb.SettingsLive, caller)

  # A settings save is checked per key by `Settings.put_checked/5`, so the page
  # admits it to whoever holds any Configure action. Pricing rows and secrets
  # have no per-key check behind them, so they name their own capability.
  @settings_key_events ~w(restore_setting)
  # The review bar (ADR-0248 decision 2). Staging changes nothing stored, and
  # Save checks assurance itself so a lapse opens verification in the review
  # dialog rather than a refusal (ADR-0251 decision 4); every write it makes is
  # still checked per key by `Settings.put_checked/5`, assurance included.
  @settings_review_events ~w(stage_setting stage_reset unstage_setting discard_draft open_review close_review save_draft verify_review)
  def event_allowed?(IxwayWeb.SettingsLive, event, caller) when event in @settings_review_events,
    do: allowed?(IxwayWeb.SettingsLive, caller)

  def event_allowed?(IxwayWeb.SettingsLive, event, caller) when event in @settings_key_events,
    do:
      allowed?(IxwayWeb.SettingsLive, caller) and
        Enum.any?(Access.configure_actions(), &(Access.authorize(caller, &1) == :ok))

  # Settings › Model Pricing's events only read or stage into the review,
  # so they are admitted like the review bar's; each staged change re-checks
  # `configure_pricing` when it is saved (`IxwayWeb.Configure.PricingChange`).
  def event_allowed?(IxwayWeb.SettingsLive, event, caller)
      when event in ~w(preview_pricing stage_refresh draft_override stage_override draft_feed
                       stage_feed unstage_feed edit_feed tariff_change tariff_edit tariff_mode
                       tariff_import pricing_add pricing_cancel override_edit stage_tariff delete_tariff
                       stage_baseline),
      do: allowed?(IxwayWeb.SettingsLive, caller)

  # Gateway › Routing's replay and the Routing policy tab's find, key
  # filter and paging only read what the page already loaded (ADR-0249
  # decisions 5 and 6), so they are admitted like the review bar's; so is
  # the profile flow's Reset layout, which only forgets where this reader
  # moved its nodes (`IxwayWeb.Configure.RoutingFlowLayout`).
  def event_allowed?(IxwayWeb.SettingsLive, event, caller)
      when event in ~w(replay_threshold replay_try policy_find policy_keys_filter
                       policy_keys_paginate policy_keys_page_size policy_show
                       profile_layout_reset),
      do: allowed?(IxwayWeb.SettingsLive, caller)

  # Workflow actions on the reader's own work, which organization rule O1
  # exempts from Configure: saving a view changes nothing about the system,
  # so it needs the page, not `operator_manage`. The write's own authority —
  # only the author's view — is `Ixway.SavedViews`'s check (ADR-0217).
  @workflow_events ~w(dismiss_notification sidebar_mode home_space saved_view:new saved_view:close saved_view:save saved_view:update saved_view:revert saved_view:rename_open saved_view:rename saved_view:delete)
  def event_allowed?(view, event, caller) when event in @workflow_events,
    do: mountable?(view, caller)

  # Removing one's own contributed authority needs no operator capability.
  def event_allowed?(IxwayWeb.ApiKeysLive, "withdraw_subscription", caller),
    do: match?(%{actor_type: :human}, Access.current(caller))

  # Approve, reject, rebuild and credential save check the holder and fresh
  # assurance in their contexts; a lapsed sign-in is shown in the page.
  def event_allowed?(view, _event, caller) when view in @self_checked,
    do: mountable?(view, caller)

  def event_allowed?(view, event, caller) do
    # Routing drafts check the area here. Saving checks both authority and assurance.
    if view == IxwayWeb.SettingsLive and Interactions.routing_draft?(event) do
      configure_area?("routing", caller)
    else
      command_allowed?(view, event, caller)
    end
  end

  defp command_allowed?(view, event, caller) do
    mountable?(view, caller) and
      (queue_workflow?(view, event) or event in @read_events or read_interaction?(view, event) or
         Access.authorize(caller, event_action(view, event)) == :ok)
  end

  defp queue_workflow?(view, event),
    do:
      view in [IxwayWeb.QueueLive, IxwayWeb.Me.JobsLive, IxwayWeb.ProjectJobsLive] and
        event in ~w(pause_batch resume_batch run_now cancel_batch)

  @doc "The capability required for a command on this view."
  @spec event_action(view :: module(), event :: String.t()) :: atom()
  defdelegate event_action(view, event), to: Interactions

  @doc "Whether this view and event pair only changes presentation or issues scoped reads."
  @spec read_interaction?(view :: module(), event :: String.t()) :: boolean()
  defdelegate read_interaction?(view, event), to: Interactions

  @doc "Whether the event edits a local review draft whose save is checked separately."
  @spec staging_interaction?(view :: module(), event :: String.t()) :: boolean()
  defdelegate staging_interaction?(view, event), to: Interactions

  # A display interaction re-checks authority but takes neither the
  # organization-wide authority lock nor an audit row: the lock would queue
  # every viewer's clicks behind each other and behind administration, and
  # ADR-0149 asks for it on sensitive commands only (ADR-0247). Commands keep both.
  @doc "Rechecks page authority and runs the callback with the locking and audit rules for this event."
  @spec event(
          view :: module(),
          event :: String.t(),
          params :: map(),
          socket :: Socket.t(),
          callback :: (map(), Socket.t() -> event_result())
        ) :: event_result()
  def event(view, event, params, socket, callback) do
    if read_interaction?(view, event) or staging_interaction?(view, event),
      do: read_event(view, event, params, socket, callback),
      else: checked_event(view, event, params, socket, callback)
  end

  defp read_event(view, event, params, socket, callback) do
    case check(socket) do
      {:cont, current_socket} ->
        if event_allowed?(view, event, current_socket.assigns.current_scope),
          do: callback.(params, current_socket),
          else: {:noreply, command_refused(current_socket, event_action(view, event))}

      {:halt, current_socket} ->
        {:noreply, current_socket}
    end
  end

  defp checked_event(view, event, params, socket, callback) do
    IxwayWeb.CheckedCommand.run_policy(
      socket.assigns.current_scope,
      &event_allowed?(view, event, &1),
      fn -> callback.(params, socket) end,
      fn ->
        {:noreply, command_refused(socket, event_action(view, event))}
      end,
      %{
        action: audit_action(event),
        resource: audit_resource(view, socket),
        reason: audit_intent(event)
      }
    )
  end

  defp audit_action(event) when event in ~w(save_draft verify_review), do: :configuration_save
  defp audit_action(event) when event in ~w(update_email update_password), do: :account_update

  defp audit_action(event) when event in ~w(invite revoke suspend close apply_preset save_user),
    do: :access_command

  defp audit_action(_event), do: :browser_command

  defp audit_resource(IxwayWeb.SettingsLive, socket), do: "configure/" <> socket.assigns.area
  defp audit_resource(IxwayWeb.AccessLive, _socket), do: "configure/access"
  defp audit_resource(view, _socket), do: Phoenix.Naming.resource_name(view, "Live")

  # Only trusted labels, never arbitrary client event names or parameters.
  defp audit_intent(event) do
    Map.get(
      %{
        "save_draft" => "save reviewed changes",
        "verify_review" => "verify reviewed changes",
        "stage_setting" => "stage setting",
        "stage_reset" => "stage reset",
        "open_review" => "open review",
        "close_review" => "close review",
        "discard_draft" => "discard draft",
        "usage_preference" => "change usage preference"
      },
      event,
      "checked interaction"
    )
  end

  defp check_event(event, socket) do
    case check(socket) do
      {:cont, socket} ->
        if socket.view in (@scoped ++
                             @personal ++
                             @administration ++
                             [
                               IxwayWeb.APIReferenceLive,
                               IxwayWeb.DocsLive,
                               IxwayWeb.AskDrawerLive
                             ]) or
             event_allowed?(socket.view, event, socket.assigns.current_scope),
           do: {:cont, socket},
           else: reauthenticate(socket, event)

      denied ->
        denied
    end
  end

  defp reauthenticate(socket, event),
    do: {:halt, command_refused(socket, event_action(socket.view, event))}

  @doc "Surface a refused component or page command on the owning page, where flashes are rendered."
  @spec command_refused(socket :: Socket.t(), action :: atom()) :: Socket.t()
  def command_refused(socket, action) do
    caller = Access.current(socket.assigns.current_scope)

    if action in [:operator_manage | Access.configure_actions()] && caller &&
         MapSet.member?(caller.permissions, action) &&
         not Access.assured?(caller) do
      socket
      |> Phoenix.LiveView.clear_flash(:error)
      |> Phoenix.LiveView.put_flash(
        :reauthenticate,
        authentication_path(caller, socket.assigns[:reauthentication_return_to])
      )
    else
      Phoenix.LiveView.put_flash(
        socket,
        :error,
        "Your current permissions cannot perform this action."
      )
    end
  end

  defp check(socket),
    do: check(socket, Accounts.browser_session(socket.assigns.authorization_session))

  defp check(socket, {:ok, user, deadlines}),
    do: check_scope(socket, Access.scope(user), deadlines)

  defp check(socket, {:error, :expired}) do
    if root?(socket) do
      {path, message} = UserAuth.expired_live_session(socket)
      redirect_denied(socket, path, message)
    else
      {:halt, clear_nested(socket)}
    end
  end

  defp check(socket, {:error, :invalid}), do: access_denied(socket, nil, nil)

  defp check_scope(socket, caller, deadlines) do
    socket =
      socket
      |> refresh_drawer_policy()
      |> refresh_drawer_population(caller)

    area = socket.assigns[:authorization_area]

    admission = caller && admitted(socket, caller, area)

    if match?({:ok, _}, admission) do
      {:ok, read_scope} = admission

      socket =
        socket
        |> Phoenix.Component.assign(:current_scope, caller)
        |> Phoenix.Component.assign(:authorization_read_scope, read_scope)
        |> refresh_browser_deadline(deadlines)
        |> IxwayWeb.NavState.refresh()
        |> refresh_configuration_assurance(caller)
        |> IxwayWeb.NewsResolver.refresh()

      socket =
        if Map.has_key?(socket.assigns, :scope),
          do:
            Phoenix.Component.assign(socket, :scope, refresh_scope(socket.assigns.scope, caller)),
          else: socket

      {:cont, socket}
    else
      access_denied(socket, caller, area)
    end
  end

  defp refresh_browser_deadline(socket, deadlines) do
    if root?(socket), do: BrowserSession.refresh(socket, deadlines), else: socket
  end

  defp access_denied(%{view: view} = socket, _caller, _area) when view in @nested,
    do: {:halt, clear_nested(socket)}

  defp access_denied(socket, caller, area) do
    {path, message} = denial_response(socket.view, caller, area)

    message =
      if message == "This page needs recent authentication.",
        do: message,
        else: "Your access changed or this page is outside your permissions."

    redirect_denied(socket, path, message)
  end

  defp redirect_denied(socket, path, message) do
    {:halt,
     socket
     |> Phoenix.LiveView.push_event("access_revoked", %{})
     |> Phoenix.LiveView.put_flash(:error, message)
     |> Phoenix.LiveView.redirect(to: path)}
  end

  defp clear_nested(%{view: IxwayWeb.AskDrawerLive} = socket),
    do:
      Phoenix.Component.assign(socket,
        current_scope: nil,
        user: nil,
        open: false,
        opened: false,
        location: nil,
        context: nil
      )

  defp clear_nested(socket), do: Phoenix.Component.assign(socket, current_scope: nil, panels: [])

  # The scope held afterwards is the one the comparison used. Deriving it again
  # for the assign read the account a second time, and a change committed
  # between the two reads was held as current without ever being compared: a
  # withdrawal landing under a periodic check was then never seen by the next.
  #
  # The admission is one authority pass (`Ixway.Access.pass/1`): its checks
  # share one read of the account instead of each reading it again.
  defp admitted(socket, caller, area) do
    Access.pass(fn ->
      with true <- mountable?(socket.view, caller),
           true <- area_allowed?(socket.view, area, caller),
           true <- custody_current?(socket, caller),
           {true, read_scope} <- verify_scope(socket) do
        {:ok, read_scope}
      else
        _ -> :denied
      end
    end)
  end

  # An unknown slug is `SettingsLive`'s own redirect to open, not a denial.
  defp area_allowed?(IxwayWeb.SettingsLive, slug, caller) when is_binary(slug),
    do: is_nil(IxwayWeb.Configure.area(slug)) or configure_area?(slug, caller)

  defp area_allowed?(_view, _slug, _caller), do: true

  # A refused Configure area sends the reader to the first one they may open.
  defp denial_response(view, caller, area) do
    if view == IxwayWeb.SettingsLive and is_binary(area) and allowed?(view, caller),
      do: {"/configure", "This page is outside your permissions."},
      else: denial_response(view, caller)
  end

  # Track clock expiry so the periodic authority check also updates controls.
  # A one-time key or an uploaded credential is held only while the reader may
  # still send the command it came from: each names that command's capability
  # (`event_action/2`), not the operator union.
  @held_credentials [
    codex_import: "import_codex",
    codex_login: "start_codex_login",
    codex_minted: "stage_codex_key"
  ]
  defp refresh_configuration_assurance(%{view: IxwayWeb.SettingsLive} = socket, caller) do
    lapsed =
      for {assign, event} <- @held_credentials,
          not is_nil(socket.assigns[assign]),
          not Access.allowed?(caller, event_action(IxwayWeb.SettingsLive, event)),
          do: assign

    if :codex_login in lapsed do
      case socket.assigns[:codex_login] do
        %{pid: pid} -> CodexLogin.cancel(pid)
        _ -> :ok
      end
    end

    socket
    |> Phoenix.Component.assign(Map.new(lapsed, &{&1, nil}))
    |> Phoenix.Component.assign(
      :can_manage_configuration,
      IxwayWeb.Configure.manageable?(caller, socket.assigns.area)
    )
  end

  # Access › Credentials holds a minted token only while the reader may still
  # issue one.
  defp refresh_configuration_assurance(%{view: IxwayWeb.AccessLive} = socket, caller) do
    socket = IxwayWeb.AccessLive.refresh_write_access(socket, caller)

    if socket.assigns[:minted] && not Access.allowed?(caller, :credential_issue),
      do: Phoenix.Component.assign(socket, :minted, nil),
      else: socket
  end

  defp refresh_configuration_assurance(%{view: IxwayWeb.ApiKeysLive} = socket, caller) do
    socket = IxwayWeb.ApiKeysLive.refresh_access_controls(socket)

    case socket.assigns[:minted] do
      %{type: "platform"} ->
        if Access.allowed?(caller, :operator_manage),
          do: socket,
          else: Phoenix.Component.assign(socket, :minted, nil)

      %{project_id: project} ->
        if Access.allowed?(caller, :credential_issue, project),
          do: socket,
          else: Phoenix.Component.assign(socket, :minted, nil)

      _ ->
        socket
    end
  end

  defp refresh_configuration_assurance(%{view: IxwayWeb.WorkspaceLive} = socket, _caller),
    do: IxwayWeb.WorkspaceLive.refresh_access_controls(socket)

  defp refresh_configuration_assurance(%{view: view} = socket, caller)
       when view in [IxwayWeb.MCPChangesLive, IxwayWeb.MCPCredentialEntryLive],
       do: Phoenix.Component.assign(socket, :assured?, Access.assured?(caller))

  defp refresh_configuration_assurance(%{view: IxwayWeb.UserLive.Settings} = socket, caller),
    do:
      Phoenix.Component.assign(
        socket,
        :recent_authentication,
        Ixway.Accounts.recent_authentication?(caller.user)
      )

  defp refresh_configuration_assurance(socket, _caller), do: socket

  # Setup pages reload configuration rather than retaining analytical results.
  # Refresh only their global policy; the original account/project fingerprint
  # and the current view/event authority checks remain mandatory.
  # The MCP Changes and credential-entry pages hold no read-scoped results:
  # they show the person's own plans and entries, and every action re-checks
  # authority in `Ixway.Admin.Plans` / `Ixway.MCP.CredentialEntries`. An
  # applied plan routinely changes the person's own population (a created
  # project), so they take the fresh scope instead of sending the person
  # away, which would also lose a key shown once.
  defp verify_scope(%{view: view} = socket) when view in @self_checked do
    {_current?, fresh} = Scope.verify(socket.assigns.authorization_read_scope)
    {true, fresh}
  end

  defp verify_scope(%{view: view} = socket) when view in @configuration,
    do: Scope.verify(socket.assigns.authorization_read_scope, rebind_policy: true)

  defp verify_scope(socket), do: Scope.verify(socket.assigns.authorization_read_scope)

  # The sticky drawer shares its parent's navigation. Withdraw its whole panel
  # on policy change instead of redirecting a permitted configuration page.
  # Keep the old account/project fingerprint until check/1 validates it.
  defp refresh_drawer_policy(%{view: IxwayWeb.AskDrawerLive} = socket) do
    scope = socket.assigns.authorization_read_scope
    refreshed = Scope.bind_policy(scope)

    if scope.read_policy == refreshed.read_policy do
      socket
    else
      socket
      |> reset_drawer_panel()
      |> Phoenix.Component.assign(:authorization_read_scope, refreshed)
    end
  end

  defp refresh_drawer_policy(socket), do: socket

  # A checked project creation changes the population held by this sticky
  # child. Drop the old question before accepting that population, and only
  # when the actual browser session and every account/grant field still match.
  # Running questions retain their original scopes and delivery checks.
  defp refresh_drawer_population(%{view: IxwayWeb.AskDrawerLive} = socket, caller)
       when not is_nil(caller) do
    previous = socket.assigns.authorization_read_scope
    current = Scope.for_caller(caller)

    if previous.projects != current.projects and is_nil(previous.requested_projects) and
         same_drawer_authority?(previous.caller, caller) and
         (full_dashboard?(caller) or configure_any?(caller)) and
         Scope.current?(current) do
      socket
      |> reset_drawer_panel()
      |> Phoenix.Component.assign(
        current_scope: caller,
        user: caller.user,
        authorization_read_scope: current
      )
    else
      socket
    end
  end

  defp refresh_drawer_population(socket, _caller), do: socket

  defp reset_drawer_panel(socket) do
    # A fresh server identity prevents reuse even if the browser has not
    # acknowledged deletion of the previous component. Its DOM id stays fixed.
    Phoenix.Component.assign(socket,
      open: false,
      opened: false,
      location: nil,
      ask_panel_id: "ask-drawer-panel-#{Ecto.UUID.generate()}"
    )
  end

  defp same_drawer_authority?(
         %{actor_type: :human, user: previous} = old,
         %{
           actor_type: :human,
           user: current
         } = fresh
       )
       when not is_nil(previous) and not is_nil(current) do
    Map.take(old, @drawer_caller_fields) == Map.take(fresh, @drawer_caller_fields) and
      Map.take(previous, @drawer_user_fields) == Map.take(current, @drawer_user_fields) and
      Enum.sort_by(old.project_grants, & &1.id) ==
        Enum.sort_by(fresh.project_grants, & &1.id)
  end

  defp same_drawer_authority?(_old, _fresh), do: false

  defp refresh_scope(%Scope{requested_projects: projects}, caller) when is_list(projects),
    do: Scope.restrict(Scope.for_caller(caller), projects)

  defp refresh_scope(_scope, caller), do: Scope.for_caller(caller)
end
