defmodule IxwayWeb.Me.SessionsLive do
  @moduledoc """
  Personal › Sessions: the conversations my own requests belong to.

  The same table, filter bar and live fold as the organisation's `/sessions`
  (`IxwayWeb.SessionLive.Browser`), with the viewer's personal keys forced onto
  the filter. A session is listed by the requests of mine in it, so a
  conversation I only touched counts what I did, never what others did; its
  attributed tokens and work projects, which span the whole session, show only
  when no one else sent a request in it. Rows open `/sessions/:id` through
  `IxwayWeb.Drill` where that page admits the viewer (every request in the
  session is theirs); any other row opens the viewer's own requests in it.

  Admission is by this module (`IxwayWeb.AccessPolicy`), not by the
  organisation page's disclosure: any signed-in account may open it.
  """
  use IxwayWeb, :live_view

  alias IxwayWeb.SessionLive.Browser

  @viewing :mine

  @doc """
  The page's allowlist and codec options, for Ask's page context
  (`IxwayWeb.AskContext`) and saved views (`IxwayWeb.SavedViews`), which read
  this page's URL the way the page does.
  """
  @spec filter_spec() :: {IxwayWeb.Filters.dims(), IxwayWeb.Filters.opts()}
  def filter_spec, do: {Browser.dims(@viewing), Browser.filter_opts()}

  @impl true
  def mount(_params, _session, socket) do
    {:ok, socket |> assign(:page_title, "Sessions") |> Browser.init(@viewing)}
  end

  @impl true
  def handle_params(params, _uri, socket), do: {:noreply, Browser.params(socket, params)}

  @impl true
  def handle_info({:tail_digest, digest}, socket), do: {:noreply, Browser.digest(socket, digest)}
  def handle_info({:derived, _announcement}, socket), do: {:noreply, Browser.derived(socket)}
  def handle_info(:reconcile, socket), do: {:noreply, Browser.reconcile(socket)}

  @impl true
  def handle_event(event, params, socket), do: Browser.event(event, params, socket)

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:my_sessions}
    >
      <.page_heading
        title="Sessions"
        id="sessions-live"
        scope={Browser.scope_line(@viewing, @filter, @sessions, @sessions_limit, @read_at)}
        ask={%{page: "Personal sessions", window: IxwayWeb.Filters.window_short(@filter)}}
        current_scope={@current_scope}
        views={@saved_views}
      >
        <:info label="About my sessions">
          Conversations that include a request on a key you own. Counts and cost cover your
          requests in them only.
        </:info>
      </.page_heading>

      <Browser.body
        scope={@viewing}
        filter={@filter}
        dims={@dims}
        filter_opts={@filter_opts}
        options={@options}
        presets={@presets}
        via={@via}
        sessions={@sessions}
        paging={@paging}
        sort={@sort}
        admitted={@admitted}
        reader={@reader}
        connect_open?={@connect_open?}
      />
    </Layouts.app>
    """
  end
end
