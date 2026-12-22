defmodule IxwayWeb.Me.RequestsLive do
  @moduledoc """
  Personal › Requests: my requests as History (the ledger, newest first) or
  Live (requests as they arrive and while they run).

  The same table, filter bar, pager and Live mode as the organisation's
  `/requests` (`IxwayWeb.RequestLive.Browser`), with the viewer's personal keys
  (`Ixway.MyUsage.key_ids/1`) forced onto the filter and onto every broadcast
  and in-flight entry. The URL cannot widen it: `key_id` is no page's dimension.

  Admission is by this module (`IxwayWeb.AccessPolicy`), not by the
  organisation page's disclosure: any signed-in account may open it.
  """
  use IxwayWeb, :live_view

  alias IxwayWeb.RequestLive.Browser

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
    {:ok, Browser.init(socket, @viewing)}
  end

  @impl true
  def handle_params(params, _uri, socket), do: {:noreply, Browser.params(socket, params)}

  @impl true
  def handle_info({:tail_digest, digest}, socket), do: {:noreply, Browser.digest(socket, digest)}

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
      active={:my_requests}
    >
      <.page_heading
        title={@page_title}
        live={@mode == :live}
        id="requests-live-indicator"
        scope={
          Browser.scope_line(%{
            mode: @mode,
            scope: @viewing,
            filter: @filter,
            page: @page,
            sort: @sort,
            count: @count,
            paused: @paused,
            read_at: @read_at
          })
        }
        ask={%{page: "Personal requests", window: Browser.ask_window(@mode, @filter)}}
        current_scope={@current_scope}
        views={@saved_views}
      >
        <:info label="About my requests">
          Requests on keys you own. History is the settled-request ledger, newest first; Live
          shows what arrives while the page is open, plus requests in flight now.
        </:info>
        <:aside>
          <Browser.aside
            scope={@viewing}
            mode={@mode}
            elided={@elided}
            missed={@missed}
            count={@count}
            paused={@paused}
          />
        </:aside>
      </.page_heading>

      <Browser.body
        scope={@viewing}
        mode={@mode}
        streams={@streams}
        filter={@filter}
        dims={@dims}
        filter_opts={@filter_opts}
        options={@options}
        via={@via}
        page={@page}
        sort={@sort}
        empty?={@empty?}
        count={@count}
        setup_complete?={@setup_complete?}
        connect_open?={@connect_open?}
      />
    </Layouts.app>
    """
  end
end
