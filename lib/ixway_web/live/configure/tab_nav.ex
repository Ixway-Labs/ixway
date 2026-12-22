defmodule IxwayWeb.Configure.TabNav do
  @moduledoc """
  A Configure area's section nav: the sticky sidebar `ix-settings-nav`
  (design card SettingsLayout), with each tab's staged-change count.

  `IxwayWeb.SettingsLive` and `IxwayWeb.AccessLive` both draw it, so every
  Configure area moves between its sections the same way. Place it as the
  first child of a `lg:grid-cols-[13rem_minmax(0,1fr)]` grid; below 64rem it
  stacks above the section.
  """
  use IxwayWeb, :html

  alias IxwayWeb.Configure
  alias IxwayWeb.Configure.Review

  @activity %{id: "activity", label: "Activity"}
  @provider_health %{id: "backends", label: "Provider health"}

  @doc """
  The tabs a Gateway workspace adds to its Configure area's own: Routing's
  Activity and Providers & Models' Provider health, listed whatever the
  reader may open (`routing/1` and `providers/1` show only what they are
  admitted to). `[]` for any other area.
  """
  @spec workspace_tabs(slug :: String.t()) :: [map()]
  def workspace_tabs("routing"), do: [@activity]
  def workspace_tabs("providers"), do: [@provider_health]
  def workspace_tabs(_slug), do: []

  attr :current_scope, :any, required: true
  attr :current, :string, required: true
  attr :drafts, :map, default: %{}

  @spec routing(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def routing(assigns) do
    activity =
      if IxwayWeb.AccessPolicy.routing_prices?(assigns.current_scope),
        do: [@activity],
        else: []

    editors =
      if IxwayWeb.AccessPolicy.configure_gateway?(assigns.current_scope),
        do: Configure.tabs("routing"),
        else: []

    assigns = assign(assigns, :tabs, activity ++ editors)

    ~H"""
    <.nav
      id="settings-sections"
      area="routing"
      label="Routing"
      tabs={@tabs}
      current={@current}
      drafts={@drafts}
      tab_id="settings-tab"
      horizontal
    />
    """
  end

  attr :current_scope, :any, required: true
  attr :current, :string, required: true
  attr :drafts, :map, default: %{}

  @spec providers(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def providers(assigns) do
    admission = IxwayWeb.AccessPolicy.nav_admission_cached(assigns.current_scope)
    editors = if "providers" in admission.areas, do: Configure.tabs("providers"), else: []
    backends = if admission.gateway, do: [@provider_health], else: []
    assigns = assign(assigns, :tabs, editors ++ backends)

    ~H"""
    <.nav
      id="settings-sections"
      area="providers"
      label="Providers & Models"
      tabs={@tabs}
      current={@current}
      drafts={@drafts}
      tab_id="settings-tab"
      horizontal
    />
    """
  end

  attr :id, :string, required: true
  attr :area, :string, required: true, doc: "the area slug, for each tab's path"
  attr :label, :string, required: true, doc: "the area's label, naming the nav"
  attr :tabs, :list, required: true, doc: "`%{id, label}` maps, in order"
  attr :current, :string, default: nil, doc: "the open tab's id"
  attr :drafts, :map, default: %{}, doc: "`Review` drafts, for the staged counts"
  attr :tab_id, :string, required: true, doc: "each link is `<tab_id>-<tab>`"
  attr :horizontal, :boolean, default: false

  @doc "The section nav for one Configure area."
  @spec nav(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def nav(assigns) do
    # Key the links by destination and compare each link's own state. Selecting
    # a sibling only invalidates links whose destination or active state changed.
    links =
      for tab <- assigns.tabs do
        %{
          id: tab.id,
          label: tab.label,
          attrs: tab_link(assigns.area, assigns.current, tab.id),
          active?: assigns.current == tab.id,
          staged: Review.staged_count(assigns.drafts, assigns.area, tab.id)
        }
      end

    assigns = assign(assigns, :links, links)

    ~H"""
    <nav
      id={@id}
      data-dashboard-landmark={@area == "providers"}
      aria-label={"#{@label} tabs"}
      class={
        if @horizontal,
          do: "tabs ix-tabs min-w-0 flex-wrap",
          else: "ix-settings-nav min-[22rem]:grid-cols-2 xl:grid-cols-1"
      }
    >
      <.link
        :for={tab <- @links}
        :key={tab.id}
        id={"#{@tab_id}-#{tab.id}"}
        {tab.attrs}
        aria-controls={@area == "optimization" && "optimization-panel-#{tab.id}"}
        aria-current={if(tab.active?, do: "page", else: nil)}
        class={["min-w-0", @horizontal && "tab ix-tab gap-2 whitespace-nowrap"]}
      >
        <span class="min-w-0">{tab.label}</span>
        <span
          :if={tab.staged > 0}
          id={"#{@tab_id}-#{tab.id}-staged"}
          class="ix-tag is-changed"
        >
          {tab.staged} unsaved
        </span>
      </.link>
    </nav>
    """
  end

  defp tab_link("routing", _, "activity"), do: %{navigate: ~p"/routing"}
  defp tab_link("routing", "activity", tab), do: %{navigate: Configure.tab_path("routing", tab)}
  defp tab_link("providers", _, "backends"), do: %{navigate: ~p"/fleet"}

  defp tab_link("providers", "backends", tab),
    do: %{navigate: Configure.tab_path("providers", tab)}

  defp tab_link(area, _, tab), do: %{patch: Configure.tab_path(area, tab)}
end
