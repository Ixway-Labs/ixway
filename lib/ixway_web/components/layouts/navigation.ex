defmodule IxwayWeb.Layouts.Navigation do
  @moduledoc "Dashboard destinations, groups and sidebar selection for the current reader."

  use IxwayWeb, :verified_routes

  alias Ixway.Query.Filter

  alias IxwayWeb.{
    CacheLive,
    CompositionLive,
    Configure,
    Filters,
    InsightsLive,
    OutputLive,
    RoutingLive,
    SavingsLive,
    SessionLive,
    SpendLive,
    TurnLive
  }

  @doc """
  The product navigation: three spaces, each a list of headings over entries
  (ADR-0212; `docs/design-system.md#where-a-page-goes-and-what-it-shows`).

  A heading with a `nil` title holds the space's landing page and is drawn
  without one. Each entry is one page, and an entry whose `:tabs` is not
  empty stands for a group of pages: `:tabs` lists every page in the group,
  the entry's own page first, and `IxwayWeb.Layouts.page_tabs/1` renders it as the strip under
  each of those pages' headings. Grouping changes no address — every page
  keeps its path, so bookmarks, drills and `via=` origins still land where
  they did. `:lights` names other nav ids the entry stays lit for: an
  off-nav drill landing, or a related workflow.

  An entry's `:label` is the page's own name: the same words as the page's
  heading and its `page_title`, so the link a reader clicked, the tab they
  land in and the heading they read all agree. Rename one and rename all
  three. A tab's label is held to the same rule. The two exceptions are an
  entry that names its group (Work, Efficiency), whose tabs name the pages.

  Configure is not a space: see `configure_headings/0`.
  """
  @spec nav_spaces() :: [space()]
  def nav_spaces do
    [
      %{
        id: :me,
        label: "Personal",
        headings: [
          heading(nil, [
            page(:my_overview, "Overview", ~p"/me", "hero-squares-2x2",
              subject: "Your own activity, spend and tokens",
              reader: :individual
            ),
            page(:workspace, "Workspace", ~p"/workspace", "hero-folder-open",
              subject: "Your projects and credential setup",
              reader: :individual
            )
          ]),
          heading("Work", [
            page(:my_sessions, "Sessions", ~p"/me/sessions", "hero-chat-bubble-left-right",
              subject: "Your sessions",
              reader: :individual
            ),
            page(:my_requests, "Requests", ~p"/me/requests", "hero-list-bullet",
              subject: "Your requests",
              reader: :individual
            ),
            page(:my_outputs, "Outputs", ~p"/me/outputs", "hero-cube",
              subject: "Your outputs",
              reader: :individual
            ),
            page(:my_findings, "Findings", ~p"/me/findings", "hero-flag",
              subject: "Findings about your own work",
              reader: :individual
            )
          ]),
          heading("Build", [
            page(:my_jobs, "Jobs", ~p"/me/jobs", "hero-inbox-arrow-down",
              subject: "Your batch and background jobs",
              reader: :individual
            ),
            page(:my_keys, "Keys & connections", ~p"/me/keys", "hero-key",
              lights: [:keys, :connect],
              subject: "Your keys and client connections",
              reader: :individual
            )
          ])
        ]
      },
      %{
        id: :org,
        label: "Organization",
        headings: [
          heading(nil, [
            page(:overview, "Overview", ~p"/organization", "hero-squares-2x2",
              subject: "Organization adoption and spend at a glance",
              reader: :lead
            )
          ]),
          heading("Observe", [
            page(:workforce, "People", ~p"/workforce", "hero-user-group",
              subject: "Adoption and spend by person and unit",
              reader: :lead
            ),
            page(:sessions, "Sessions", ~p"/sessions", "hero-chat-bubble-left-right",
              lights: [:turns],
              subject: "Agent sessions across the organization",
              reader: :lead
            ),
            group(
              [
                page(:insights, "Purpose", ~p"/insights", "hero-briefcase",
                  subject: "Work by purpose and kind",
                  reader: :lead
                ),
                page(:outputs, "Outputs", ~p"/outputs", "hero-cube",
                  subject: "Outputs the organization's work produced",
                  reader: :lead
                ),
                page(:workload, "Workload", ~p"/workload", "hero-rectangle-stack",
                  subject: "Project backlog and delivery outcomes",
                  reader: :lead
                )
              ],
              "Work"
            ),
            # What the organization's agents carry, call and reach. Composition
            # opens the group; `/agents` redirects to it.
            group(
              [
                page(:composition, "Composition", ~p"/agents/composition", "hero-chart-pie",
                  subject: "Agent request contents by token type",
                  reader: :lead
                ),
                page(:skills, "Skills", ~p"/agents/skills", "hero-academic-cap",
                  subject: "Skills agents load",
                  reader: :lead
                ),
                page(:mcp, "MCP servers", ~p"/agents/mcp-servers", "hero-puzzle-piece",
                  subject: "MCP servers agents call",
                  reader: :lead
                ),
                page(:network, "Network", ~p"/agents/network", "hero-globe-alt",
                  subject: "Network destinations agents reach",
                  reader: :admin
                ),
                page(:applications, "Applications", ~p"/applications", "hero-command-line",
                  subject: "Client applications that send traffic",
                  reader: :lead
                ),
                page(
                  :aibom,
                  "Bill of materials",
                  ~p"/agents/bill-of-materials",
                  "hero-clipboard-document-list",
                  subject: "Inventory of models, tools and servers in use",
                  reader: :admin
                )
              ],
              "Agents",
              "hero-cube-transparent"
            )
          ]),
          heading("Money", [
            group([
              page(:spend, "Spend", ~p"/spend", "hero-banknotes",
                subject: "Paid spend by dimension and over time",
                reader: :finance
              ),
              page(:cache, "Prompt cache", ~p"/cache", "hero-circle-stack",
                subject: "Prompt-cache use and its effect on spend",
                reader: :finance
              ),
              page(:waste, "Waste", ~p"/waste", "hero-exclamation-triangle",
                subject: "Spend that did not have to happen",
                reader: :finance
              ),
              page(:reconcile, "Reconcile", ~p"/spend/reconcile", "hero-scale",
                subject: "Recorded spend against a provider invoice",
                reader: :finance
              )
            ]),
            page(:savings, "Savings", ~p"/savings", "hero-receipt-percent",
              subject: "Savings against the declared baseline",
              reader: :finance
            ),
            group(
              [
                # Lit for the retired Repetition id, which drills and `via=`
                # origins may still name (see `off_nav_pages/0`).
                page(:efficiency, "Findings", ~p"/efficiency", "hero-light-bulb",
                  lights: [:repetition],
                  subject: "Findings and their avoidable exposure",
                  reader: :lead
                ),
                page(:debt, "Recurring work", ~p"/inference-debt", "hero-arrow-trending-down",
                  subject: "Repeated inference that could be retired",
                  reader: :lead
                ),
                page(:library, "Library", ~p"/efficiency/library", "hero-book-open",
                  subject: "Definitions of each finding",
                  reader: :lead
                )
              ],
              "Efficiency"
            )
          ])
        ]
      },
      %{
        id: :gateway,
        label: "Gateway",
        headings: [
          heading(nil, [
            page(:gateway_overview, "Gateway overview", ~p"/gateway", "hero-square-3-stack-3d",
              lights: [:traffic, :performance],
              subject: "Gateway performance and live traffic",
              reader: :operator
            ),
            page(:routing, "Routing", ~p"/routing", "hero-map",
              lights: [:cfg_routing],
              subject: "Recorded routing decisions",
              reader: :operator
            ),
            page(:requests, "Requests", ~p"/requests", "hero-list-bullet",
              lights: [:tail],
              subject: "Individual requests through the gateway",
              reader: :operator
            ),
            page(:queue, "Jobs", ~p"/gateway/queue", "hero-inbox-stack",
              subject: "Batch and background job queue",
              reader: :operator
            ),
            group([
              area_page(Configure.area("providers")),
              page(:backends, "Providers", ~p"/fleet", "hero-server-stack",
                subject: "Backend health and load",
                reader: :operator
              )
            ]),
            area_page(Configure.area("optimization"))
          ])
        ]
      }
    ]
  end

  @doc """
  Configure's sidebar: the areas of `IxwayWeb.Configure` under their
  headings. Not a space — it is reached from the sidebar's bottom, and its
  entries are never in the switcher.
  """
  @spec configure_headings() :: [heading()]
  def configure_headings do
    Configure.sidebar_areas()
    |> Enum.chunk_by(& &1.heading)
    |> Enum.map(fn [%{heading: title} | _] = areas ->
      heading(title, Enum.map(areas, &area_page/1))
    end)
  end

  defp area_page(area),
    do:
      page(area.id, area.label, Configure.area_path(area.slug), area.icon,
        lights: configure_lights(area.id),
        subject: area.subject,
        reader: area.reader
      )

  # Ids that stay lit under a Configure entry: the retired Settings page, the
  # old access page, and Price approvals.
  defp configure_lights(:cfg_pricing), do: [:billing]
  defp configure_lights(:cfg_access), do: [:access]
  defp configure_lights(:cfg_instance), do: [:settings]
  defp configure_lights(_id), do: []

  @typedoc """
  A view's primary reader (`docs/architecture.md`, "Purpose and audiences", and the
  demo walkthroughs in `docs/demo.md`): the engineer reading their own work,
  a leader of a unit, project or the organization, finance, the platform
  operator, and the owner or security administrator who manages people and
  access.
  """
  @type reader :: :individual | :lead | :finance | :operator | :admin

  @typedoc """
  One page the navigation reaches; `:tabs` is its group, or `[]`.

  `:subject` (what the view is about, a short noun phrase) and `:reader` (its
  primary reader) are metadata for authors and reviewers: one subject has one
  home. They are never drawn, and they decide nothing about admission,
  authorization, routing or what the sidebar shows.
  """
  @type nav_entry :: %{
          id: atom(),
          label: String.t(),
          path: String.t(),
          icon: String.t(),
          tabs: [nav_entry()],
          lights: [atom()],
          subject: String.t(),
          reader: reader()
        }

  @typedoc "A heading over entries; a `nil` title is the space's landing page."
  @type heading :: %{title: String.t() | nil, entries: [nav_entry()]}

  @typedoc "One space of the switcher."
  @type space :: %{id: :me | :org | :gateway, label: String.t(), headings: [heading()]}

  # Pages a link may still name as an origin (`via=`) that have no entry of
  # their own: drill landings, the header tools, the retired Settings address
  # and owner workflows outside the sidebar.
  #
  # Turns and Price approvals are views of their own with no sidebar entry:
  # Turns is reached from Sessions, which stays lit for it, and Price
  # approvals from Model Pricing. The aliases (`:traffic`,
  # `:performance`, `:tail`, `:settings`, `:repetition`) land on a page that
  # has an entry, and carry that page's subject and reader.
  defp off_nav_pages do
    [
      page(:traffic, "Gateway overview", ~p"/gateway", "hero-square-3-stack-3d",
        subject: "Gateway performance and live traffic",
        reader: :operator
      ),
      page(:performance, "Gateway overview", ~p"/gateway", "hero-square-3-stack-3d",
        subject: "Gateway performance and live traffic",
        reader: :operator
      ),
      page(:turns, "Turns", ~p"/turns", "hero-queue-list",
        subject: "Labeled turns, one row each",
        reader: :lead
      ),
      page(:tail, "Requests", ~p"/requests?mode=live", "hero-signal",
        subject: "Individual requests through the gateway",
        reader: :operator
      ),
      page(:billing, "Price approvals", ~p"/billing", "hero-document-check",
        subject: "Route price proposals awaiting review and approval",
        reader: :finance
      ),
      page(:explore, "Data Explorer", ~p"/explore", "hero-chart-bar",
        subject: "Ad hoc queries over recorded traffic",
        reader: :lead
      ),
      page(:views, "Saved views", ~p"/views", "hero-bookmark",
        subject: "Views a reader saved",
        reader: :individual
      ),
      page(:dashboards, "Dashboards", ~p"/dashboards", "hero-rectangle-group",
        subject: "Dashboards of saved queries",
        reader: :lead
      ),
      page(:ask, "Ask", ~p"/ask", "hero-chat-bubble-left-ellipsis",
        subject: "Questions answered from recorded data",
        reader: :individual
      ),
      page(:settings, "Settings", ~p"/configure", "hero-cog-6-tooth",
        subject: "Outstanding setup for routing, pricing and reporting",
        reader: :operator
      ),
      # Repetition is Recurring work's Repeats method now; a drill to it (Waste's
      # pointer) and an old `via=repetition` land there.
      page(:repetition, "Recurring work", ~p"/inference-debt?method=repeats", "hero-arrow-path",
        subject: "Repeated inference that could be retired",
        reader: :lead
      )
    ]
  end

  @doc """
  The readers a navigation entry may name as its primary reader; see the
  `t:reader/0` type.
  """
  @spec readers() :: [reader()]
  def readers, do: [:individual, :lead, :finance, :operator, :admin]

  @doc """
  The off-nav pages: routed views and aliases a link may name that have no
  sidebar entry (Turns, Price approvals, the header tools, retired ids).
  Each carries a subject and reader like any entry.
  """
  @spec off_nav() :: [nav_entry()]
  def off_nav, do: off_nav_pages()

  @doc """
  Every page the navigation reaches, sidebar entries and tabs alike, flat,
  then the off-nav pages a link may still name.

  `IxwayWeb.Filters` and `IxwayWeb.Drill` read this as the closed set of
  view ids a drill may target or name as its origin (`via=`), so an entry's
  `:id` is a contract, not a label. A page behind a tab is as much a
  destination as one with a sidebar entry of its own.
  """
  @spec nav_pages() :: [nav_entry()]
  def nav_pages do
    entries =
      for space <- nav_spaces(),
          entry <- space_entries(space),
          do: entry

    configure = for heading <- configure_headings(), entry <- heading.entries, do: entry

    pages =
      for entry <- entries ++ configure,
          page <- if(entry.tabs == [], do: [entry], else: entry.tabs),
          do: page

    pages ++ off_nav_pages()
  end

  @doc """
  The space a nav id belongs to: `:me`, `:org`, `:gateway`, `:configure`, or
  `nil` for an id no entry lights (a header tool, an account page).
  """
  @spec space_of(id :: atom() | nil) :: :me | :org | :gateway | :configure | nil
  def space_of(nil), do: nil

  def space_of(id) do
    Enum.find_value(nav_spaces(), fn space ->
      if Enum.any?(space_entries(space), &lights?(&1, id)), do: space.id
    end) ||
      if Enum.any?(configure_headings(), fn h -> Enum.any?(h.entries, &lights?(&1, id)) end),
        do: :configure
  end

  @doc """
  The nav id of the sidebar entry lit for `id`: `id` itself when it is an
  entry or a tab, the entry whose `:lights` names it otherwise, or `id`
  unchanged when nothing lights it.
  """
  @spec entry_lighting(id :: atom()) :: atom()
  def entry_lighting(id) do
    entries =
      for(space <- nav_spaces(), entry <- space_entries(space), do: entry) ++
        for heading <- configure_headings(), entry <- heading.entries, do: entry

    cond do
      Enum.any?(nav_pages(), &(&1.id == id and &1 not in off_nav_pages())) -> id
      entry = Enum.find(entries, &(id in &1.lights)) -> entry.id
      true -> id
    end
  end

  defp lights?(entry, id),
    do: entry.id == id or id in entry.lights or Enum.any?(entry.tabs, &(&1.id == id))

  defp space_entries(%{headings: headings}), do: Enum.flat_map(headings, & &1.entries)

  @doc "Locates the sidebar group that contains the given tab."
  @spec group_of(id :: atom() | nil) :: nav_entry() | nil
  def group_of(id) do
    Enum.find_value(nav_spaces(), fn space ->
      Enum.find(space_entries(space), fn entry -> Enum.any?(entry.tabs, &(&1.id == id)) end)
    end)
  end

  defp page(id, label, path, icon, opts) do
    %{
      id: id,
      label: label,
      path: path,
      icon: icon,
      tabs: [],
      lights: opts[:lights] || [],
      subject: Keyword.fetch!(opts, :subject),
      reader: Keyword.fetch!(opts, :reader)
    }
  end

  defp heading(title, entries), do: %{title: title, entries: entries}

  # A group's sidebar entry is its first page, standing for all of them,
  # under the group's own name when that is not the first page's.
  defp group([first | _rest] = pages, label \\ nil, icon \\ nil),
    do: %{first | tabs: pages, label: label || first.label, icon: icon || first.icon}

  # The spaces this reader is offered, each trimmed to the entries they are
  # admitted to. An entry whose tabs are partly admitted keeps those tabs; a
  # heading or space left empty is dropped (ADR-0214).
  @doc "Drops unreachable pages, headings and spaces using the render’s admission snapshot."
  @spec permitted_spaces(admission :: map()) :: [space()]
  def permitted_spaces(admission) do
    for space <- nav_spaces(),
        headings = permitted_headings(space.headings, admission),
        headings != [],
        do: %{space | headings: headings}
  end

  defp permitted_headings(headings, admission) do
    for heading <- headings,
        entries = Enum.flat_map(heading.entries, &permitted_entry(&1, admission)),
        entries != [],
        do: %{heading | entries: entries}
  end

  defp permitted_entry(%{tabs: []} = entry, admission),
    do: if(IxwayWeb.AccessPolicy.nav_entry?(admission, entry.id), do: [entry], else: [])

  defp permitted_entry(%{tabs: tabs} = entry, admission) do
    case Enum.filter(tabs, &IxwayWeb.AccessPolicy.nav_entry?(admission, &1.id)) do
      [] -> []
      [first | _] = kept -> [%{entry | tabs: kept, path: first.path}]
    end
  end

  # Only work-repository context travels with sidebar links. Project this once
  # so an ordinary window change leaves the mounted navigation untouched.
  @doc "Projects the work repository context that follows sidebar navigation."
  @spec sidebar_filter(filter :: Filter.t() | nil) :: Filter.t() | nil
  def sidebar_filter(nil), do: nil

  def sidebar_filter(filter) do
    case Enum.filter(Filter.clauses(filter), fn {field, _, _} -> field == :work_repository end) do
      [] ->
        nil

      clauses ->
        Enum.reduce(
          clauses,
          %{Filter.new(filter.entity) | time_range: filter.time_range},
          &Filter.put(&2, &1)
        )
    end
  end

  @doc "Carries only the origin filters understood by the destination tab."
  @spec tab_href(tab :: nav_entry(), filter :: Filter.t() | nil, active :: atom()) :: String.t()
  def tab_href(tab, nil, _active), do: tab.path

  def tab_href(tab, %Filter{} = filter, active) do
    case tab_reads(tab.id) do
      {:filter, {_dims, opts} = spec} ->
        carried = Filters.carry(filter, spec, origin_opts(active))
        Filters.link(tab.path, carried, Keyword.take(opts, [:default_window]))

      :calendar_month ->
        if Filters.calendar_month?(filter.time_range),
          do: Filters.link(tab.path, %Filter{time_range: filter.time_range}),
          else: tab.path

      :nothing ->
        tab.path
    end
  end

  defp origin_opts(active) do
    case tab_reads(active) do
      {:filter, {_dims, opts}} -> opts
      _no_filter -> []
    end
  end

  # What a link can tell each grouped page: its filter vocabulary, read from
  # the page so a dimension it adds is carried without a second list here; a
  # calendar month, for the reconciliation's billing period; or nothing.
  defp tab_reads(:overview), do: {:filter, IxwayWeb.OverviewLive.filter_spec()}
  defp tab_reads(:requests), do: {:filter, IxwayWeb.RequestLive.Index.filter_spec()}
  defp tab_reads(:workforce), do: {:filter, IxwayWeb.WorkforceLive.filter_spec()}
  defp tab_reads(:waste), do: {:filter, IxwayWeb.WasteLive.filter_spec()}
  defp tab_reads(:debt), do: {:filter, IxwayWeb.InferenceDebtLive.filter_spec()}
  defp tab_reads(:sessions), do: {:filter, SessionLive.Index.filter_spec()}
  defp tab_reads(:turns), do: {:filter, TurnLive.Index.filter_spec()}
  defp tab_reads(:outputs), do: {:filter, OutputLive.Index.filter_spec()}
  defp tab_reads(:insights), do: {:filter, InsightsLive.filter_spec()}
  defp tab_reads(:composition), do: {:filter, CompositionLive.filter_spec()}
  defp tab_reads(:mcp), do: {:filter, IxwayWeb.MCPLive.filter_spec()}
  defp tab_reads(:network), do: {:filter, IxwayWeb.NetworkLive.filter_spec()}
  defp tab_reads(:skills), do: {:filter, IxwayWeb.SkillsLive.filter_spec()}
  defp tab_reads(:aibom), do: {:filter, IxwayWeb.AIBOMLive.filter_spec()}
  defp tab_reads(:routing), do: {:filter, RoutingLive.filter_spec()}
  defp tab_reads(:spend), do: {:filter, SpendLive.filter_spec()}
  defp tab_reads(:cache), do: {:filter, CacheLive.filter_spec()}
  defp tab_reads(:savings), do: {:filter, SavingsLive.filter_spec()}
  defp tab_reads(:reconcile), do: :calendar_month
  defp tab_reads(_applications_traffic_or_billing), do: :nothing
end
