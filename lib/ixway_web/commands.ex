defmodule IxwayWeb.Commands do
  @moduledoc """
  The authenticated command palette. Navigation is filtered by current
  admission; search callbacks use the existing scoped readers. History is
  disabled so record names do not survive logout on a shared browser.
  Ask actions open the existing drawer and never start a model while typing.
  """
  use Jumon.Commands, history: false

  alias Ixway.{Access, Admin, Org}
  alias Ixway.Codex.Accounts, as: CodexAccounts
  alias Ixway.Gateway.Registry
  alias Ixway.Operator.Secrets
  alias IxwayWeb.{AccessPolicy, Configure, Layouts, SettingsSearch}
  alias IxwayWeb.Configure.{PricingArea, Search}

  @impl true
  def actions(socket), do: Access.pass(fn -> navigation(socket) end)

  defp navigation(socket) do
    scope = Access.current(socket.assigns.current_scope)
    admission = AccessPolicy.nav_admission(scope)

    pages =
      Layouts.nav_pages()
      |> Enum.filter(&(AccessPolicy.nav_entry?(admission, &1.id) and offered?(&1)))
      |> Enum.uniq_by(& &1.path)
      |> Enum.map(fn page ->
        subtitle = if page.id == :routing and AccessPolicy.routing_prices?(scope), do: "Activity"

        action("page:#{page.id}", page.label,
          navigate: page.path,
          section: "Go to",
          subtitle: subtitle,
          icon: page.icon
        )
      end)

    ask_actions(socket) ++ pages ++ subpages(admission.areas, scope) ++ global_pages()
  end

  # Dashboards stay a page a link may name, but the palette offers them only
  # where the UI does (`IxwayWeb.Dashboards`).
  defp offered?(%{id: :dashboards}), do: IxwayWeb.Dashboards.exposed?()
  defp offered?(_page), do: true

  defp subpages(areas, scope) do
    for area <- Configure.areas(),
        area.slug in areas,
        tab <- Configure.pages(area.slug),
        area.slug != "access" or Configure.tab_viewable?(area.slug, tab.id, scope) do
      section = if area[:space] == :gateway, do: "Gateway", else: "Settings"

      action("tab:#{area.slug}:#{tab.id}", tab.label,
        subtitle: "#{section} › #{area.label}",
        section: "Go to",
        icon: area.icon,
        navigate: Configure.area_path(area.slug) <> "?" <> URI.encode_query(tab: tab.id)
      )
    end
  end

  defp global_pages do
    for {id, label, path, icon} <- [
          {:explore, "Data Explorer", "/explore", "hero-chart-bar"},
          {:views, "Saved views", "/views", "hero-bookmark"},
          {:dashboards, "Dashboards", "/dashboards", "hero-rectangle-group"},
          {:news, "Notifications", "/news", "hero-bell"},
          {:docs, "Docs", "/docs", "hero-book-open"},
          {:ixway_docs, "Ixway Documentation", "/docs/ixway", "hero-book-open"},
          {:api_docs, "API Documentation", "/api-docs", "hero-code-bracket"},
          {:account_settings, "Account settings", "/users/settings", "hero-user-circle"}
        ],
        offered?(%{id: id}) do
      action(id, label, navigate: path, section: "Go to", icon: icon)
    end
  end

  @impl true
  def sources(_socket) do
    [
      ask: [label: "Ask", search: &ask_query/2, min_length: 1, limit: 1],
      settings: [
        label: "Settings",
        search: fn query, socket -> Access.pass(fn -> settings(query, socket) end) end,
        min_length: 2,
        limit: 15
      ],
      objects: [
        label: "Items on this page",
        search: fn query, socket -> Access.pass(fn -> objects(query, socket) end) end,
        min_length: 2,
        limit: 15
      ],
      guides: [label: "Documentation", search: &guides/1, min_length: 2, limit: 8],
      views: [label: "Saved views", search: &views/2, min_length: 2, limit: 10]
    ]
  end

  defp settings(query, socket) do
    scope = Access.current(socket.assigns.current_scope)

    for setting <- Search.settings(query),
        Configure.tab_viewable?(setting.area, setting.tab, scope) do
      action(setting.key, setting.label,
        navigate: Search.destination(setting),
        subtitle: setting.group_label,
        icon: "hero-adjustments-horizontal"
      )
    end
  end

  defp objects(query, socket) do
    scope = Access.current(socket.assigns.current_scope)
    sources = object_sources(socket, scope)

    for hit <- SettingsSearch.objects(sources, query),
        allowed_path?(hit.href, scope) do
      action(hit.id, hit.name, subtitle: "#{hit.kind} · #{hit.location}", navigate: hit.href)
    end
  end

  # Only a Settings search reads objects across areas. Verify the destination
  # authority before loading its names, including when a role changed mid-session.
  defp object_sources(%{view: IxwayWeb.SettingsLive}, scope) do
    readers = [
      {:keys, "access", "credentials", fn -> Admin.list_keys(scope) end},
      {:secrets, "access", "secrets", &Secrets.list/0},
      {:codex_accounts, "providers", "subscriptions", &CodexAccounts.list/0},
      {:backends, "providers", "cloud", &Registry.backends/0},
      {:routing_profiles, "routing", "profiles", &Registry.intents/0},
      {:roster, "organization", "people", &Org.roster/0},
      {:units, "organization", "units", &Org.list_units/0},
      {:overrides, "pricing", "prices", &PricingArea.overrides/0}
    ]

    for {name, area, tab, read} <- readers,
        Configure.tab_viewable?(area, tab, scope),
        into: %{},
        do: {name, read.()}
  end

  defp object_sources(socket, _scope) do
    socket.assigns
    |> Map.take([:keys, :secrets, :codex_accounts, :backends, :routing_profiles, :overrides])
    |> Map.update(:keys, [], &key_records/1)
    |> Map.put(:roster, socket.assigns[:org_roster] || [])
    |> Map.put(:units, socket.assigns[:org_units] || [])
  end

  # A page's own `:keys` assign is not always the key list: Overview keeps
  # its spend-by-key slices under that name. Only records the search can
  # read (an id and a status) are searched; anything else is left out.
  defp key_records(keys) when is_list(keys),
    do: Enum.filter(keys, &match?(%{id: _, status: _}, &1))

  defp key_records(_other), do: []

  defp allowed_path?(href, scope) do
    uri = URI.parse(href)

    case String.split(uri.path, "/", trim: true) do
      ["configure", area] ->
        tab = Configure.tab_for(area, URI.decode_query(uri.query || "")["tab"])
        Configure.tab_viewable?(area, tab, scope)

      _ ->
        false
    end
  end

  defp guides(query) do
    words = String.split(String.downcase(query))

    for page <- Ixway.Docs.pages(),
        title = String.downcase(page.title),
        Enum.all?(words, &String.contains?(title, &1)) do
      action(page.slug, page.title, navigate: Ixway.Docs.url(page.slug), icon: "hero-book-open")
    end
  end

  defp views(query, socket) do
    scope = Access.current(socket.assigns.current_scope)

    for item <- Ixway.SavedViews.list(scope),
        href = IxwayWeb.SavedViews.address(item),
        is_binary(href),
        String.contains?(String.downcase(item.name), String.downcase(query)) do
      action(item.id, item.name, navigate: href, subtitle: "Saved view")
    end
  end

  @doc "Whether this page's palette contains the contextual Ask command."
  @spec offers_ask?(palette :: map() | nil) :: boolean()
  def offers_ask?(nil), do: false
  def offers_ask?(palette), do: Enum.any?(palette["actions"], &(&1["id"] == "ask_page"))

  defp ask_available?(socket) do
    scope = socket.assigns.current_scope

    AccessPolicy.full_dashboard?(scope) or
      (socket.view in [IxwayWeb.SettingsLive, IxwayWeb.AccessLive] and
         AccessPolicy.configure_any?(scope))
  end

  defp ask_actions(socket) do
    if ask_available?(socket) do
      [
        action(:ask_page, "Ask about this page",
          section: "Ask",
          icon: "hero-chat-bubble-left-ellipsis",
          js: JS.dispatch("ixway:ask-open", to: "#ask-drawer")
        )
      ]
    else
      []
    end
  end

  defp ask_query(query, socket) do
    if ask_available?(socket) do
      [
        action(:ask_question, "Ask: #{String.slice(query, 0, 120)}",
          icon: "hero-chat-bubble-left-ellipsis",
          js:
            JS.dispatch("ixway:ask-open",
              to: "#ask-drawer",
              detail: %{question: String.slice(query, 0, 2000)}
            )
        )
      ]
    else
      []
    end
  end
end
