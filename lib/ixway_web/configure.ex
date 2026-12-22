defmodule IxwayWeb.Configure do
  @moduledoc """
  The Configure areas, their tabs, and where the retired settings sections
  went (ADR-0212; `docs/design-system.md#where-a-page-goes-and-what-it-shows`).

  A settings area lives at `/configure/<slug>`. Routing, Providers & Models and Optimization appear under Gateway.
  The other areas appear in Settings. Each renders
  the editors and settings rows of one *object* (ADR-0212, O1, O13), split into tabs
  where an area has several. The sidebar groups the areas by task under the
  heading each names (ADR-0248 decision 1). `Access` is the accounts-and-roles
  page (`AccessLive`), not a settings area; its tabs are listed here all the
  same. Setup, the landing page (ADR-0248 decision 7), holds no settings.

  Each settings area is gated by its own action (ADR-0214): `action/1`.
  Setup has none: it opens to whoever may open any other settings area.

  Backends was renamed Providers & Models; `/configure/backends` redirects.

  The old `/settings?section=` ids still resolve: `section_target/1` says which
  area and tab now hold what a section held, and `path/3` writes the address.

  Plain strings, not verified routes: `IxwayWeb.UserAuth` is compiled by the
  router and spells its re-authentication allowlist from these paths, so this
  module must not depend on the router.
  """

  alias Ixway.Access
  alias Ixway.Accounts.Scope
  alias Ixway.Gateway.Backend
  alias Plug.Conn.Query

  # Configure sidebar order. A promoted area names its main `space` instead
  # of a Configure heading. `heading` groups the others by task (ADR-0248);
  # `Layouts.configure_headings/0` draws one heading per run of areas.
  @areas [
    %{
      slug: "setup",
      subject: "Outstanding setup for routing, pricing and reporting",
      reader: :operator,
      id: :cfg_setup,
      label: "Setup",
      heading: "Instance",
      icon: "hero-check-badge",
      description:
        "What this gateway still needs to route, price and report. Every row links to the one place that changes it",
      action: nil,
      tabs: [],
      view: :settings
    },
    # Plans a person's coding harness proposed through the control MCP, for
    # them to approve (ADR-0281 decision 5). `IxwayWeb.MCPChangesLive`
    # renders it; the sidebar offers it to whoever may open Setup.
    %{
      slug: "mcp-changes",
      subject: "Changes your coding harness proposed",
      reader: :individual,
      id: :cfg_mcp_changes,
      label: "MCP Changes",
      heading: "Instance",
      icon: "hero-clipboard-document-check",
      description:
        "Changes your coding harness proposed through the control MCP, for you to approve or reject",
      action: nil,
      tabs: [],
      view: :mcp
    },
    %{
      slug: "providers",
      subject: "Providers, models and their connections",
      reader: :operator,
      moved_tabs: %{"backends" => "/fleet"},
      id: :cfg_providers,
      label: "Providers & Models",
      space: :gateway,
      icon: "hero-cpu-chip",
      description: "Providers, models and ChatGPT connections",
      action: :configure_gateway,
      tabs: [
        %{
          id: "subscriptions",
          label: "Subscription Management",
          description:
            "Manage subscription connections, account access and individual allowances."
        },
        %{
          id: "pools",
          label: "Subscription Pools",
          description: "Group subscription connections and control which keys can use them."
        },
        %{
          id: "local",
          label: "Local Providers",
          description:
            "Manage connected inference hardware, served models and deployment settings."
        },
        %{
          id: "cloud",
          label: "Cloud Providers",
          description:
            "Manage hosted connections, endpoints with an unspecified location and their models."
        }
      ],
      view: :settings
    },
    %{
      slug: "routing",
      subject: "Routing profiles, policy and experiments",
      reader: :operator,
      id: :cfg_routing,
      label: "Routing",
      space: :gateway,
      icon: "hero-map",
      description:
        "Routing profiles, routing policy, judges, experiments and gateway-wide routing settings",
      action: :configure_gateway,
      tabs: [
        %{
          id: "profiles",
          label: "Profiles",
          description:
            "Each routing profile: its models in order, its strategy, and whether it runs Shadow or Enforced."
        },
        %{
          id: "policy",
          label: "Routing Policy",
          description:
            "Which routing profile serves a client that sends an ordinary model name, for each key, person, team, project and the organization."
        },
        %{
          id: "judges",
          label: "Judges",
          description:
            "The models that judge a request for a routing profile. System One is one judge type."
        },
        %{
          id: "experiments",
          label: "Experiments",
          description:
            "Trials that compare a judge's choices against the routing it would replace."
        },
        %{
          id: "advanced",
          label: "Advanced",
          description:
            "Settings that apply to every routing profile at once: option overrides, judge timing, capacity and batches."
        }
      ],
      view: :settings
    },
    %{
      slug: "optimization",
      subject: "Compression and caching settings",
      reader: :operator,
      id: :cfg_optimization,
      label: "Optimization",
      space: :gateway,
      icon: "hero-adjustments-horizontal",
      description: "Compression and caching",
      action: :configure_gateway,
      tabs: [
        %{id: "shaping", label: "Compression"},
        %{id: "caching", label: "Caching"}
      ],
      retired_tabs: %{"prompt_cache" => "caching", "semantic_cache" => "caching"},
      view: :settings
    },
    %{
      slug: "access",
      subject: "Accounts, roles and credentials",
      reader: :admin,
      id: :cfg_access,
      label: "Access",
      heading: "People & Access",
      icon: "hero-lock-closed",
      description: "Accounts and roles, projects, credentials, secrets and security",
      action: nil,
      # `AccessLive` renders these; the audit log shows only to a reader
      # who may read it.
      tabs: [
        %{id: "accounts", label: "Accounts"},
        %{id: "permissions", label: "Permissions"},
        %{id: "projects", label: "Projects"},
        %{id: "credentials", label: "Credentials"},
        %{id: "secrets", label: "Secrets"},
        %{id: "security", label: "Security"},
        %{id: "audit", label: "Audit Log"}
      ],
      # Sign-in policy was the Sign-in tab until it was named Security.
      retired_tabs: %{"signin" => "security"},
      view: :access
    },
    %{
      slug: "organization",
      subject: "Units, people and unassigned activity",
      reader: :admin,
      id: :cfg_organization,
      label: "Organization",
      heading: "People & Access",
      icon: "hero-building-office-2",
      description: "Units, people and unassigned activity",
      action: :configure_organization,
      tabs: [
        %{id: "units", label: "Units"},
        %{id: "people", label: "People"},
        %{id: "unassigned", label: "Unassigned Activity"}
      ],
      # Identity claims became Unassigned Activity.
      retired_tabs: %{"claims" => "unassigned"},
      view: :settings
    },
    %{
      slug: "pricing",
      subject: "Route prices and the savings baseline",
      reader: :finance,
      id: :cfg_pricing,
      label: "Model Pricing",
      heading: "Data & Intelligence",
      icon: "hero-tag",
      description:
        "How each route is priced, the rates it is priced at, and the savings baseline",
      action: :configure_pricing,
      # The Route inspector moved to Gateway › Routing › Activity.
      moved_tabs: %{"inspector" => "/routing#route-inspector"},
      tabs: [
        %{
          id: "prices",
          label: "Prices",
          description:
            "Every rate a request can be priced at: the provider catalogue, price feeds, route prices and your overrides."
        },
        %{
          id: "baseline",
          label: "Baseline",
          description:
            "What this traffic would have cost without ixway. A request's saving is its baseline cost minus its actual cost."
        }
      ],
      # Overrides, Tariffs and Feeds became one Prices tab.
      retired_tabs: %{"overrides" => "prices", "tariffs" => "prices", "feeds" => "prices"},
      view: :settings
    },
    %{
      slug: "data",
      subject: "Stored content, retention and visibility",
      reader: :admin,
      id: :cfg_data,
      label: "Data & Privacy",
      heading: "Data & Intelligence",
      icon: "hero-shield-check",
      description: "Stored content, retention and visibility",
      action: :configure_privacy,
      tabs: [],
      view: :settings
    },
    %{
      slug: "intelligence",
      subject: "Labeling, Ask and local intelligence settings",
      reader: :operator,
      id: :cfg_intelligence,
      label: "Intelligence",
      heading: "Data & Intelligence",
      icon: "hero-sparkles",
      description: "Inference for labeling, Ask, routing and recurring-work reports",
      action: :configure_intelligence,
      # Extraction was a second tab repeating the Features table's own
      # Extraction rows; its address opens Features.
      retired_tabs: %{"extraction" => "overview"},
      tabs: [
        %{
          id: "overview",
          label: "Features",
          description: "Each feature's status, what it runs on and where to change it."
        },
        %{
          id: "connections",
          label: "Connections",
          standalone_only: true,
          description: "The inference services Ixway uses for its own work."
        },
        %{
          id: "advanced",
          label: "Advanced",
          description:
            "Session boundaries, request classes, subagent detection and recurring-work thresholds."
        }
      ],
      details: [
        %{
          id: "labeling",
          label: "Labeling",
          description:
            "How turns, tool calls and sessions are labeled, and what labeling may read."
        },
        %{
          id: "categories",
          label: "Categories",
          host_only: true,
          description: "Where a session's activity, domain, archetype and outcome come from."
        },
        %{
          id: "ask",
          label: "Ask",
          description:
            "Questions answered from your data, and the query surface behind Data Explorer."
        },
        %{
          id: "local",
          label: "Local Intelligence",
          description:
            "The local model that fingerprints turns, for recurring-work reports and local-first labeling."
        }
      ],
      view: :settings
    },
    %{
      slug: "instance",
      subject: "System limits, operations and topology",
      reader: :operator,
      id: :cfg_instance,
      label: "Instance",
      heading: "Instance",
      icon: "hero-wrench-screwdriver",
      description: "Limits, system, operations, integrations and the topology",
      action: :operate_instance,
      # Sign-in policy moved to Access › Security (ADR-0260).
      moved_tabs: %{"signin" => {"access", "security"}},
      tabs: [
        %{id: "system", label: "System & Limits", host_only: true},
        %{id: "operations", label: "Operations"},
        %{id: "integrations", label: "Integrations", host_only: true},
        %{id: "topology", label: "Topology & Activity"}
      ],
      view: :settings
    }
  ]

  # What the retired settings sections held, and where it is now. A section
  # that spread over several areas opens the one that holds most of it; an
  # anchor inside it is carried to its own area by `Configure.Search`'s location
  # table.
  @section_target %{
    "gateway" => {"providers", nil},
    "routing" => {"routing", "policy"},
    # Keys and the credential vault were most of it; the people and teams view
    # that shared the section is `people`.
    "access" => {"access", "credentials"},
    "people" => {"organization", "units"},
    "runtime" => {"instance", "system"},
    "privacy" => {"data", nil},
    "insights" => {"intelligence", "labeling"},
    "security" => {"access", "security"},
    "integrations" => {"instance", "integrations"},
    "system" => {"instance", "system"},
    "operations" => {"instance", "operations"},
    "activity" => {"instance", "topology"}
  }

  @doc "Every settings area, including the Routing workspace in Gateway."
  @spec areas() :: [map()]
  def areas, do: @areas

  @doc "The areas reached from the Configure sidebar, in display order."
  @spec sidebar_areas() :: [map()]
  def sidebar_areas do
    {onboarding, areas} = Enum.split_with(@areas, &(&1.slug in ["setup", "mcp-changes"]))
    Enum.reject(areas, &Map.has_key?(&1, :space)) ++ onboarding
  end

  @doc "The area at `/configure/<slug>`, or `nil`."
  @spec area(slug :: String.t() | nil) :: map() | nil
  def area(slug), do: Enum.find(@areas, &(&1.slug == slug))

  @doc "The area a Configure nav id (`:cfg_*`) names, or `nil`."
  @spec area_by_id(id :: atom() | nil) :: map() | nil
  def area_by_id(id), do: Enum.find(@areas, &(&1.id == id))

  @doc "The area and tab (`nil` for an area without tabs) that hold a retired settings section."
  @spec section_target(section :: String.t()) :: {String.t(), String.t() | nil}
  def section_target(section), do: Map.get(@section_target, section, {"providers", nil})

  @doc "The provider subpage that owns a registered connection."
  @spec provider_tab(backend :: Backend.t()) :: String.t()
  def provider_tab(backend) do
    cond do
      Backend.local?(backend) -> "local"
      Map.get(backend, :codex_account_id) || Map.get(backend, :subscription) -> "subscriptions"
      true -> "cloud"
    end
  end

  @doc """
  Where an address on a settings area now opens another area's page, as
  `{area, tab}`, a page outside Configure as its path, or `nil`: a tab that
  moved out of the area (its `moved_tabs`), or a retired section whose
  contents are on Access, which `IxwayWeb.AccessLive` renders.

      iex> IxwayWeb.Configure.moved_page("instance", %{"tab" => "signin"})
      {"access", "security"}
      iex> IxwayWeb.Configure.moved_page("instance", %{"section" => "security"})
      {"access", "security"}
      iex> IxwayWeb.Configure.moved_page("instance", %{"section" => "privacy"})
      nil
      iex> IxwayWeb.Configure.moved_page("pricing", %{"tab" => "inspector"})
      "/routing#route-inspector"
  """
  @spec moved_page(slug :: String.t(), params :: map()) ::
          {String.t(), String.t()} | String.t() | nil
  def moved_page(slug, %{"tab" => tab}) when is_binary(tab),
    do: Map.get((area(slug) || %{})[:moved_tabs] || %{}, tab)

  def moved_page(slug, %{"section" => section}) when is_binary(section) do
    case section_target(section) do
      {^slug, _tab} -> nil
      {target, tab} -> if area(target).view == :access, do: {target, tab}
    end
  end

  def moved_page(_slug, _params), do: nil

  @doc "The tabs of an area, or `[]`."
  @spec tabs(slug :: String.t()) :: [map()]
  def tabs(slug) do
    visible_pages((area(slug) || %{tabs: []}).tabs)
  end

  @doc "All addressable sections, including feature settings opened from an overview."
  @spec pages(slug :: String.t()) :: [map()]
  def pages(slug) do
    area = area(slug) || %{tabs: []}
    visible_pages(area.tabs ++ Map.get(area, :details, []))
  end

  defp visible_pages(tabs) do
    tabs =
      if Ixway.ManagedPolicy.managed?(), do: Enum.reject(tabs, & &1[:standalone_only]), else: tabs

    if Ixway.ManagedPolicy.customer_settings_only?() do
      Enum.reject(tabs, &Map.get(&1, :host_only, false))
    else
      tabs
    end
  end

  @doc """
  The tab to show: `requested` when the area has it, the tab a retired tab's
  contents moved to, otherwise the area's first. `nil` for an area without
  tabs.
  """
  @spec tab_for(slug :: String.t(), requested :: String.t() | nil) :: String.t() | nil
  def tab_for(slug, requested) do
    requested = Map.get((area(slug) || %{})[:retired_tabs] || %{}, requested, requested)

    case pages(slug) do
      [] ->
        nil

      [first | _] = tabs ->
        if Enum.any?(tabs, &(&1.id == requested)), do: requested, else: first.id
    end
  end

  @doc """
  The action that admits an area (ADR-0214), or `nil` for an area that is not
  a settings area.
  """
  @spec action(slug :: String.t()) :: atom() | nil
  def action(slug), do: (area(slug) || %{action: nil}).action

  @doc """
  Whether `scope` may open an area: its role holds the area's action. A lapsed
  sign-in does not close it — the page opens read-only, as Settings did — which
  is why the role is asked and not `Ixway.Access.allowed?/2`.
  """
  @spec viewable?(scope :: term(), slug :: String.t()) :: boolean()
  def viewable?(scope, "setup"),
    do: IxwayWeb.AccessPolicy.configure_area?("setup", scope)

  def viewable?(scope, slug) do
    case action(slug) do
      nil ->
        false

      action ->
        Access.allowed?(scope, action) or role_holds?(scope, action)
    end
  end

  defp role_holds?(scope, action) do
    case Access.current(scope) do
      %Scope{} = fresh -> Access.permitted_for?(fresh, action, nil)
      _no_account -> false
    end
  end

  @doc """
  Whether `caller` may open the tab `tab` of the area `slug`. A settings
  area's tabs open with the area; each of Access's tabs has an admission of
  its own, as `IxwayWeb.AccessLive` shows them.
  """
  @spec tab_viewable?(slug :: String.t(), tab :: String.t(), caller :: term()) :: boolean()
  def tab_viewable?("access", tab, caller),
    do: IxwayWeb.AccessPolicy.configure_area?("access", caller) and access_tab?(tab, caller)

  def tab_viewable?(slug, _tab, caller), do: IxwayWeb.AccessPolicy.configure_area?(slug, caller)

  defp access_tab?("credentials", caller), do: IxwayWeb.AccessPolicy.credential_admin?(caller)
  defp access_tab?("secrets", caller), do: IxwayWeb.AccessPolicy.secret_manager?(caller)
  defp access_tab?("security", caller), do: IxwayWeb.AccessPolicy.signin_manager?(caller)

  defp access_tab?("audit", caller),
    do:
      IxwayWeb.AccessPolicy.access_management_read?(caller) and
        Access.org_access_manager?(caller)

  defp access_tab?(_accounts_or_projects, caller),
    do: IxwayWeb.AccessPolicy.access_management_read?(caller)

  @doc """
  The pages whose settings `caller` may read, for Ask's settings tools
  (`Ixway.AskConfiguration`): every area it may open, and for Access, whose
  tabs admit separately, each `"access/<tab>"` it may open. A key on a tab of
  an area listed with tabs is readable only when its tab is listed too.
  """
  @spec readable_pages(caller :: term()) :: [String.t()]
  def readable_pages(caller) do
    areas = IxwayWeb.AccessPolicy.configure_areas(caller)

    tabs =
      for "access" <- areas,
          %{id: tab} <- tabs("access"),
          tab_viewable?("access", tab, caller),
          do: "access/" <> tab

    # Access without a tab it may open lists nothing of Access.
    if tabs == [], do: areas -- ["access"], else: areas ++ tabs
  end

  @doc "Whether `scope` may change what an area holds: its action, with a current sign-in."
  @spec manageable?(scope :: term(), slug :: String.t()) :: boolean()
  def manageable?(scope, slug) do
    case action(slug) do
      nil -> false
      action -> Access.allowed?(scope, action)
    end
  end

  @doc """
  The address of a retired settings section, or of an area.

  The area is the section's own unless `area` names another; `tab=` is
  written only when it is not the area's first.

      iex> IxwayWeb.Configure.path("gateway")
      "/configure/providers"
      iex> IxwayWeb.Configure.path("security")
      "/configure/access?tab=security"
      iex> IxwayWeb.Configure.path("activity")
      "/configure/instance?tab=topology"
      iex> IxwayWeb.Configure.path("gateway", [codex_account: "x"], "pricing")
      "/configure/pricing?codex_account=x"
  """
  @spec path(
          section :: String.t(),
          params :: Enumerable.t(),
          area :: String.t() | nil
        ) :: String.t()
  def path(section, params \\ [], area \\ nil) do
    {slug, tab} = if area, do: {area, nil}, else: section_target(section)
    tab_path(slug, tab, params)
  end

  @doc "The address of a tab of an area (`tab` of `nil` is the area's first)."
  @spec tab_path(slug :: String.t(), tab :: String.t() | nil, params :: Enumerable.t()) ::
          String.t()
  def tab_path(slug, tab, params \\ []) do
    first = tabs(slug) |> List.first() |> then(&(&1 && &1.id))
    query = for {key, value} <- params, not is_nil(value), into: %{}, do: {to_string(key), value}

    # A legacy ?new=backend opens Cloud even though Subscriptions is the first tab.
    subscription_editor? =
      slug == "providers" and tab == "subscriptions" and query["new"] == "backend"

    tab = tab_for(slug, tab)

    query =
      if tab && (tab != first or subscription_editor?),
        do: Map.put(query, "tab", tab),
        else: query

    area_path(slug) <> if(query == %{}, do: "", else: "?" <> Query.encode(query))
  end

  @doc "The address of a setting's own tab (`SettingPresentation`'s area and tab)."
  @spec setting_path(
          setting :: %{
            required(:area) => String.t(),
            required(:tab) => String.t() | nil,
            optional(atom()) => term()
          }
        ) :: String.t()
  def setting_path(%{area: slug, tab: tab}), do: tab_path(slug, tab)

  @doc "The address of an area."
  @spec area_path(slug :: String.t()) :: String.t()
  def area_path(slug), do: "/configure/" <> slug
end
