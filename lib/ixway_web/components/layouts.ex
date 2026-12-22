defmodule IxwayWeb.Layouts do
  @moduledoc """
  The application shell: the root HTML skeleton, the signed-in dashboard
  frame, and the product navigation every page renders inside.
  """
  use IxwayWeb, :html

  alias Ixway.Query.Filter

  alias IxwayWeb.Configure
  alias IxwayWeb.Layouts.Navigation

  embed_templates "layouts/*"

  @doc """
  The application shell.

  Two shapes behind one function. Signed in, it is the dashboard: a persistent
  sidebar over a scrolling content column. Signed out, it is a centred card,
  because a login page framed by navigation the visitor cannot use is worse
  than no frame at all.

  The sidebar is a daisyUI `drawer` in `lg:drawer-open`, which means it is
  permanent on wide screens and a CSS-toggled overlay on narrow ones with **no
  JavaScript** — the checkbox is the state. That matters here beyond taste: the
  endpoint ships a strict `default-src 'self'` CSP, so every byte of behaviour
  has to be either server-rendered or bundled.

  ## Examples

      <Layouts.app shell={@dashboard_shell} jumon={@jumon} tayori={@tayori} flash={@flash} current_scope={@current_scope} active={:overview}>
        <h1>Content</h1>
      </Layouts.app>

  """
  attr :shell, :map,
    required: true,
    doc: "the session's dashboard_shell, or NavState.shell(current_scope) on standalone pages"

  attr :jumon, :any, default: nil
  attr :tayori, :any, default: nil

  attr :flash, :map, required: true, doc: "the map of flash messages"

  attr :current_scope, :map,
    default: nil,
    doc: "the current [scope](https://phoenix.hexdocs.pm/scopes.html)"

  attr :active, :atom, default: nil, doc: "which nav entry to mark current"

  attr :filter, Filter, default: nil, doc: "work context carried through dashboard navigation"

  attr :via, :atom,
    default: nil,
    doc:
      "the nav id an entity page was reached from (`IxwayWeb.Drill.origin/3`); it, not `active`, stays lit and picks the space"

  attr :from, :atom,
    default: nil,
    doc: "the space Configure's *Back* returns to (`IxwayWeb.NavState`)"

  slot :inner_block, required: true

  @spec app(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def app(%{current_scope: nil} = assigns) do
    ~H"""
    <main class="ix-canvas flex min-h-dvh flex-col items-center justify-center px-4 py-12">
      <div class="grid w-full justify-items-center gap-6">
        <.link href={~p"/"} id="auth-brand">
          <IxwayWeb.Logo.lockup_stacked />
        </.link>
        {render_slot(@inner_block)}
      </div>
      <div class="mt-10 flex items-center gap-4">
        <.theme_toggle />
        <.source_link />
      </div>
    </main>

    <.flash_group flash={@flash} />
    """
  end

  # Signed-in pages outside the dashboard live session (such as reauthentication)
  # can use the same layout without mounting its live tools.
  def app(%{shell: nil} = assigns) do
    app(assign(assigns, :shell, IxwayWeb.NavState.shell(assigns.current_scope)))
  end

  def app(assigns) do
    ~H"""
    <%!--
      The first thing a keyboard reaches on every page, and invisible until it
      is: without it, each page begins with every link in the sidebar.
    --%>
    <a
      id="skip-to-content"
      href="#main-content"
      class="sr-only focus:not-sr-only focus:fixed focus:left-4 focus:top-3 focus:z-50 focus:rounded-field focus:bg-base-100 focus:px-3 focus:py-2 focus:text-sm focus:font-medium focus:shadow-lg focus:outline-2 focus:outline-primary"
    >
      Skip to content
    </a>

    <div class="drawer lg:drawer-open">
      <%!--
        The drawer's state. Out of the tab order because the button below is
        the control a keyboard uses; this is only what the CSS reads.
      --%>
      <input id="nav-drawer" type="checkbox" class="drawer-toggle" tabindex="-1" aria-hidden="true" />

      <div id="page-column" class="drawer-content flex min-h-dvh flex-col bg-base-200">
        <.dashboard_header
          current_scope={@current_scope}
          active={@active}
          via={@via}
          shell={@shell}
          search_label={search_label(@jumon)}
          tayori={IxwayWeb.NewsBell.messages(@tayori)}
        />

        <Jumon.Components.command_palette
          :if={@jumon}
          id="platform-commands"
          jumon={@jumon}
          placeholder={
            if IxwayWeb.Commands.offers_ask?(@jumon), do: "Search or ask a question…", else: "Search…"
          }
        >
          <:icon :let={name}><.icon name={name} class="size-4" /></:icon>
        </Jumon.Components.command_palette>
        <Tayori.Components.news_panel
          :if={@tayori}
          tayori={IxwayWeb.NewsBell.messages(@tayori)}
          phx-remove={JS.transition("ix-news-leaving", time: 200)}
        />

        <main
          id="main-content"
          tabindex="-1"
          class="flex-1 px-4 py-6 outline-none lg:px-6"
          data-analytics-feature={Ixway.PlatformAnalytics.feature(@active)}
          data-analytics-enabled={to_string(Ixway.PlatformAnalytics.Policy.enabled?())}
          data-analytics-opt-out={to_string(@current_scope.user.usage_analytics_opt_out)}
        >
          <.welcome
            :if={Phoenix.Flash.get(@flash, :first_login) == "welcome"}
            scope={@current_scope}
            areas={@shell.admission.areas}
          />
          <div class="w-full space-y-6">
            {render_slot(@inner_block)}
          </div>
        </main>
      </div>

      <%!-- The mobile drawer covers page controls. Their popovers (an (i), a
        row's ⋯ menu) render in the top layer, above the sidebar and drawer. --%>
      <.live_component
        module={IxwayWeb.DashboardSidebar}
        id="dashboard-navigation"
        current_scope={@current_scope}
        active={@active}
        via={@via}
        from={@from}
        admission={@shell.admission}
        mode={@shell.mode}
        last_space={@shell[:last_space]}
        management_portal_url={@shell.portal_url}
        filter={Navigation.sidebar_filter(@filter)}
      />
    </div>

    <.feedback_dialog diagnostics?={Map.has_key?(@shell, :last_space)} />
    <.flash_group flash={@flash} />
    """
  end

  # Keep the page slot outside these components. A page-only update then
  # skips both landmarks as well as the command palette and its action data.
  defp dashboard_header(assigns) do
    ~H"""
    <header
      id="top-bar"
      data-dashboard-landmark
      class="sticky top-0 z-30 flex min-h-13 flex-wrap items-center gap-x-1 gap-y-2 border-b border-base-300 bg-base-100/90 px-4 py-2 backdrop-blur sm:h-13 sm:flex-nowrap sm:gap-1 sm:py-0 lg:px-6"
    >
      <%!--
        A real button rather than a `<label for>`, which is not focusable:
        clicking the checkbox is what the label did, and moving focus into
        the opened sidebar is what a keyboard needs next.
      --%>
      <button
        id="nav-open"
        data-header-tip="Open navigation"
        type="button"
        class="btn btn-square btn-ghost btn-sm lg:hidden"
        aria-label="Open navigation"
        aria-controls="nav-sidebar"
        phx-click={JS.dispatch("click", to: "#nav-drawer") |> JS.focus_first(to: "#nav-sidebar")}
      >
        <.icon name="hero-bars-3" class="size-5" />
      </button>

      <%!--
        No page title here on purpose: every page already carries its own
        heading, and repeating it in the bar said the same word twice
        without adding a way to act on it. The bar is for the controls
        that outlive the page.
      --%>
      <Jumon.Components.command_button
        :if={@search_label}
        for="platform-commands"
        id="search-ask-open"
        data-header-tip={@search_label}
        label={@search_label}
        class="ix-search-trigger btn btn-sm min-w-0 gap-2"
        aria-label={@search_label}
      >
        <.icon name="hero-magnifying-glass" class="size-5 shrink-0" />
        <span class="hidden xl:inline">{@search_label}</span>
        <%!--
          The palette's bundle rewrites `data-jumon-keys` for the reader's
          platform (⌘ K on Apple devices, Ctrl K elsewhere); Ctrl K is what a
          page shows before it runs. Ignored so a patch keeps its rewrite.
        --%>
        <span
          id="search-ask-keys"
          phx-update="ignore"
          class="hidden xl:inline font-mono text-xs"
          data-jumon-keys="mod+k"
        ><kbd>Ctrl</kbd><kbd>K</kbd></span>
      </Jumon.Components.command_button>

      <div class="flex-1"></div>

      <.link
        id="explore-open"
        data-header-tip="Data Explorer"
        navigate={~p"/explore"}
        class="ix-header-link btn btn-ghost btn-sm max-xl:btn-square gap-1.5"
        aria-label="Data Explorer"
        aria-current={@active == :explore && "page"}
      >
        <.icon name="hero-chart-bar" class="size-5" />
        <span class="hidden xl:inline">Data Explorer</span>
      </.link>

      <%!--
        The reader's saved views across pages (ADR-0217), with optional
        dashboards available in the same menu.
        The list is the one `SavedViews.Hook` holds for this page process.
      --%>
      <IxwayWeb.SavedViewComponents.header_menu
        header={@shell.views}
        current={@active == :views}
      />

      <.live_component
        :if={@tayori}
        module={IxwayWeb.NewsBell}
        id="notifications-bell"
        tayori={@tayori}
        scope={@current_scope}
        archive={@active == :news}
        settings?={space_of(@active) == :configure}
      />

      <.link
        id="docs-open"
        data-header-tip="Docs"
        navigate={~p"/docs"}
        class="ix-header-link btn btn-ghost btn-sm max-xl:btn-square gap-1.5"
        aria-label="Docs"
        aria-current={@active in [:docs, :api_docs] && "page"}
      >
        <.icon name="hero-book-open" class="size-5" />
        <span class="hidden xl:inline">Docs</span>
      </.link>
      <.account_controls
        user={@current_scope.user}
        admission={@shell.admission}
        mode={@shell.mode}
        last_space={@shell[:last_space]}
        live_nav={Map.has_key?(@shell, :last_space)}
        active={@active}
        via={@via}
      />
    </header>
    """
  end

  defp search_label(nil), do: nil

  defp search_label(palette),
    do: if(IxwayWeb.Commands.offers_ask?(palette), do: "Search / Ask", else: "Search")

  defp account_controls(assigns) do
    assigns = assign(assigns, :spaces, Navigation.permitted_spaces(assigns.admission))

    ~H"""
    <.user_menu
      email={@user.email}
      role={@user.role}
      mode={@mode}
      spaces={@spaces}
      home={IxwayWeb.AccessPolicy.home_space(@user.home_space, @admission)}
      current={@active == :account_settings}
      live_nav={@live_nav}
      space={
        current_space(@active, @via, @spaces) ||
          fallback_space(@last_space, @user, @spaces, @admission)
      }
      account_id={@user.id}
    />
    """
  end

  @doc false
  @spec sidebar_drawer(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def sidebar_drawer(assigns) do
    ~H"""
    <div id={@id} class="drawer-side z-40 lg:z-0">
      <label for="nav-drawer" class="drawer-overlay" aria-hidden="true"></label>
      <.dashboard_sidebar
        current_scope={@current_scope}
        active={@active}
        via={@via}
        from={@from}
        admission={@admission}
        mode={@mode}
        last_space={@last_space}
        management_portal_url={@management_portal_url}
        setup_complete?={@setup_complete?}
        filter={@filter}
      />
    </div>
    """
  end

  defp dashboard_sidebar(assigns) do
    spaces = Navigation.permitted_spaces(assigns.admission)
    page_space = current_space(assigns.active, assigns.via, spaces)

    space =
      page_space ||
        fallback_space(assigns.last_space, assigns.current_scope.user, spaces, assigns.admission)

    assigns =
      assign(assigns,
        page_space: page_space,
        lit: assigns.via || assigns.active,
        space: space,
        spaces: spaces,
        areas: Enum.filter(Configure.areas(), &(&1.slug in assigns.admission.areas)),
        back: back_space(space, assigns.from, spaces)
      )

    ~H"""
    <nav
      id="nav-sidebar"
      data-account={@current_scope.user.id}
      data-page-space={@page_space in [:org, :gateway, :me] && @page_space}
      data-dashboard-landmark
      aria-label="Main"
      class="ix-nav min-h-dvh"
    >
      <div class="flex items-center justify-between gap-2">
        <.brand />
        <button
          id="nav-close"
          type="button"
          class="btn btn-square btn-ghost btn-sm lg:hidden"
          aria-label="Close navigation"
          phx-click={JS.dispatch("click", to: "#nav-drawer") |> JS.focus(to: "#nav-open")}
        >
          <.icon name="hero-x-mark" class="size-5" />
        </button>
      </div>

      <.space_switcher
        :if={@mode == :space and length(@spaces) > 1}
        spaces={@spaces}
        current={@space}
      />

      <%= cond do %>
        <% @space == :configure -> %>
          <.configure_nav
            setup_complete?={@setup_complete?}
            areas={@areas}
            active={@lit}
            back={@back}
            spaces={@spaces}
          />
        <% @mode == :all -> %>
          <.all_spaces
            account_id={@current_scope.user.id}
            spaces={@spaces}
            current={@space}
            active={@lit}
            filter={@filter}
          />
        <% true -> %>
          <.space_nav
            space={Enum.find(@spaces, &(&1.id == @space))}
            active={@lit}
            filter={@filter}
          />
      <% end %>

      <div class="mt-auto flex flex-wrap items-center">
        <a
          :if={@space == :configure}
          id="settings-release-version"
          href={Ixway.ReleaseVersion.changelog_url()}
          target="_blank"
          rel="noopener noreferrer"
          class="block w-fit px-3 py-2 text-xs text-muted hover:underline focus-visible:underline"
          aria-label={"Ixway v#{Ixway.ReleaseVersion.current()} changelog on GitHub"}
        >
          v{Ixway.ReleaseVersion.current()}
        </a>
        <.source_link class="block w-fit px-3 py-2" />
      </div>
      <div id="nav-account" class="border-t border-base-300 pt-2">
        <div class="contents" data-shell-remount>
          <IxwayWeb.Extensions.slot slot={:navigation} current_scope={@current_scope} />
        </div>
        <ul :if={@management_portal_url} class="menu w-full gap-0.5 p-0" role="list">
          <li>
            <.link
              id="nav-management-portal"
              href={@management_portal_url}
              rel="noreferrer"
              referrerpolicy="no-referrer"
            >
              <.icon name="hero-building-office" class="size-4 shrink-0" />
              <span class="flex-1 truncate">Organization portal</span>
            </.link>
          </li>
        </ul>
        <ul class="menu w-full gap-0.5 p-0" role="list">
          <li>
            <button
              id="feedback-open"
              class="ix-nav-action"
              type="button"
              aria-haspopup="dialog"
              aria-controls="feedback-dialog"
              phx-click={JS.dispatch("ixway:feedback-open", to: "#feedback-ui")}
            >
              <.icon name="hero-chat-bubble-left-ellipsis" class="size-4 shrink-0" />
              Feedback and bugs
            </button>
          </li>
          <li :if={@areas != []}>
            <.link
              id="nav-configure"
              navigate={configure_href(first_area(@areas), @space, @back)}
              aria-current={@space == :configure && "page"}
              class={@space == :configure && "menu-active"}
            >
              <.icon name="hero-cog-6-tooth" class="size-4 shrink-0" />
              <span class="flex-1 truncate">Settings</span>
            </.link>
          </li>
        </ul>
      </div>
    </nav>
    """
  end

  defp current_space(active, via, spaces),
    do:
      permitted_space(space_of(via || active), spaces) ||
        permitted_space(space_of(active), spaces)

  defp fallback_space(last, user, spaces, admission) do
    permitted_space(last, spaces) || IxwayWeb.AccessPolicy.home_space(user.home_space, admission)
  end

  defp welcome(assigns) do
    direction =
      case Ixway.Extensions.setup_flow() do
        nil -> welcome_direction(assigns.areas)
        module -> module.welcome(assigns.scope)
      end

    assigns = assign(assigns, :direction, direction)

    ~H"""
    <IxwayWeb.DashboardComponents.editor_surface
      id="first-login-welcome"
      title={@direction.title}
      narrow
      cancel_label="Dismiss"
      cancel={JS.push("lv:clear-flash", value: %{key: "first_login"})}
    >
      <p class="mb-4">{@direction.detail}</p>
      <.link navigate={@direction.path} class="btn btn-primary">{@direction.action}</.link>
    </IxwayWeb.DashboardComponents.editor_surface>
    """
  end

  defp welcome_direction(areas) do
    if "providers" in areas do
      %{
        title: "Welcome to Ixway",
        detail: "Connect a provider, create a client key, and send your first request.",
        path: Configure.tab_path("providers", "cloud", new: "provider"),
        action: "Connect a provider"
      }
    else
      %{
        title: "Welcome to Ixway",
        detail: "Open your workspace to see the projects and activity available to you.",
        path: "/workspace",
        action: "Open workspace"
      }
    end
  end

  attr :diagnostics?, :boolean, required: true

  defp feedback_dialog(assigns) do
    assigns = assign(assigns, :destination, Ixway.Feedback.destination())

    ~H"""
    <div
      id="feedback-ui"
      data-version={Ixway.ReleaseVersion.current()}
      data-sends={to_string(@destination != nil)}
      data-diagnostics={to_string(@diagnostics?)}
      phx-hook="Feedback"
      phx-update="ignore"
    >
      <dialog
        id="feedback-dialog"
        aria-labelledby="feedback-title"
        class="ix-dialog m-auto w-[calc(100%-2rem)]! max-w-lg p-5 text-base-content backdrop:bg-black/50"
      >
        <h2 id="feedback-title" class="ix-dialog-title">Feedback and bugs</h2>
        <form method="dialog" class="mt-4 space-y-4">
          <div class="grid gap-1">
            <label for="feedback-type">Submission type</label>
            <IxwayWeb.Controls.picker
              id="feedback-type"
              name="type"
              options={[
                {"Bug report", "bug"},
                {"Suggestion", "suggestion"},
                {"Other feedback", "other"}
              ]}
              placeholder="Choose a type"
              required
            />
          </div>
          <label class="grid gap-1">
            Details <textarea
              name="details"
              class="textarea w-full"
              rows="5"
              maxlength={Ixway.Feedback.max_details()}
              required
            ></textarea>
          </label>
          <p :if={@destination} class="text-xs text-muted">
            Sent to {@destination} through this instance. Don't include keys, prompts or other secrets.
          </p>
          <p :if={!@destination} class="text-xs text-muted">
            This instance doesn't send feedback. Copy the report and paste it into an issue.
          </p>
          <details id="feedback-preview" class="text-xs text-muted">
            <summary class="w-fit cursor-pointer">Preview submission JSON</summary>
            <pre
              class="mt-2 max-h-52 overflow-auto whitespace-pre-wrap break-all rounded-box bg-base-200 p-3"
              aria-label="Submission JSON"
            ><code></code></pre>
          </details>
          <p id="feedback-error" role="alert" class="text-sm text-error" hidden></p>
          <div class="flex justify-end gap-2">
            <button type="submit" value="cancel" formnovalidate class="btn btn-sm">Cancel</button>
            <button
              type="submit"
              value="copy"
              data-feedback-copy
              hidden={@destination != nil}
              class={["btn btn-sm", !@destination && "btn-primary"]}
            >
              Copy report
            </button>
            <button :if={@destination} type="submit" value="submit" class="btn btn-primary btn-sm">
              Submit
            </button>
          </div>
        </form>
      </dialog>
      <ix-toast hidden id="feedback-success" role="status" class="toast toast-bottom toast-end z-50">
        <div class="ix-flash ix-flash-info" data-feedback-toast>Thanks for your feedback.</div>
      </ix-toast>
    </div>
    """
  end

  # The sidebar space switcher. Plain links to each space's landing page, not
  # ARIA tabs, for the same reason the page tab strip is not a tablist.
  attr :spaces, :list, required: true
  attr :current, :atom, default: nil

  defp space_switcher(assigns) do
    current = Enum.find(assigns.spaces, &(&1.id == assigns.current))
    assigns = assign(assigns, :label, if(current, do: current.label, else: "Select space"))

    ~H"""
    <details
      id="space-switcher"
      class="dropdown ix-space-switcher w-full"
      phx-click-away={JS.dispatch("ixway:close-menu")}
      phx-window-keydown={JS.dispatch("ixway:close-menu")}
      phx-key="Escape"
    >
      <summary
        class="btn btn-sm w-full justify-between list-none"
        aria-label={"Choose space: #{@label}"}
      >
        {@label}<.icon name="hero-chevron-down-micro" class="size-4" />
      </summary>
      <nav
        aria-label="Spaces"
        class="dropdown-content z-30 mt-1 w-full rounded-box border border-base-300 bg-base-100 p-1"
      >
        <.link
          :for={space <- @spaces}
          id={"space-#{space.id}"}
          navigate={space_landing(space)}
          phx-click={JS.dispatch("ixway:close-menu", to: "#space-switcher")}
          aria-current={space.id == @current && "location"}
        >
          {space.label}
        </.link>
      </nav>
    </details>
    """
  end

  # The current space's entries under their headings. The first heading has
  # no title: it holds the landing page.
  attr :space, :map, required: true
  attr :active, :atom, default: nil
  attr :filter, Filter, default: nil

  defp space_nav(assigns) do
    ~H"""
    <.space_home space={@space} active={@active} label="Home" />
    <.nav_heading
      :for={heading <- sidebar_headings(@space)}
      space={@space}
      heading={heading}
      active={@active}
      filter={@filter}
    />
    """
  end

  @overview_ids [:my_overview, :overview, :gateway_overview]

  defp sidebar_headings(space) do
    for heading <- space.headings,
        entries = Enum.reject(heading.entries, &(&1.id in @overview_ids)),
        entries != [],
        do: %{heading | entries: entries}
  end

  attr :space, :map, required: true
  attr :active, :atom, default: nil

  attr :label, :string, default: nil

  defp space_home(assigns) do
    current = assigns.active in @overview_ids and space_of(assigns.active) == assigns.space.id
    assigns = assign(assigns, :current, current)

    ~H"""
    <.link
      id={"nav-home-#{@space.id}"}
      navigate={space_landing(@space)}
      data-open-disclosure={is_nil(@label) && "nav-space-#{@space.id}"}
      aria-current={@current && "page"}
      class="ix-nav-space-title rounded-field"
    >
      {@label || @space.label}
    </.link>
    """
  end

  attr :space, :map, required: true
  attr :heading, :map, required: true
  attr :active, :atom, default: nil
  attr :filter, Filter, default: nil

  defp nav_heading(%{heading: %{title: nil}} = assigns) do
    ~H"""
    <ul
      id={"nav-landing-#{@space.id}"}
      class="menu w-full gap-0.5 p-0"
      role="list"
      aria-label={@space.label}
    >
      <.nav_link :for={entry <- @heading.entries} entry={entry} active={@active} filter={@filter} />
    </ul>
    """
  end

  defp nav_heading(assigns) do
    ~H"""
    <.nav_group
      id={"nav-section-#{section_id(@heading.title)}"}
      title={@heading.title}
    >
      <.nav_link :for={entry <- @heading.entries} entry={entry} active={@active} filter={@filter} />
    </.nav_group>
    """
  end

  # One space is expanded at a time. A collapsed space still exposes its
  # current entry, so navigation never hides where the reader is.
  attr :spaces, :list, required: true
  attr :current, :atom, default: nil
  attr :account_id, :string, required: true
  attr :active, :atom, default: nil
  attr :filter, Filter, default: nil

  defp all_spaces(assigns) do
    ~H"""
    <div
      :for={space <- @spaces}
      class="ix-nav-space grid grid-cols-[minmax(0,1fr)_auto]"
    >
      <.space_home space={space} active={@active} />
      <details
        id={"nav-space-#{space.id}"}
        class="group/space"
        name={"sidebar:#{@account_id}"}
        data-disclosure-key={"sidebar:#{@account_id}:#{space.id}"}
        data-disclosure-group={"sidebar:#{@account_id}"}
        data-route-disclosure={space.id == @current}
        open={space.id == (@current || :org)}
      >
        <summary
          class="ix-space-toggle list-none"
          aria-label={"Toggle #{space.label} navigation"}
          aria-controls={"nav-space-#{space.id}-links"}
        >
          <.icon
            name="hero-chevron-right-micro"
            class="size-4 motion-safe:transition-transform group-open/space:rotate-90"
          />
        </summary>
      </details>
      <div id={"nav-space-#{space.id}-links"} class="ix-nav-space-links col-span-2">
        <.nav_heading
          :for={heading <- sidebar_headings(space)}
          space={space}
          heading={heading}
          active={@active}
          filter={@filter}
        />
      </div>
    </div>
    """
  end

  # Configure replaces the sidebar body. The way back is the first thing in
  # it, to the space the reader came from.
  attr :areas, :list, required: true
  attr :active, :atom, default: nil
  attr :back, :atom, required: true
  attr :spaces, :list, required: true

  attr :setup_complete?, :boolean, required: true

  defp configure_nav(assigns) do
    back = Enum.find(assigns.spaces, &(&1.id == assigns.back))
    permitted = MapSet.new(assigns.areas, & &1.slug)

    headings =
      for heading <- configure_headings(),
          entries = Enum.filter(heading.entries, &(area_slug(&1) in permitted)),
          entries != [],
          do: %{
            heading
            | entries:
                Enum.map(entries, fn entry ->
                  entry
                  |> with_from(assigns.back)
                  |> Map.put(:complete?, entry.id == :cfg_setup and assigns.setup_complete?)
                end)
          }

    assigns = assign(assigns, back_space: back, headings: headings)

    ~H"""
    <.link
      id="configure-back"
      navigate={space_landing(@back_space)}
      class="mt-1 flex items-center gap-2 px-2 py-1 text-sm font-medium"
    >
      <.icon name="hero-arrow-left" class="size-4 shrink-0" />
      <span>Back to {@back_space.label}</span>
    </.link>
    <.nav_heading
      :for={heading <- @headings}
      space={%{id: :configure, label: "Settings"}}
      heading={heading}
      active={@active}
    />
    """
  end

  defp area_slug(entry), do: String.replace_prefix(entry.path, "/configure/", "")

  defp with_from(entry, from), do: %{entry | path: entry.path <> "?from=#{from}"}

  defp first_area(areas), do: hd(areas)

  defp configure_href(area, space, back),
    do:
      Configure.area_path(area.slug) <>
        "?from=#{if space in [nil, :configure], do: back, else: space}"

  defp space_landing(%{headings: [%{entries: [%{path: path} | _]} | _]}), do: path

  # The space Configure's way back leads to: the one named by `from`, the one
  # the reader is in when they are not in Configure, else Organization.
  defp back_space(space, from, spaces) do
    wanted = if space in [:me, :org, :gateway], do: space, else: from || :org
    if Enum.any?(spaces, &(&1.id == wanted)), do: wanted, else: hd(spaces).id
  end

  # The space the active page belongs to, if this reader is offered it.
  defp permitted_space(:configure, _spaces), do: :configure

  defp permitted_space(space, spaces),
    do: if(Enum.any?(spaces, &(&1.id == space)), do: space)

  @doc false
  @spec prepare_sidebar_mode(user :: map()) :: :all | :space
  def prepare_sidebar_mode(user), do: sidebar_mode(user)

  # The reader's own choice, else a default from the deployment's shape. A
  # homelab, with one active account and at most one project, gets every
  # space at once; anything larger gets the switcher. The shape is a query,
  # so it is asked once a minute per page process and only for an account
  # that has not chosen.
  defp sidebar_mode(%{sidebar_mode: "all"}), do: :all
  defp sidebar_mode(%{sidebar_mode: "space"}), do: :space
  defp sidebar_mode(_user), do: default_sidebar_mode()

  defp default_sidebar_mode do
    now = System.monotonic_time(:second)

    case Process.get(:ixway_sidebar_default) do
      {at, mode} when now - at < 60 ->
        mode

      _stale ->
        mode = if Ixway.Accounts.single_operator?(), do: :all, else: :space
        Process.put(:ixway_sidebar_default, {now, mode})
        mode
    end
  end

  defp entry_current(entry, active) do
    cond do
      active == entry.id -> "page"
      active in entry.lights -> "true"
      Enum.any?(entry.tabs, &(&1.id == active)) -> "true"
      true -> nil
    end
  end

  @doc """
  The live layout of the signed-in dashboard's live session (the router's
  `layout:` for `:require_authenticated_user`): the page, then Ask's drawer
  as a sticky nested LiveView (ADR-0141).

  A layout rather than a line in `app/1` because only a LiveView's own
  render carries the socket `live_render/3` needs: `app/1` is a function
  component each page calls with its flash and scope, and threading the
  socket through every call would be thirty-five edits to say one thing.
  Rendered here, the drawer mounts once, survives live navigation between
  the session's pages, and exists nowhere else — not on the login pages,
  which are another live session, and never for an anonymous visitor. The
  user's id travels in the child's signed session; the page's `app/1` draws
  the button that opens it.
  """
  @spec dashboard(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def dashboard(assigns) do
    ~H"""
    <div id="browser-session" phx-hook="BrowserActivity" aria-live="polite">
      <div
        :if={assigns[:browser_session_warning]}
        id="browser-session-warning"
        class="alert alert-warning fixed inset-x-4 bottom-4 z-50 mx-auto max-w-lg text-sm"
      >
        <span :if={@browser_session_warning == :idle}>
          Your session will expire soon due to inactivity. Interact with the page to stay signed in.
        </span>
        <span :if={@browser_session_warning == :hard}>
          Your session will reach its maximum duration soon. Sign in again when it ends.
        </span>
      </div>
    </div>
    {@inner_content}
    <%= if IxwayWeb.AccessPolicy.allowed?(IxwayWeb.AskDrawerLive, @current_scope) do %>
      {live_render(@socket, IxwayWeb.AskDrawerLive,
        id: "ask-drawer-live",
        sticky: true,
        session: %{"ask_user_id" => @current_scope.user.id, "user_token" => @authorization_session}
      )}
    <% end %>
    """
  end

  # A section's heading names its list, so a screen reader's list navigation
  # hears "Cost, list, 5 items" rather than five unexplained links.
  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :class, :any, default: nil
  slot :inner_block, required: true

  defp nav_group(assigns) do
    ~H"""
    <p id={@id} class={["ix-nav-group", @class]}>
      {@title}
    </p>
    <ul class="menu w-full gap-0.5 p-0" role="list" aria-labelledby={@id}>
      {render_slot(@inner_block)}
    </ul>
    """
  end

  # The current page is said twice, once for each kind of reader: the
  # `menu-active` fill for the eye, `aria-current` for everyone else. An
  # entry that groups several pages is lit for all of them, but it only *is*
  # the current page on its own path: from one of its other tabs it is the
  # current item of the set (`"true"`), and the tab strip carries `"page"`.
  attr :entry, :map, required: true
  attr :active, :atom, default: nil

  attr :filter, Filter, default: nil

  defp nav_link(assigns) do
    current = entry_current(assigns.entry, assigns.active)

    assigns =
      assigns
      |> assign(:current, current)
      |> assign(:href, Navigation.tab_href(assigns.entry, assigns.filter, assigns.active))

    ~H"""
    <li>
      <.link
        navigate={@href}
        aria-current={@current}
        class={@current && "menu-active"}
      >
        <.icon name={@entry.icon} class="size-4 shrink-0" />
        <span class="flex min-w-0 items-center gap-1.5">
          <span class={["truncate", @entry[:complete?] && "opacity-90"]}>{@entry.label}</span>
          <span
            :if={@entry[:complete?]}
            class="ix-setup-complete"
            title="Setup complete"
          >
            <.icon name="hero-check" class="size-3" /><span class="sr-only">Setup complete</span>
          </span>
        </span>
      </.link>
    </li>
    """
  end

  defp section_id(section),
    do: section |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "-")

  # The account row: the person, never a place. A `<details>` menu rather
  # than daisyUI's focus-driven dropdown, whose trigger was a `tabindex` div:
  # Enter and Space did nothing on it, and nothing told a screen reader it
  # opened anything. `<summary>` is a native disclosure, so both keys work and
  # the expanded state is announced.
  #
  # A click elsewhere or Escape closes it, through a plain event `app.js`
  # handles: a `JS` command would be re-applied on every later patch and shut
  # the menu the next time it was opened. Staying open while the live pages
  # patch every second is `app.js`'s rule for every `<details>`.
  #
  attr :email, :string, required: true
  attr :role, :string, required: true
  attr :mode, :atom, required: true
  attr :spaces, :list, required: true
  attr :home, :atom, required: true

  attr :current, :boolean, required: true
  attr :live_nav, :boolean, required: true

  attr :space, :atom, default: nil
  attr :account_id, :string, required: true

  defp user_menu(assigns) do
    ~H"""
    <details
      id="user-menu"
      class="dropdown dropdown-end shrink-0"
      phx-click-away={JS.dispatch("ixway:close-menu")}
      phx-window-keydown={JS.dispatch("ixway:close-menu")}
      phx-key="Escape"
    >
      <summary
        id="nav-account-row"
        data-header-tip="Account menu"
        class="ix-header-link btn btn-ghost btn-sm btn-square list-none"
        aria-current={@current && "page"}
        aria-label={"Account menu for #{@email}"}
      >
        <.icon name="hero-user-circle" class="size-5 shrink-0" />
      </summary>
      <ul class="ix-account-menu menu dropdown-content z-40 mt-2 w-72 max-w-[calc(100vw-1rem)] rounded-box border border-base-300 bg-base-100 p-2 shadow-lg">
        <li class="menu-title">
          <div class="flex flex-wrap items-center gap-2 p-0">
            <span class="min-w-0 truncate" title={@email}>{@email}</span>
            <span
              id="user-role"
              class="badge badge-sm badge-outline"
              aria-label={"Account role: #{IxwayWeb.RoleMatrix.role_label(@role)}"}
            >
              {IxwayWeb.RoleMatrix.role_label(@role)}
            </span>
          </div>
        </li>
        <li><.link navigate={~p"/users/settings"}>Account settings</.link></li>
        <%!-- The person's own MCP token, for any account: Configure, where the
             onboarding callout offers it, is closed to most of them. --%>
        <li>
          <.link id="user-menu-mcp" navigate={IxwayWeb.OnboardingComponents.mcp_path()}>
            Set up MCP
          </.link>
        </li>
        <li class="menu-title">Theme</li>
        <li class="ix-menu-row"><.theme_toggle /></li>
        <li :if={length(@spaces) > 1} class="menu-title">Sidebar</li>
        <li :if={length(@spaces) > 1} class="ix-menu-row">
          <.form
            for={%{}}
            id="sidebar-mode-form"
            data-disclosure-group={"sidebar:#{@account_id}"}
            data-current-space={@space in [:me, :org, :gateway] && @space}
            phx-submit={@live_nav && "sidebar_mode"}
            action={~p"/users/sidebar-mode"}
            method="post"
            class="ix-sidebar-mode grid grid-cols-2 gap-1"
          >
            <button
              :for={{mode, label} <- [space: "One space", all: "All spaces"]}
              id={"sidebar-mode-#{mode}"}
              type={if @mode == mode, do: "button", else: "submit"}
              name="mode"
              value={mode}
              aria-pressed={to_string(@mode == mode)}
              class={["btn btn-xs flex-1", @mode == mode && "btn-active"]}
            >
              {label}
            </button>
          </.form>
        </li>
        <li :if={length(@spaces) > 1} class="menu-title">Home section</li>
        <li :if={length(@spaces) > 1} class="ix-menu-row">
          <.form
            for={%{}}
            action={~p"/users/home-space"}
            phx-submit={@live_nav && "home_space"}
            method="post"
            id="home-space-form"
            class="ix-sidebar-mode gap-1"
            aria-label="Home section"
          >
            <button
              :for={space <- @spaces}
              type={if space.id == @home, do: "button", else: "submit"}
              name="space"
              value={space.id}
              aria-pressed={to_string(space.id == @home)}
              class="btn btn-xs"
            >
              {space.label}
            </button>
          </.form>
        </li>
        <li><.link href={~p"/users/log-out"} method="delete">Log out</.link></li>
      </ul>
    </details>
    """
  end

  defp brand(assigns) do
    ~H"""
    <.link href={~p"/"} class="ix-brand">
      <IxwayWeb.Logo.brand_mark />
      <IxwayWeb.Logo.wordmark />
    </.link>
    """
  end

  @type reader :: Navigation.reader()

  @type nav_entry :: Navigation.nav_entry()

  @type heading :: Navigation.heading()

  @type space :: Navigation.space()

  @doc "The dashboard spaces and their groups of linked pages."
  @spec nav_spaces() :: [space()]
  defdelegate nav_spaces(), to: Navigation

  @doc "The configuration areas grouped as sidebar entries."
  @spec configure_headings() :: [heading()]
  defdelegate configure_headings(), to: Navigation

  @doc "The audience labels used by the page registry."
  @spec readers() :: [reader()]
  defdelegate readers(), to: Navigation

  @doc "Drills and workflows with no sidebar entry of their own."
  @spec off_nav() :: [nav_entry()]
  defdelegate off_nav(), to: Navigation

  @doc "Every drill destination, including grouped tabs and off-navigation views."
  @spec nav_pages() :: [nav_entry()]
  defdelegate nav_pages(), to: Navigation

  @doc "The space that owns the page or its active sidebar entry."
  @spec space_of(id :: atom() | nil) :: :me | :org | :gateway | :configure | nil
  defdelegate space_of(id), to: Navigation

  @doc "The sidebar entry that stays active when this page opens."
  @spec entry_lighting(id :: atom()) :: atom()
  defdelegate entry_lighting(id), to: Navigation

  @doc """
  The tab strip under the heading of a page that shares a sidebar entry with
  others: one link per page in the group, the current one marked for the eye
  and with `aria-current="page"`. Renders nothing for a page in no group.

  Links in a labelled `<nav>`, not ARIA tabs: each tab is a different page at
  its own address, and a `tablist` promises arrow-key switching between
  panels of one page, which this is not. A detail page (a session, a run)
  does not render it; its sidebar entry is lit and that is enough.

  ## What a tab carries

  A tab is the reader asking the next question of the same slice, so its
  link keeps what the page is showing, built from the page's `filter` by
  the codec (`IxwayWeb.Filters.carry/3`, then `IxwayWeb.Filters.link/3`) and
  spelled the way the target spells its own URL:

    * **The time range** — a preset, a calendar window, or a custom
      `from`/`to` — into every tab whose page reads one, including the
      page's own default: Insights opens on all time and Composition on
      seven days, and a reader moving between them keeps the one they were
      reading. A window that is the target's default is left out of the
      link, so at matching defaults a tab is its bare path.
    * **Dimension filters** the target lists as the same field: a key
      narrowed on Spend is still narrowed on Prompt cache; a request class
      is not, because Prompt cache offers no class filter and would only
      park it as an ignored chip.
    * **Nothing page-local**: sort, paging, open panels, the `via=` origin,
      a page's own params (`tool=`, `profile=`), and the page's default
      chips, which the target replaces with its own.

  Four pages read no window. Applications and Traffic flow are not views of
  a period, and Price approvals works by document, so a tab to one of
  them is its bare path. Reconcile invoice reads a billing period of whole
  days: a window that is exactly one calendar month
  (`IxwayWeb.Filters.calendar_month?/1` — Last month, or a custom range
  from midnight on a month's first day to the next month's) becomes that
  period; any other window, This month included, would be a period nobody
  chose, so it carries nothing and the form opens on the month that just
  closed. None of the four holds a filter — the reconciliation's period is
  form input, not URL state — so their tabs carry nothing back.

  The component reads only its assigns and each page's static
  `filter_spec/0`. The sidebar keeps bare paths: an entry there is a place
  to start, and a tab is the same question asked of the next page.

  ## Examples

      <.page_heading title="Turns" />
      <Layouts.page_tabs active={:turns} filter={@filter} />
  """
  attr :active, :atom, required: true, doc: "the page's own nav id"

  attr :filter, Filter,
    default: nil,
    doc: "the page's filter assign, whose context the tabs carry; `nil` on a page with none"

  attr :current_scope, :any,
    default: nil,
    doc: "Optional current authority for mixed-disclosure groups"

  @spec page_tabs(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def page_tabs(assigns) do
    group = Navigation.group_of(assigns.active)

    admission =
      if assigns.current_scope,
        do: IxwayWeb.AccessPolicy.nav_admission_cached(assigns.current_scope)

    tabs =
      for tab <- (group && group.tabs) || [],
          is_nil(admission) or IxwayWeb.AccessPolicy.nav_entry?(admission, tab.id),
          do: Map.put(tab, :href, Navigation.tab_href(tab, assigns.filter, assigns.active))

    assigns = assign(assigns, group: group, tabs: tabs)

    ~H"""
    <nav
      :if={@group && length(@tabs) > 1}
      id="page-tabs"
      aria-label={"#{@group.label} pages"}
      class="tabs ix-tabs -mt-2 flex-nowrap overflow-x-auto overflow-y-hidden"
    >
      <.link
        :for={tab <- @tabs}
        id={"page-tab-#{tab.id}"}
        navigate={tab.href}
        aria-current={tab.id == @active && "page"}
        class={["tab ix-tab whitespace-nowrap", tab.id == @active && "tab-active"]}
      >
        {tab.label}
      </.link>
    </nav>
    """
  end

  @doc """
  Shows the flash group with standard titles and content.

  Two of its toasts are not flashes but connection states, and each says
  what it knows rather than guessing:

    * `#client-error` — the socket dropped. The likeliest cause on this page
      is the gateway restarting, not the reader's network, so it names the
      gateway and hides itself once the socket is back.
    * `#server-error` — the page's process crashed and LiveView remounted it
      from the URL, which discards anything typed and not yet saved. That is
      shown through reconnect, then dismissed by the standard toast timer.

  ## Examples

      <.flash_group flash={@flash} />
  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :id, :string, default: "flash-group", doc: "the optional id of flash container"

  @spec flash_group(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def flash_group(assigns) do
    ~H"""
    <div
      id={@id}
      aria-live="polite"
      class="pointer-events-none fixed end-4 bottom-4 z-50 flex max-h-[calc(100dvh-2rem)] max-w-[calc(100vw-2rem)] flex-col items-end gap-2 overflow-y-auto overscroll-contain [&>*]:pointer-events-auto"
    >
      <ix-toast
        :if={path = Phoenix.Flash.get(@flash, :reauthenticate)}
        id="reauthentication-required"
        data-toast-message={path}
        role="alert"
        class="ix-toast-card max-w-xl rounded-box border border-warning p-5 shadow-xl"
      >
        <p class="font-semibold">Changes were not saved</p>
        <p class="mt-1 text-sm">
          Sign in again before saving changes. Complete the sign-in and verification required for this action.
        </p>
        <p class="mt-1 text-sm">Sign in again to return to this page, then retry your changes.</p>
        <div class="mt-3 flex gap-3">
          <.link id="reauthentication-sign-in" href={path} class="btn btn-primary btn-sm">
            Sign in again
          </.link>
          <button
            type="button"
            data-toast-dismiss
            phx-click={JS.push("lv:clear-flash", value: %{key: "reauthenticate"})}
            class="btn btn-ghost btn-sm"
          >
            Keep editing
          </button>
        </div>
      </ix-toast>
      <%!--
        A tab still running a previous build's CSS and JavaScript after a
        deploy (`IxwayWeb.StaleAssets`). Its classes are ones every earlier
        build had, since the stylesheet drawing it is the old one; the link
        is a full page load, so the new assets come with it.
      --%>
      <ix-toast
        :if={Phoenix.Flash.get(@flash, :assets_changed)}
        id="assets-changed"
        role="alert"
        class="ix-toast-card max-w-xl rounded-box border border-warning p-5"
      >
        <p class="font-semibold">ixway was updated while this page was open</p>
        <p class="mt-1 text-sm">
          This page still runs the previous version, so parts may look or act wrong. Reloading loses anything unsaved here.
        </p>
        <div class="mt-3 flex gap-3">
          <a id="assets-changed-reload" href="" class="btn btn-primary btn-sm">Reload</a>
          <button
            type="button"
            data-toast-dismiss
            phx-click={JS.push("lv:clear-flash", value: %{key: "assets_changed"})}
            class="btn btn-ghost btn-sm"
          >
            Not now
          </button>
        </div>
      </ix-toast>
      <.flash stacked kind={:info} flash={@flash} />
      <.flash stacked kind={:error} flash={@flash} />

      <ix-toast
        id="client-error"
        role="alert"
        phx-click={JS.push("lv:clear-flash", value: %{key: :error})}
        phx-disconnected={JS.remove_attribute("hidden", to: ".phx-client-error #client-error")}
        phx-connected={JS.dispatch("ixway:toast-close", to: "#client-error")}
        hidden
      >
        <div class="ix-conn max-w-[calc(100vw-2rem)]">
          <span class="ix-spinner" aria-hidden="true"></span>
          <b>{gettext("Lost connection. Reconnecting…")}</b>
        </div>
      </ix-toast>

      <%!--
        No `phx-connected` hide, on purpose: the reconnect is when the reader
        needs this, because it is when their unsaved input is already gone.
        The standard toast timer or a click dismisses it.
      --%>
      <ix-toast
        id="server-error"
        role="alert"
        phx-click={JS.push("lv:clear-flash", value: %{key: :error})}
        phx-disconnected={JS.remove_attribute("hidden", to: ".phx-server-error #server-error")}
        hidden
      >
        <div class="ix-conn is-server max-w-[calc(100vw-2rem)]">
          <span class="ix-spinner" aria-hidden="true"></span>
          <span>
            <b>{gettext("Your last change may not have been saved")}</b>
            {gettext(
              "This page hit an error and reloaded. Check your last change before you continue."
            )}
          </span>
        </div>
      </ix-toast>
    </div>
    """
  end

  @doc """
  Provides dark vs light theme toggle based on themes defined in app.css.

  See <head> in root.html.heex which applies the theme before page load.

  The theme lives in the browser (`localStorage`, read by `theme.js`), so
  the server cannot know which button is pressed. It renders the state a
  browser with no stored choice is in — system — and `app.js` corrects
  `aria-pressed` once the page loads and on every change. `phx-update="ignore"`
  is what lets that correction survive: without it the next patch would put
  the server's guess back.
  """
  @spec theme_toggle(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def theme_toggle(assigns) do
    ~H"""
    <div id="theme-toggle" role="group" aria-label="Theme" phx-update="ignore" class="ix-theme">
      <button
        :for={{theme, label, icon} <- theme_choices()}
        id={"theme-#{theme}"}
        type="button"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme={theme}
        aria-label={label}
        aria-pressed={to_string(theme == "system")}
        title={label}
      >
        <.icon name={icon} class="size-4" />
      </button>
    </div>
    """
  end

  defp theme_choices do
    [
      {"system", "System theme", "hero-computer-desktop-micro"},
      {"light", "Light theme", "hero-sun-micro"},
      {"dark", "Dark theme", "hero-moon-micro"}
    ]
  end
end
