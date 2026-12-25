defmodule IxwayWeb.SettingsLive do
  @moduledoc """
  Configure: the authenticated instance-admin control plane, at
  `/configure/<area>` for every area but Access (`IxwayWeb.AccessLive`).

  Application behavior resolves environment over the audited Postgres store
  over compiled configuration. Environment-owned values remain visibly locked;
  every other declared setting is editable here. Gateway topology validates as
  one atomic document before the in-memory registry hot-swaps, and provider secrets
  are encrypted at rest and never rendered back.

  ## One LiveView, an area module per page

  This LiveView owns the frame every area shares: the heading, the
  re-authentication notice, the tabs, search, and the data every page reads.
  What is inside the frame is the open area's module
  (`IxwayWeb.Configure.Area`), which also answers the commands its page
  sends. Keeping one LiveView keeps a patch between areas, a search hit in
  another area and an upload in progress inside one process.

  Keys and the credential vault are on Access (`IxwayWeb.AccessLive`, through
  `IxwayWeb.Configure.AccessCredentials`), which keeps the key list live. This
  page uses authorized key and secret lists in the Providers editors.
  """

  use IxwayWeb, :live_view

  alias Ixway.{Access, Admin, ManagedPolicy}
  alias Ixway.Codex.Accounts, as: CodexAccounts
  alias Ixway.Efficiency.Purge
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Observe.ShapeProjection

  alias Ixway.Operator.{
    GatewayConfig,
    Operations,
    Secrets,
    SecretsCache,
    Settings,
    SettingsCache
  }

  alias IxwayWeb.Configure

  alias IxwayWeb.Configure.{
    AccessCredentials,
    AIBOMDeclarationsEditor,
    ChangeLog,
    InstanceArea,
    IntelligenceArea,
    IntelligenceConnections,
    IntelligenceReadiness,
    OptimizationArea,
    OrganizationArea,
    PricingArea,
    ProvidersArea,
    Review,
    RoutingArea,
    RoutingFlowLayout,
    RoutingProfiles,
    Save,
    Search,
    SettingRow,
    SetupArea,
    TabNav
  }

  # The two views that predate the task sections: "All runtime settings" and
  # "People & teams". Their addresses still work, and open the section that
  # holds most of what each showed; a setting anchor carried with one is
  # resolved by `Search.locations/0`, which finds the section rendering it.
  @retired_sections %{"runtime" => "system", "people" => "access"}

  # Events that change nothing, so an area's reader may send them.
  @read_events ~w(validate_codex cancel_codex_login clear_codex_login codex_models_all codex_models_none platform_usage_refresh)

  # The module that renders each area's page (`IxwayWeb.Configure.Area`). Every
  # editor renders in exactly one area (O1); `IxwayWeb.Configure` says which
  # areas and tabs exist.
  @area_modules %{
    "data" => IxwayWeb.Configure.DataArea,
    "instance" => InstanceArea,
    "intelligence" => IntelligenceArea,
    "optimization" => OptimizationArea,
    "organization" => OrganizationArea,
    "pricing" => PricingArea,
    "providers" => ProvidersArea,
    "routing" => RoutingArea,
    "setup" => SetupArea
  }

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Ixway.PubSub, Keys.topic())
      Phoenix.PubSub.subscribe(Ixway.PubSub, SettingsCache.topic())
      Phoenix.PubSub.subscribe(Ixway.PubSub, SecretsCache.topic())
      Phoenix.PubSub.subscribe(Ixway.PubSub, Operations.topic())
      Phoenix.PubSub.subscribe(Ixway.PubSub, CodexAccounts.topic())
    end

    socket =
      socket
      |> Review.init()
      |> assign(:mail_probe, nil)
      |> assign(:webhook_probe, nil)
      |> assign_area("setup", nil)
      |> assign(:codex_form, to_form(ProvidersArea.codex_policy_defaults(), as: :codex))
      |> assign(:codex_import, nil)
      |> assign(:codex_reconnect, nil)
      |> assign(:codex_login, nil)
      |> assign(:codex_minted, nil)
      # The login file is a live credential, so it is read on arrival, kept in
      # process state, and never round-tripped through a rendered field. 64KB
      # is generous for a token file and small enough that a mistaken upload
      # is rejected by size rather than parsed.
      |> allow_upload(:codex_auth,
        accept: ~w(.json),
        max_entries: 1,
        max_file_size: 65_536,
        auto_upload: true,
        progress: &ProvidersArea.consume_codex_login/3
      )
      |> OrganizationArea.init()
      |> assign(:projection, nil)
      |> RoutingFlowLayout.init()

    {:ok, socket}
  end

  @impl true
  def handle_params(%{"area" => slug} = params, _uri, socket) do
    Access.pass(fn -> handle_area(slug, params, socket) end)
  end

  def handle_params(_params, _uri, socket),
    do: {:noreply, push_navigate(socket, to: "/configure")}

  defp handle_area(slug, params, socket) do
    scope = socket.assigns.current_scope

    case {Configure.area(slug), Configure.moved_page(slug, params)} do
      # An address minted before a page moved to Access opens it there.
      {%{view: :settings}, {area, tab}} ->
        {:noreply, push_navigate(socket, to: Configure.tab_path(area, tab))}

      # A tab that left Configure (the Route inspector) opens its page.
      {%{view: :settings}, path} when is_binary(path) ->
        {:noreply, push_navigate(socket, to: path)}

      {%{view: :settings}, nil} ->
        if Configure.viewable?(scope, slug) do
          {:noreply, socket} = open_area(socket, slug, params)
          {:noreply, ProvidersArea.arm_refresh(socket)}
        else
          {:noreply, push_navigate(socket, to: "/configure")}
        end

      _no_such_area ->
        {:noreply, push_navigate(socket, to: "/configure")}
    end
  end

  defp open_area(socket, slug, params) do
    tab = Configure.tab_for(slug, requested_tab(slug, params))
    # Each page keeps its own draft (`IxwayWeb.Configure.Review`); only the
    # dialog closes when the page changes.
    socket =
      if {slug, tab} == {socket.assigns.area, socket.assigns.tab},
        do: socket,
        else: socket |> Review.close() |> assign(mail_probe: nil, webhook_probe: nil)

    {:noreply,
     socket
     |> assign_area(slug, tab)
     |> assign(
       :provider_editor,
       if(slug == "providers" and tab in ~w(local cloud subscriptions), do: params["new"])
     )
     |> restore_review(params["draft"])
     |> assign(
       :can_view_providers,
       Configure.viewable?(socket.assigns.current_scope, "providers")
     )
     |> load_rows()
     |> load_data()
     |> IntelligenceConnections.open({slug, tab}, params)
     |> PricingArea.open_tariff(params)
     |> ProvidersArea.select_reconnect(if(slug == "providers", do: params["codex_account"]))
     |> ProvidersArea.open_editor(slug, params["new"])
     |> OrganizationArea.open(slug)
     |> RoutingArea.open({slug, tab}, params)
     |> open_bookmarked_search(params["q"])}
  end

  defp open_bookmarked_search(socket, query) when is_binary(query) and query != "",
    do: Jumon.Live.open(socket, id: "platform-commands", query: String.slice(query, 0, 100))

  defp open_bookmarked_search(socket, _query), do: socket

  defp restore_review(socket, token) when is_binary(token), do: Review.restore(socket, token)
  defp restore_review(socket, _token), do: socket

  # `tab=` names a tab. The `section=` of an address minted before the
  # restructure names a tab only where the area is the one that section now
  # lives in, so `/configure/instance?section=privacy` is Instance's first.
  defp requested_tab(slug, %{"tab" => tab}) when is_binary(tab), do: requested_tab(slug, tab)

  defp requested_tab("providers", %{"new" => "backend"}), do: "cloud"

  defp requested_tab(slug, %{"section" => section}) when is_binary(section) do
    section = Map.get(@retired_sections, section, section)

    case Configure.section_target(section) do
      {^slug, tab} -> tab
      _another_area -> nil
    end
  end

  defp requested_tab(_slug, tab) when is_binary(tab), do: tab
  defp requested_tab(_slug, _params), do: nil

  defp assign_area(socket, slug, tab) do
    area = Configure.area(slug)
    area = %{area | tabs: Configure.tabs(slug)}
    tab_meta = Enum.find(Configure.pages(slug), &(&1.id == tab))

    assign(socket,
      area: slug,
      area_meta: area,
      tab: tab,
      tab_meta: tab_meta,
      page_title: area.label
    )
  end

  @impl true
  def handle_async({:intel_discovery, ref}, result, socket),
    do: IntelligenceConnections.discovered(socket, ref, result)

  def handle_async({:intel_observed, name}, result, socket),
    do: IntelligenceConnections.observed(socket, name, result)

  def handle_async({:intelligence_check, name, feature}, result, socket),
    do: IntelligenceConnections.checked(socket, name, feature, result)

  def handle_async(:projection, {:ok, projection}, socket) do
    {:noreply, assign(socket, :projection, projection)}
  end

  def handle_async(:projection, {:exit, _reason}, socket) do
    {:noreply, assign(socket, :projection, :failed)}
  end

  # Routing's What would change board reads its window in the background.
  def handle_async(:routing_replay, result, socket),
    do: {:noreply, RoutingArea.handle_async(result, socket)}

  # A routing profile's flow reads its Task intent lanes' week in the background.
  def handle_async(:routing_flow_tasks, result, socket),
    do: {:noreply, RoutingProfiles.handle_async(result, socket)}

  @doc """
  Reloads the active Configure page after a write or settings notification.
  """
  @spec load(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def load(socket) do
    Access.pass(fn ->
      socket |> load_rows() |> load_data() |> OrganizationArea.load() |> RoutingArea.load()
    end)
  end

  defp load_rows(%{assigns: %{area: area, tab: tab, current_scope: scope}} = socket) do
    catalog = Settings.catalog()

    visible =
      case area do
        "setup" -> catalog
        "optimization" -> Enum.filter(catalog, &(&1.area == area))
        _ -> Enum.filter(catalog, &(&1.area == area and (is_nil(tab) or &1.tab == tab)))
      end

    invalid =
      for %{invalid: _} = setting <- catalog,
          ManagedPolicy.visible?(setting.key),
          Configure.tab_viewable?(setting.area, setting.tab, scope),
          do: setting

    assign(socket,
      can_manage_configuration: Configure.manageable?(scope, area),
      can_draft_routing:
        area == "routing" and tab in ["profiles", "policy"] and Configure.viewable?(scope, area),
      invalid_settings: invalid,
      operator_settings: SettingRow.settings(visible),
      setting_revisions: Map.new(catalog, &{&1.key, &1.revision})
    )
  end

  defp load_data(%{assigns: %{area: "intelligence", tab: tab}} = socket)
       when tab in ["overview", "extraction", "labeling", "ask"],
       do:
         assign(
           socket,
           :readiness,
           IntelligenceReadiness.rows(socket.assigns.current_scope)
         )

  defp load_data(%{assigns: %{area: "intelligence", tab: "connections"}} = socket),
    do: IntelligenceConnections.load(socket)

  defp load_data(%{assigns: %{area: "setup"}} = socket),
    do: load_setup(socket)

  defp load_data(%{assigns: %{area: "instance", tab: "operations"}} = socket),
    do: load_operations(socket)

  defp load_data(%{assigns: %{area: "instance", tab: "integrations"}} = socket),
    do: InstanceArea.load_integrations(socket)

  defp load_data(%{assigns: %{area: "instance", tab: "topology"}} = socket),
    do: assign(socket, setting_history: ChangeLog.settings(), secret_history: ChangeLog.secrets())

  defp load_data(%{assigns: %{area: "data", current_scope: scope}} = socket),
    do:
      assign(socket,
        platform_usage: platform_usage(scope),
        platform_usage_status: platform_usage_status(scope),
        purge_overdue_since: Purge.overdue_since(),
        aibom: AIBOMDeclarationsEditor.load(),
        aibom_error: nil
      )

  defp load_data(%{assigns: %{area: "providers", current_scope: scope}} = socket) do
    socket
    |> assign(
      backends: Registry.backends(),
      pending_transitions: Registry.pending_resource_transitions(),
      catalogue_status: GatewayConfig.catalogue_status(),
      keys: searchable_keys(scope),
      secrets: searchable_secrets(scope)
    )
    |> ProvidersArea.assign_codex_accounts()
  end

  defp load_data(%{assigns: %{area: "routing", tab: "advanced"}} = socket),
    do: assign(socket, :routing_status, RoutingArea.status())

  defp load_data(%{assigns: %{area: "optimization"}} = socket) do
    socket = assign(socket, :shaping, OptimizationArea.shaping())

    if socket.assigns.tab == "shaping" and connected?(socket) and
         is_nil(socket.assigns.projection) do
      socket
      |> assign(:projection, :loading)
      |> start_async(:projection, fn -> ShapeProjection.per_family() end)
    else
      socket
    end
  end

  defp load_data(%{assigns: %{area: "pricing"}} = socket), do: PricingArea.load(socket)
  defp load_data(socket), do: socket

  defp load_setup(socket) do
    if Ixway.Extensions.setup_flow(),
      do: SetupArea.load(socket),
      else: socket |> load_operations() |> SetupArea.load()
  end

  defp load_operations(socket),
    do:
      assign(socket,
        operation_definitions: Operations.definitions(),
        operations: Operations.list()
      )

  defp platform_usage(scope) do
    case Ixway.PlatformAnalytics.summary(scope) do
      {:ok, rows} -> rows
      _ -> []
    end
  end

  defp platform_usage_status(scope) do
    case Ixway.PlatformAnalytics.status(scope) do
      {:ok, status} -> status
      _ -> nil
    end
  end

  # Providers offers only the keys and vault entries the reader manages.
  defp searchable_keys(scope) do
    if AccessCredentials.credentials?(scope),
      do: Admin.list_keys(scope),
      else: []
  end

  defp searchable_secrets(scope) do
    if AccessCredentials.secrets?(scope), do: Secrets.list(), else: []
  end

  @impl true
  def handle_info(
        {InstanceArea, :probe, probe},
        %{assigns: %{area: "instance", tab: "integrations"}} = socket
      ),
      do: {:noreply, InstanceArea.run_probe(probe, socket)}

  def handle_info({InstanceArea, :probe, _}, socket), do: {:noreply, socket}

  def handle_info({:codex_key_minted, _key, _token} = message, socket),
    do: ProvidersArea.handle_info(message, socket)

  def handle_info({:codex_login, _id, _progress} = message, socket),
    do: ProvidersArea.handle_info(message, socket)

  def handle_info(
        {:codex_accounts_changed, _id} = message,
        %{assigns: %{area: "providers"}} = socket
      ),
      do: ProvidersArea.handle_info(message, socket)

  def handle_info({:codex_accounts_changed, _id}, socket), do: {:noreply, socket}

  def handle_info(:refresh, socket), do: ProvidersArea.handle_info(:refresh, socket)

  # Setup's "Client keys" row counts keys, and search finds them; the key
  # table itself is on Access.
  def handle_info({Keys, _origin, _message}, %{assigns: %{area: "intelligence"}} = socket),
    do: {:noreply, load_data(socket)}

  def handle_info({Keys, _origin, _message}, %{assigns: %{area: "providers"}} = socket),
    do: {:noreply, assign(socket, :keys, searchable_keys(socket.assigns.current_scope))}

  def handle_info({Keys, _origin, _message}, %{assigns: %{area: "setup"}} = socket),
    do: {:noreply, SetupArea.refresh(socket)}

  def handle_info({Keys, _origin, _message}, socket), do: {:noreply, socket}

  def handle_info({SettingsCache, _origin, {:changed, "mailer." <> _}}, socket),
    do: {:noreply, socket |> assign(:mail_probe, nil) |> load()}

  def handle_info(
        {Secrets, _origin, {:changed, _name}},
        %{assigns: %{area: "instance", tab: "integrations"}} = socket
      ),
      do: {:noreply, socket |> assign(:mail_probe, nil) |> load()}

  def handle_info({SettingsCache, _origin, {:changed, _key}}, socket),
    do: {:noreply, load(socket)}

  def handle_info(
        {Secrets, _origin, {:changed, _name}},
        %{assigns: %{area: "instance", tab: "topology"}} = socket
      ),
      do: {:noreply, assign(socket, :secret_history, ChangeLog.secrets())}

  def handle_info(
        {Secrets, _origin, {:changed, _name}},
        %{assigns: %{area: "intelligence"}} = socket
      ),
      do: {:noreply, socket |> load_rows() |> load_data()}

  def handle_info({Secrets, _origin, {:changed, _name}}, socket),
    do:
      {:noreply, socket |> assign(:mail_probe, nil) |> load_rows() |> refresh_provider_secrets()}

  # A live component on a Configure page stages through the page's draft
  # (`IxwayWeb.Configure.ReviewObject`); only the LiveView holds it. Staging
  # stores nothing; the object's `commit/2` checks authority at Save.
  def handle_info({:configure_stage, change}, socket),
    do: {:noreply, Review.stage_object(socket, change)}

  def handle_info(:review_judge_draft, %{assigns: %{area: "routing", tab: "judges"}} = socket),
    do: Review.handle_event("open_review", %{}, socket)

  def handle_info(:review_judge_draft, socket), do: {:noreply, socket}

  def handle_info({:configure_unstage, key}, socket),
    do: {:noreply, Review.unstage(socket, key)}

  # A node of the routing profile flow was moved on its canvas: where it
  # is now is a viewing preference, kept for the page and the browser
  # (`IxwayWeb.Configure.RoutingFlowLayout`), never staged.
  def handle_info({:routing_flow_moved, moves}, socket),
    do: {:noreply, RoutingFlowLayout.moved(socket, moves)}

  # A draft carried through sign-in saves through the same checked command as
  # the Save button (`IxwayWeb.Configure.Review.restore/2`).
  def handle_info(:resume_review, socket) do
    IxwayWeb.AccessPolicy.event(__MODULE__, "save_draft", %{}, socket, fn _params, socket ->
      {:noreply, Review.save(socket)}
    end)
  end

  def handle_info({Operations, _operation_id}, %{assigns: %{area: "setup"}} = socket),
    do: {:noreply, load_setup(socket)}

  def handle_info(
        {Operations, _operation_id},
        %{assigns: %{area: "instance", tab: "operations"}} = socket
      ),
      do: {:noreply, assign(socket, :operations, Operations.list())}

  def handle_info({Operations, _operation_id}, socket), do: {:noreply, socket}

  defp refresh_provider_secrets(%{assigns: %{area: "providers"}} = socket),
    do: assign(socket, :secrets, searchable_secrets(socket.assigns.current_scope))

  defp refresh_provider_secrets(socket), do: socket

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={Map.get(IxwayWeb.Configure.area(@area), :id)}
      from={assigns[:nav_from]}
    >
      <.page_heading
        title={@area_meta.label}
        class={@area == "setup" && "sr-only"}
        ask={%{page: "Settings", section: @area}}
        current_scope={@current_scope}
      >
        <:guide :if={@area != "setup"}>
          <.guide_button id="settings-docs" href={Ixway.Docs.guide_url(@area, @tab)} />
        </:guide>
        <:info :if={@area != "setup"} label={"About #{@area_meta.label}"}>
          {@area_meta.description}.
        </:info>
      </.page_heading>

      <IxwayWeb.UserLive.Security.change_notice
        :if={
          @area_meta.action && !@can_manage_configuration && !@can_draft_routing &&
            reauthentication_can_help?(
              @area,
              @tab,
              SettingRow.page_groups(@operator_settings, @area, @tab)
            )
        }
        id="settings-reauthenticate"
        scope={@current_scope}
        return_to={settings_return_to(@codex_reconnect, @area, @tab, @provider_editor)}
      />

      <div
        id="settings-workspace"
        phx-hook="SettingsNavigation"
        data-settings-locations={
          Jason.encode!(Search.locations(if @can_view_providers, do: Registry.backends(), else: []))
        }
        class={[
          "grid min-w-0 grid-cols-[minmax(0,1fr)] items-start gap-6",
          @area not in ["routing", "providers", "optimization"] && @area_meta.tabs != [] &&
            "lg:grid-cols-[13rem_minmax(0,1fr)]"
        ]}
      >
        <TabNav.routing
          :if={@area == "routing"}
          current_scope={@current_scope}
          current={@tab}
          drafts={@drafts}
        />
        <TabNav.providers
          :if={@area == "providers"}
          current_scope={@current_scope}
          current={@tab}
          drafts={@drafts}
        />
        <TabNav.nav
          :if={@area not in ["routing", "providers"] and @area_meta.tabs != []}
          id="settings-sections"
          area={@area}
          label={@area_meta.label}
          tabs={@area_meta.tabs}
          horizontal={@area == "optimization"}
          current={
            cond do
              @area == "intelligence" and @tab in ~w(labeling categories ask local) -> "overview"
              true -> @tab
            end
          }
          drafts={@drafts}
          tab_id="settings-tab"
        />

        <div class="min-w-0 space-y-5 [&_.label]:whitespace-normal [&_.fieldset]:min-w-0">
          <div
            :if={@invalid_settings != []}
            id="invalid-settings"
            class="alert alert-error items-start py-2"
          >
            <.icon name="hero-exclamation-triangle" class="size-4 shrink-0" />
            <div class="text-sm">
              <p class="font-medium">
                {length(@invalid_settings)} environment variable(s) hold a value their setting cannot read.
              </p>
              <p class="text-xs">
                Correct or unset these environment variables. Inherited values apply until then; these controls remain managed by the environment.
              </p>
              <ul class="mt-1 space-y-0.5 text-xs">
                <li
                  :for={setting <- @invalid_settings}
                  id={"invalid-#{SettingRow.dom_key(setting.key)}"}
                >
                  <span class="font-mono">{setting.invalid.env}={inspect(setting.invalid.raw)}</span>
                  for <span class="font-mono">{setting.key}</span>
                  — {setting.invalid.reason}; reading
                  <span class="font-mono">{inspect(setting.value)}</span>
                  from {setting.source}
                </li>
              </ul>
            </div>
          </div>

          <SetupArea.tab
            :if={@area == "setup"}
            setup={assigns[:setup]}
          />
          <InstanceArea.tab
            :if={@area == "instance"}
            area={@area}
            tab={@tab}
            current_scope={@current_scope}
            page_rows={page_rows(@operator_settings, @area, @tab, @drafts, @stage_errors)}
            can_manage_configuration={@can_manage_configuration}
            integrations={assigns[:integrations]}
            mail_probe={@mail_probe}
            webhook_probe={@webhook_probe}
            operation_definitions={assigns[:operation_definitions]}
            operations={assigns[:operations]}
            secret_history={assigns[:secret_history]}
            setting_history={assigns[:setting_history]}
          />
          <IxwayWeb.Configure.DataArea.tab
            :if={@area == "data"}
            area={@area}
            tab={@tab}
            current_scope={@current_scope}
            page_rows={page_rows(@operator_settings, @area, @tab, @drafts, @stage_errors)}
            can_manage_configuration={@can_manage_configuration}
            platform_usage={assigns[:platform_usage]}
            platform_usage_status={assigns[:platform_usage_status]}
            purge_overdue_since={assigns[:purge_overdue_since]}
            aibom={assigns[:aibom]}
            aibom_error={assigns[:aibom_error]}
            drafts={@drafts}
          />
          <%= if @area == "optimization" do %>
            <section
              :for={tab <- @area_meta.tabs}
              :key={tab.id}
              id={"optimization-panel-#{tab.id}"}
              data-settings-panel
              aria-labelledby={"settings-tab-#{tab.id}"}
              hidden={@tab != tab.id}
              class="space-y-5"
            >
              <OptimizationArea.tab
                area={@area}
                tab={tab.id}
                current_scope={@current_scope}
                page_rows={page_rows(@operator_settings, @area, tab.id, @drafts, @stage_errors)}
                can_manage_configuration={@can_manage_configuration}
                draft={Review.draft(@drafts, @area, tab.id)}
                shaping={@shaping}
                projection={@projection}
                setting_revisions={@setting_revisions}
              />
              <Review.bar
                :if={tab.id == @tab && Review.draft(@drafts, @area, tab.id) != %{}}
                count={map_size(Review.draft(@drafts, @area, tab.id))}
                label={"#{@area_meta.label} › #{tab.label}"}
                others={others_staged(@drafts, @area, tab.id)}
              />
            </section>
          <% end %>
          <IntelligenceArea.tab
            :if={@area == "intelligence"}
            readiness={assigns[:readiness]}
            inventory={assigns[:intel_inventory]}
            editor={assigns[:intel_editor]}
            check={assigns[:intel_check]}
            area={@area}
            tab={@tab}
            current_scope={@current_scope}
            page_rows={page_rows(@operator_settings, @area, @tab, @drafts, @stage_errors)}
            can_manage_configuration={@can_manage_configuration}
            draft={Review.draft(@drafts, @area, @tab)}
          />
          <OrganizationArea.tab
            :if={@area == "organization"}
            tab={@tab}
            can_manage_configuration={@can_manage_configuration}
            org_page={assigns[:org_page]}
            org_ui={@org_ui}
            uploads={@uploads}
          />
          <PricingArea.tab
            :if={@area == "pricing"}
            area={@area}
            tab={@tab}
            current_scope={@current_scope}
            page_rows={page_rows(@operator_settings, @area, @tab, @drafts, @stage_errors)}
            can_manage_configuration={@can_manage_configuration}
            pricing={assigns[:pricing]}
            pricing_ui={assigns[:pricing_ui]}
            draft={Review.draft(@drafts, @area, @tab)}
          />
          <ProvidersArea.tab
            :if={@area == "providers"}
            area={@area}
            tab={@tab}
            current_scope={@current_scope}
            page_rows={page_rows(@operator_settings, @area, @tab, @drafts, @stage_errors)}
            can_manage_configuration={@can_manage_configuration}
            draft={Review.draft(@drafts, @area, @tab)}
            settings_return_to={settings_return_to(@codex_reconnect, @area, @tab, @provider_editor)}
            connecting_chatgpt?={@provider_editor == "chatgpt"}
            backends={@backends}
            pending_transitions={assigns[:pending_transitions]}
            catalogue_status={assigns[:catalogue_status]}
            keys={assigns[:keys]}
            codex_accounts={assigns[:codex_accounts]}
            codex_form={@codex_form}
            codex_import={@codex_import}
            codex_login={@codex_login}
            codex_minted={@codex_minted}
            codex_model_options={assigns[:codex_model_options]}
            codex_reconnect={@codex_reconnect}
            stage_errors={@stage_errors}
            uploads={@uploads}
          />
          <RoutingArea.tab
            :if={@area == "routing"}
            can_draft={@can_draft_routing}
            area={@area}
            tab={@tab}
            current_scope={@current_scope}
            page_rows={page_rows(@operator_settings, @area, @tab, @drafts, @stage_errors)}
            can_manage_configuration={@can_manage_configuration}
            drafts={@drafts}
            review_open={@review != nil}
            profile_editor={assigns[:profile_editor]}
            profile_list={assigns[:profile_list]}
            profile_view={assigns[:profile_view]}
            profile_activity={assigns[:profile_activity]}
            profile_task_week={assigns[:profile_task_week]}
            routing_flow_layouts={assigns[:routing_flow_layouts]}
            replay={assigns[:replay]}
            policy_list={assigns[:policy_list]}
            policy_total={assigns[:policy_total]}
            policy_show={assigns[:policy_show]}
            policy_focus_view={assigns[:policy_focus_view]}
            policy_find={assigns[:policy_find]}
            policy_top={assigns[:policy_top]}
            policy_select={assigns[:policy_select]}
            policy_selected={assigns[:policy_selected]}
            policy_explain={assigns[:policy_explain]}
            policy_profiles={assigns[:policy_profiles]}
            routing_overrides={assigns[:routing_overrides]}
            routing_status={assigns[:routing_status]}
          />

          <Review.bar
            :if={@area != "optimization" && Review.draft(@drafts, @area, @tab) != %{}}
            count={map_size(Review.draft(@drafts, @area, @tab))}
            label={
              if(@tab_meta, do: "#{@area_meta.label} › #{@tab_meta.label}", else: @area_meta.label)
            }
            others={others_staged(@drafts, @area, @tab)}
            problem={
              review_problem(%{
                area: @area,
                tab: @tab,
                drafts: @drafts,
                profile_editor: assigns[:profile_editor]
              })
            }
          />
        </div>
      </div>

      <Review.dialog
        :if={@review && Review.draft(@drafts, @area, @tab) != %{}}
        mode={@review}
        entries={Review.entries(Review.draft(@drafts, @area, @tab))}
        refusal={@review_refusal}
        return_to={@review_return}
        trigger={@review_trigger}
        scope={@current_scope}
      />
    </Layouts.app>
    """
  end

  defp others_staged(drafts, area, tab) do
    for {{^area, other}, draft} <- drafts, other != tab, reduce: 0 do
      acc -> acc + map_size(draft)
    end
  end

  # These tabs contain only ordinary setting rows. Refreshing sign-in cannot
  # unlock a value fixed by the host or environment.
  defp reauthentication_can_help?("instance", tab, groups)
       when tab in ["system", "integrations"] do
    Enum.any?(groups, fn {_group, rows} ->
      Enum.any?(rows, &SettingRow.editable_source?/1)
    end)
  end

  defp reauthentication_can_help?(_area, _tab, _groups), do: true

  # Why Save would be refused (`c:IxwayWeb.Configure.Area.review_problem/1`).
  defp review_problem(%{area: "routing"} = assigns), do: RoutingArea.review_problem(assigns)
  defp review_problem(_assigns), do: nil

  defp page_rows(settings, area, tab, drafts, errors) do
    settings
    |> SettingRow.page_groups(area, tab)
    |> SettingRow.with_draft(Review.draft(drafts, area, tab), errors)
  end

  defp settings_return_to(nil, "providers", tab, new) when new in ~w(backend chatgpt provider),
    do: Configure.tab_path("providers", tab, new: new)

  defp settings_return_to(nil, area, tab, _new), do: Configure.tab_path(area, tab)

  defp settings_return_to(account, _area, _tab, _new),
    do: ProvidersArea.reconnect_path(account.id)

  @impl true
  def handle_event(_event, _params, %{assigns: %{area: "setup", setup: %{module: _}}} = socket),
    do: {:noreply, socket}

  def handle_event(event, params, socket) do
    IxwayWeb.AccessPolicy.event(__MODULE__, event, params, socket, fn params, socket ->
      if event in @read_events or event in Review.events() or
           event in PricingArea.draft_events() or event in RoutingArea.read_events() or
           routing_draft_event?(socket.assigns, event) or
           event in OrganizationArea.read_events() or
           Configure.manageable?(socket.assigns.current_scope, socket.assigns.area) or
           setup_command?(socket.assigns.area, event),
         do: dispatch(event, params, socket),
         else:
           {:noreply,
            put_flash(
              socket,
              :error,
              "Your role cannot change #{socket.assigns.area_meta.label}."
            )}
    end)
  end

  # Only the two draft editors reach here. Review checks assurance at Save,
  # and each object checks current authority and revision when committing.
  defp routing_draft_event?(%{area: "routing", tab: tab, current_scope: scope}, event),
    do: RoutingArea.draft_event?(tab, event) and Configure.viewable?(scope, "routing")

  defp routing_draft_event?(_assigns, _event), do: false

  # Setup holds no settings of its own (ADR-0248 decision 7), so no area
  # action admits its commands. Each is another area's checked write, which
  # asks its own authority: History's Restore per key (`Settings.put_checked/5`)
  # and the pricing refresh as the operation it is (`Operations.request/4`).
  defp setup_command?("setup", event),
    do: event in SetupArea.events() or event in Save.events()

  defp setup_command?(_area, _event), do: false

  # A delayed event from an earlier page can arrive after a tab change.
  defp dispatch(event, params, socket) do
    case Enum.find(
           [Review, Save, Map.fetch!(@area_modules, socket.assigns.area)],
           &(event in &1.events())
         ) do
      nil -> {:noreply, socket}
      module -> module.handle_event(event, params, socket)
    end
  end
end
