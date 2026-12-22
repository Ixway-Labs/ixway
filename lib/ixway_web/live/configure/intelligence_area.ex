defmodule IxwayWeb.Configure.IntelligenceArea do
  @moduledoc """
  Settings › Intelligence: feature readiness, reviewed connections and specialist settings.

  - **Features** (tab id `overview`): one status table row per feature
    (state, the model or connection it runs on, and a Settings link). Turn
    and tool-call labels, session summaries and categories share the
    extraction worker, so they sit under one **Extraction** row whose state
    is `rollup/1` of theirs. A row that needs setup says what is missing.
    The retired Extraction tab's address opens it.

  - **Labeling**: how labeling runs (`IxwayWeb.Configure.LabelingSetup`),
    then what it may read and cover.
  - **Categories**: where activity, domain, archetype and outcome come from
    (`IxwayWeb.ExtractionDecisionsComponent`).
  - **Ask**: Ask, and the query surface behind Data Explorer and the query API.
  - **Local intelligence**: the local model that fingerprints turns.
  - **Advanced**: session boundaries, request classes, subagent detection
    and recurring-work thresholds.

  Labeling includes the shared readiness checklist. Its role-key action stages
  a key for the same review and save as the other settings.
  """

  use IxwayWeb, :html

  alias IxwayWeb.Configure.{
    IntelligenceConnections,
    IntelligenceReadiness,
    LabelingSetup,
    Review,
    RoleKeyChange,
    SettingRow
  }

  @behaviour IxwayWeb.Configure.Area

  # Readiness rows produced by the extraction worker (`Ixway.Observe.Extract.Worker`):
  # turn and tool-call labels, the session tier and categorical decisions.
  @extraction ~w(labels sessions categories)

  # Extraction leads, then the independent features in setup order.
  @feature_order %{"ask" => 1, "routing" => 2, "fingerprints" => 3, "explore" => 4}

  @impl true
  def tab(%{tab: "overview"} = assigns) do
    {extraction, features} = Enum.split_with(assigns.readiness, &(&1.id in @extraction))

    entries =
      Enum.sort_by(features, &Map.get(@feature_order, &1.id, 5))
      |> Enum.map(&{:feature, &1})

    assigns =
      assign(assigns,
        managed?: Ixway.ManagedPolicy.managed?(),
        entries: if(extraction == [], do: entries, else: [{:extraction, extraction} | entries])
      )

    ~H"""
    <.panel id="intelligence-overview" title="Ixway Intelligence">
      <p class="border-b border-base-300 px-4 py-3 text-sm">
        {if @managed?,
          do: "Your host manages the inference connections used by this workspace.",
          else: "Choose which features use inference and where their data goes."}
      </p>
      <.status_table
        entries={@entries}
        managed?={@managed?}
        can_manage={@can_manage_configuration}
      />
    </.panel>
    """
  end

  def tab(%{tab: "connections"} = assigns) do
    ~H"""
    <IntelligenceConnections.workspace editor={@editor} inventory={@inventory} busy={@check} />
    """
  end

  def tab(%{tab: "ask"} = assigns) do
    assigns =
      assign(
        assigns,
        :needs_ask_key,
        !Ixway.ManagedPolicy.managed?() && !IntelligenceReadiness.key?("ask")
      )

    ~H"""
    <.feature_nav />
    <.choose_connection feature="ask" permitted={@can_manage_configuration} />
    <button
      :if={@needs_ask_key && @can_manage_configuration}
      class="btn btn-sm btn-outline"
      id="ask-stage-role-key"
      phx-click="stage_role_key"
      phx-value-role="ask"
    >
      Create Ask role key
    </button>
    <SettingRow.page
      :if={@page_rows != []}
      area={@area}
      tab={@tab}
      groups={@page_rows}
      scope={@current_scope}
    />
    """
  end

  def tab(%{tab: "labeling"} = assigns) do
    {editor, rows} = split_editor(assigns.page_rows)

    assigns =
      assign(assigns,
        editor: editor,
        rows: rows,
        blocks: SettingRow.edit_blocks(Map.values(editor), assigns.current_scope, assigns.area)
      )

    ~H"""
    <.feature_nav />
    <.choose_connection feature="labeling" permitted={@can_manage_configuration} />
    <IntelligenceReadiness.checklist
      :if={@readiness && !Ixway.ManagedPolicy.managed?()}
      rows={@readiness}
      can_manage={@can_manage_configuration}
    />
    <LabelingSetup.setup
      :if={map_size(@editor) > 0}
      settings={@editor}
      blocks={@blocks}
      can_manage={@can_manage_configuration}
    />

    <SettingRow.page :if={@rows != []} area={@area} tab={@tab} groups={@rows} scope={@current_scope} />
    """
  end

  def tab(%{tab: "categories"} = assigns) do
    ~H"""
    <.feature_nav />
    <div id="intelligence-categories">
      <.live_component
        module={IxwayWeb.ExtractionDecisionsComponent}
        id="extraction-decisions"
        current_scope={@current_scope}
        via={Map.get(IxwayWeb.Configure.area(@area), :id)}
        staged={@draft}
      />
    </div>
    """
  end

  def tab(assigns) do
    ~H"""
    <.feature_nav :if={@tab == "local"} />
    <SettingRow.page
      :if={@page_rows != []}
      area={@area}
      tab={@tab}
      groups={@page_rows}
      scope={@current_scope}
    />
    """
  end

  attr :entries, :list, required: true, doc: "`{:feature, row}` or `{:extraction, rows}`"
  attr :managed?, :boolean, required: true
  attr :can_manage, :boolean, required: true

  # One row per component: what it is, its state, what it runs on and where
  # its settings are. The row's Settings link is its click target
  # (`data-row-link`, `assets/js/row_links.js`); every other destination is
  # in its ⋯ menu. Extraction is one `<tbody>`: its rollup, then its parts.
  defp status_table(assigns) do
    assigns =
      assign(
        assigns,
        :groups,
        Enum.map(assigns.entries, &group(&1, assigns.managed?, assigns.can_manage))
      )

    ~H"""
    <div class="ix-scroll-x overflow-x-auto">
      <%!-- sort: none — a fixed list of components in setup order --%>
      <table id="intelligence-status" class="table table-sm" data-pagination="none">
        <thead>
          <tr>
            <th scope="col">Component</th>
            <th scope="col">Status</th>
            <th scope="col" class="hidden md:table-cell">Configuration</th>
            <th scope="col"><span class="sr-only">Actions</span></th>
          </tr>
        </thead>
        <tbody :for={group <- @groups} id={group.id}>
          <tr
            :for={row <- group.rows}
            id={"intel-feature-#{row.id}"}
            data-state={row.state}
            class={["cursor-pointer hover:bg-base-150", row.kind == :group && "bg-base-150"]}
          >
            <th
              scope="row"
              class={["min-w-36 align-top font-normal sm:min-w-48", row.kind == :part && "pl-8"]}
            >
              <span class={["block", if(row.kind == :group, do: "font-semibold", else: "font-medium")]}>
                <span :if={row.kind == :part} aria-hidden="true" class="text-muted">└ </span>{row.title}
              </span>
              <span class="block text-xs text-muted">{benefit(row.id)}</span>
              <span
                :if={row.kind != :group && row.state == :needs_setup}
                id={"intel-needs-#{row.id}"}
                class="ix-readiness-needs mt-1 block max-w-prose"
              >
                {row.detail}
              </span>
              <span :if={row.config} class="mt-1 block break-words font-mono text-xs md:hidden">
                {row.config}
              </span>
            </th>
            <td class="align-top">
              <span class="inline-flex items-center gap-1 whitespace-nowrap">
                <.state_badge id={"intel-state-#{row.id}"} state={row.state} />
                <.info
                  label={"Why #{row.title} is #{state_label(row.state)}"}
                  id={"intel-why-#{row.id}"}
                >
                  {row.detail}
                </.info>
              </span>
            </td>
            <td class="hidden align-top md:table-cell">
              <span
                :if={row.config}
                id={"intel-config-#{row.id}"}
                class="break-words font-mono text-xs"
              >
                {row.config}
              </span>
              <span :if={!row.config} class="text-muted">—</span>
            </td>
            <td class="align-top">
              <div class="flex flex-col items-end gap-1 sm:flex-row sm:items-center sm:justify-end">
                <.link
                  id={"intel-open-#{row.id}"}
                  patch={row.path}
                  data-row-link
                  aria-label={"#{row.title} settings"}
                  class="btn btn-outline btn-xs whitespace-nowrap"
                >
                  <.icon name="hero-cog-6-tooth" class="size-3.5" />
                  <span class="hidden sm:inline">Settings</span>
                </.link>
                <Controls.row_menu
                  :if={row.menu != []}
                  id={"intel-menu-#{row.id}"}
                  label={"More for #{row.title}"}
                >
                  <:item :for={item <- row.menu} id={item.id} label={item.label} patch={item.path} />
                </Controls.row_menu>
                <span :if={row.menu == []} class="hidden size-6 sm:inline-block" aria-hidden="true"></span>
              </div>
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp group({:extraction, rows}, managed?, can_manage) do
    rollup = %{
      id: "extraction",
      kind: :group,
      title: "Extraction",
      state: rollup(rows),
      detail: "#{ready_count(rows)} of #{length(rows)} components ready.",
      config: Enum.find_value(rows, &(&1.id == "labels" && &1.config)),
      # Labeling holds the connection and model the whole pipeline runs on.
      path: IxwayWeb.Configure.tab_path("intelligence", "labeling"),
      menu: []
    }

    %{
      id: "intel-group-extraction",
      rows: [rollup | Enum.map(rows, &line(&1, :part, managed?, can_manage))]
    }
  end

  defp group({:feature, row}, managed?, can_manage),
    do: %{id: "intel-group-#{row.id}", rows: [line(row, :feature, managed?, can_manage)]}

  defp line(row, kind, managed?, can_manage) do
    row
    |> Map.take([:id, :title, :state, :detail, :config])
    |> Map.merge(%{
      kind: kind,
      path: feature_path(row.id),
      menu: menu(row.id, managed?, can_manage)
    })
  end

  attr :id, :string, required: true
  attr :state, :atom, required: true

  defp state_badge(assigns) do
    ~H"""
    <span id={@id} data-state={@state} class={["badge badge-sm whitespace-nowrap", badge(@state)]}>
      {state_label(@state)}
    </span>
    """
  end

  # A row's other destinations. Choosing a connection is a write, so only a
  # manager of a self-run install sees it.
  defp menu(id, managed?, can_manage) when id in ["labels", "ask"] do
    if !managed? and can_manage,
      do: [
        %{
          id: "intel-choose-#{id}",
          label: "Choose connection",
          path:
            IntelligenceConnections.path(feature: if(id == "labels", do: "labeling", else: "ask"))
        }
      ],
      else: []
  end

  defp menu("routing", _managed?, _can_manage),
    do: [
      %{
        id: "intel-routing-profiles",
        label: "Chat judge profiles",
        path: IxwayWeb.Configure.tab_path("routing", "profiles")
      }
    ]

  defp menu(_id, _managed?, _can_manage), do: []

  @doc """
  Extraction's state from its components: **Ready** when every one is,
  **Partly ready** when some are, otherwise **Needs setup** when any was
  chosen but cannot run, and **Off** when none was chosen.
  """
  @spec rollup(rows :: [map()]) :: :ready | :partial | :needs_setup | :off
  def rollup(rows) do
    ready = ready_count(rows)

    cond do
      ready == length(rows) -> :ready
      ready > 0 -> :partial
      Enum.any?(rows, &(&1.state == :needs_setup)) -> :needs_setup
      true -> :off
    end
  end

  defp ready_count(rows), do: Enum.count(rows, &(&1.state == :ready))

  defp choose_connection(assigns) do
    ~H"""
    <.link
      :if={@permitted && !Ixway.ManagedPolicy.managed?()}
      patch={IntelligenceConnections.path(feature: @feature)}
      class="btn btn-sm btn-primary"
    >Choose connection</.link>
    """
  end

  defp feature_nav(assigns) do
    ~H"""
    <.link patch="/configure/intelligence" class="link text-sm">← Intelligence features</.link>
    """
  end

  defp state_label(:off), do: "Off"
  defp state_label(:ready), do: "Ready"
  defp state_label(:needs_setup), do: "Needs setup"
  defp state_label(:partial), do: "Partly ready"

  # The daisy class stays beside the ix-badge one (design-system.md).
  defp badge(:ready), do: "badge-success ix-badge ix-badge-ok"
  defp badge(:needs_setup), do: "badge-warning ix-badge ix-badge-warn"
  defp badge(:partial), do: "badge-warning ix-badge ix-badge-warn ix-badge-outline"
  defp badge(:off), do: "badge-ghost ix-badge ix-badge-neutral"

  defp benefit("extraction"),
    do: "Labels, session summaries and categories, from one pipeline."

  defp benefit("labels"), do: "Describe what a turn or tool call accomplished."
  defp benefit("sessions"), do: "Summarize the work and outcome of a settled session."
  defp benefit("categories"), do: "Compare the kinds of work teams use models for."
  defp benefit("ask"), do: "Ask questions about usage and cost using the data you can access."
  defp benefit("explore"), do: "Run read-only queries against gateway data."
  defp benefit("fingerprints"), do: "Identify recurring work with local embeddings."
  defp benefit("routing"), do: "Evaluate routing choices in shadow before applying them."

  defp feature_path(id) when id in ["labels", "sessions"],
    do: IxwayWeb.Configure.tab_path("intelligence", "labeling")

  defp feature_path("categories"), do: IxwayWeb.Configure.tab_path("intelligence", "categories")

  defp feature_path(id) when id in ["ask", "explore"],
    do: IxwayWeb.Configure.tab_path("intelligence", "ask")

  defp feature_path("fingerprints"), do: IxwayWeb.Configure.tab_path("intelligence", "local")
  defp feature_path("routing"), do: IxwayWeb.Configure.tab_path("routing", "judges")

  # The labeling editor draws its settings itself; the rest stay rows.
  defp split_editor(groups) do
    keys = LabelingSetup.keys()

    editor =
      for {_group, settings} <- groups, setting <- settings, setting.key in keys, into: %{} do
        {setting.key, setting}
      end

    rows =
      for {group, settings} <- groups,
          kept = Enum.reject(settings, &(&1.key in keys)),
          kept != [],
          do: {group, kept}

    {editor, rows}
  end

  @impl true
  def events, do: ["stage_role_key" | IntelligenceConnections.events()]

  @doc """
  Stages creating one of ixway's own role keys in the page's draft
  (`IxwayWeb.Configure.RoleKeyChange`); Save creates it. Only the roles a
  readiness row may offer, and only while none is active.
  """
  @impl true
  def handle_event("stage_role_key", %{"role" => role}, socket) do
    if !Ixway.ManagedPolicy.managed?() and role in IntelligenceReadiness.key_roles() and
         not IntelligenceReadiness.key?(role),
       do: {:noreply, Review.stage_object(socket, RoleKeyChange.change(role))},
       else: {:noreply, socket}
  end

  def handle_event("stage_role_key", _params, socket), do: {:noreply, socket}

  def handle_event(event, params, socket),
    do: IntelligenceConnections.event(event, params, socket)
end
