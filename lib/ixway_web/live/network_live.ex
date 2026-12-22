defmodule IxwayWeb.NetworkLive do
  @moduledoc """
  The network destinations the organization's agents reached through their
  tools: web fetches and searches, shell commands that connect somewhere
  (`curl`, `ssh`, `git clone`, `npm install`, `psql -h`), browser
  navigation and provider-run server tools. Read by
  `Ixway.Observe.NetworkUsage` from the destinations
  `Ixway.Observe.NetworkTargets` stored beside each call's use block.

  ## What a row is

  A host the calls named, never a URL: paths, queries and credentials are
  not stored. Scope (this machine, private network, public internet) is
  read from the host. Calls whose destination is not on the wire — a
  provider's search, `kubectl` against the configured cluster, `curl
  "$URL"` — are counted by category but name no host.

  ## Population

  Calls are placed by the request that first carried them, as on the MCP
  servers page. People are counted, never named: the page is an aggregate
  read (`IxwayWeb.AccessPolicy`). Hosts are connection metadata, the
  same tier as tool and MCP server names, so they are shown to aggregate
  readers. A host row and a category open `IxwayWeb.NetworkTargetLive`
  under the same filter.
  """

  use IxwayWeb, :live_view

  import IxwayWeb.FilterComponents

  alias Ixway.Observe.{NetworkTargets, NetworkUsage}
  alias IxwayWeb.{AsyncRead, Filters, NetworkTargetLive, ScopeLine, Terms, TimeText}

  @dims [:window, :key, :model, :org_unit, :principal]
  @filter_opts [entity: :requests, default_window: :week]

  @doc "The page's allowlist and codec options, for the tab strip and Ask."
  @spec filter_spec() :: {Filters.dims(), Filters.opts()}
  def filter_spec, do: {@dims, @filter_opts}

  @category_labels %{
    "web_fetch" => "Web fetch",
    "web_search" => "Web search",
    "http" => "HTTP client",
    "remote_shell" => "Remote shell",
    "file_transfer" => "File transfer",
    "vcs" => "Version control",
    "package_registry" => "Package registry",
    "container_registry" => "Container registry",
    "cloud_cli" => "Cloud CLI",
    "database" => "Database",
    "network_probe" => "Network probe",
    "browser" => "Browser"
  }

  @executor_labels %{
    "agent" => "Agent machine",
    "provider" => "Provider",
    "mcp_server" => "MCP server",
    "unknown" => "Unknown"
  }

  @scope_labels %{
    "loopback" => "This machine",
    "private" => "Private network",
    "public" => "Public",
    "unknown" => "Unknown"
  }

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Network")
     |> Filters.assign_reader_dims(@dims, :requests)
     |> assign(:filter_opts, @filter_opts)
     |> assign(:presets, Filters.org_presets())
     |> AsyncRead.init()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply,
     socket
     |> Filters.assign_reader_dims(@dims, :requests)
     |> then(&assign(&1, :filter, Filters.parse(params, &1.assigns.dims, @filter_opts)))
     |> assign(:via, Filters.via(params))
     |> read()}
  end

  @impl true
  def handle_event(event, params, socket) do
    IxwayWeb.AccessPolicy.event(__MODULE__, event, params, socket, fn params, socket ->
      authorized_handle_event(event, params, socket)
    end)
  end

  defp authorized_handle_event("filter", params, socket) do
    {:noreply,
     push_patch(socket,
       to: ~p"/agents/network?#{Filters.to_params(params, socket.assigns.dims, @filter_opts)}"
     )}
  end

  defp authorized_handle_event("clear", _params, socket),
    do: {:noreply, push_patch(socket, to: ~p"/agents/network")}

  defp authorized_handle_event("refresh", _params, socket), do: {:noreply, read(socket)}

  @impl true
  def handle_async(:read, result, socket), do: {:noreply, AsyncRead.landed(result, socket)}

  defp read(socket) do
    filter = socket.assigns.filter
    AsyncRead.start(socket, fn -> %{report: NetworkUsage.report(filter)} end)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:network}
      filter={@filter}
    >
      <div class="flex flex-wrap items-center justify-between gap-3">
        <.page_heading
          title="Network"
          scope={scope_line(@filter, @read_at, assigns[:report])}
          ask={%{page: "Network", window: Filters.window_short(@filter)}}
          current_scope={@current_scope}
          views={@saved_views}
        >
          <:info label="About network">
            Hosts agents reached through their tools, read from the calls' arguments. Only the host
            is kept, never the URL, query or credentials.
          </:info>
        </.page_heading>

        <AsyncRead.status id="network" loading={@loading?} label="Network usage" />
      </div>
      <Layouts.page_tabs active={:network} filter={@filter} current_scope={@current_scope} />

      <.filter_bar
        id="network-filters"
        primary={[:key, :principal, :org_unit]}
        dims={@dims}
        filter={@filter}
        opts={@filter_opts}
        options={@options}
        presets={@presets}
      />

      <.scope_banner
        filter={@filter}
        opts={@filter_opts}
        via={@via}
        clear={~p"/agents/network"}
        options={@options}
      />

      <AsyncRead.failed id="network-failed" failed={@failed} label="Network usage" />

      <div :if={is_nil(@read_at) and !@failed} id="network-skeleton" class="space-y-2" role="status">
        <span class="sr-only">Loading network usage…</span>
        <span class="ix-skel is-label"></span>
        <span class="ix-skel"></span>
        <span class="ix-skel"></span>
      </div>
      <div :if={@read_at && @loading?} class="ix-pending-bar" role="status">
        <span class="sr-only">Refreshing</span>
      </div>

      <div :if={@read_at && @report.categories == []} id="network-empty">
        <.empty_state reason={empty_reason(@filter)} title={empty_title(@filter, "network actions")}>
          Older calls gain destinations when re-sent.
        </.empty_state>
      </div>

      <div :if={@read_at && @report.categories != []} id="network-figures" class="space-y-6">
        <div class="ix-stats">
          <%!-- drill: none — the category table below is this count's list --%>
          <.stat
            id="network-calls"
            label="Network calls"
            icon="hero-globe-alt"
            tone={:hero}
            hint={"#{percent_of(@report.totals.network_calls, @report.totals.tool_calls)} of tool calls"}
          >
            <.metric_number value={@report.totals.network_calls} />
          </.stat>
          <%!-- drill: none — the host table below is this count's list --%>
          <.stat
            id="network-hosts"
            label="Hosts"
            icon="hero-server-stack"
            hint={hosts_hint(@report.totals)}
          >
            <.metric_number value={@report.totals.hosts} />
            <:info label="About hosts">
              Named hosts only. Destinations built at run time, provider searches and configured
              remotes are counted by category without a host. Hosts not public or private are this
              machine.
            </:info>
          </.stat>
          <%!-- drill: none — a column of the category table --%>
          <.stat
            id="network-provider"
            label="Provider-executed"
            icon="hero-cloud"
            hint="Run by the provider"
          >
            <.metric_number value={@report.totals.provider_calls} />
          </.stat>
          <%!-- drill: none — a ratio, not a list --%>
          <.stat
            id="network-errors"
            label="Error rate"
            icon="hero-exclamation-triangle"
            tone={if(@report.totals.errors > 0, do: :warning, else: :neutral)}
            hint={"#{delimit(@report.totals.errors)} failed calls"}
          >
            {percent_of(@report.totals.errors, @report.totals.network_calls)}
            <:info label="About errors">
              Calls whose result the harness marked as an error. A call that succeeded may still
              have failed to connect; the gateway sees only what the tool reported.
            </:info>
          </.stat>
          <%!-- drill: none — people are counted on an aggregate page, never listed --%>
          <.stat
            id="network-people"
            label="People"
            icon="hero-user-group"
            hint={"#{delimit(@report.totals.sessions)} sessions"}
          >
            <.metric_number value={@report.totals.people} />
          </.stat>
        </div>

        <.panel
          id="network-host-table"
          title="Hosts"
          subtitle="Calls by carrying request · period"
        >
          <:info label="About the host table">
            One row per host as the calls named it; a call naming a host twice counts once. Open a
            host, or a category below, for its tools, people and sessions.
          </:info>
          <p :if={@report.hosts == []} class="px-4 py-2 text-sm text-muted">
            No call in this window named a host.
          </p>
          <.live_component
            :if={@report.hosts != []}
            module={IxwayWeb.DataTable}
            id="network-hosts-table"
            rows={@report.hosts}
            row_id={&:erlang.phash2(&1.host)}
            row_drill={&NetworkTargetLive.host_path(&1.host, @filter)}
            sort={{:calls, :desc}}
          >
            <:col :let={row} label="Host" sort={:host}>
              <span class="font-mono">{row.host}</span>
              <span :if={row.ports != []} class="text-muted text-xs">
                :{Enum.join(row.ports, ", :")}
              </span>
            </:col>
            <:col :let={row} label="Scope" sort={:scope}>
              <span class={scope_class(row.scope)}>{scope_label(row.scope)}</span>
            </:col>
            <:col :let={row} label="Category">
              {Enum.map_join(row.categories, ", ", &category_label/1)}
            </:col>
            <:col :let={row} label="Via">
              <span class="font-mono text-xs">{Enum.join(row.vias, ", ")}</span>
            </:col>
            <:col :let={row} label="Executed by">
              {Enum.map_join(row.executors, ", ", &executor_label/1)}
            </:col>
            <:col :let={row} label="Calls" sort={:calls} align="right" class="is-num">
              {delimit(row.calls)}
            </:col>
            <:col
              :let={row}
              label="Errors"
              sort={:errors}
              align="right"
              class="is-num"
            >
              {delimit(row.errors)}
            </:col>
            <:col
              :let={row}
              label="Sessions"
              sort={:sessions}
              align="right"
              class="is-num"
            >
              {delimit(row.sessions)}
            </:col>
            <:col
              :let={row}
              label="People"
              sort={:people}
              align="right"
              class="is-num"
            >
              {delimit(row.people)}
            </:col>
            <:col :let={row} label={Terms.measure(:last_activity)} sort={:last_at}>
              <span class="text-muted">{last_call(row.last_at)}</span>
            </:col>
          </.live_component>
        </.panel>

        <.panel
          id="network-categories"
          title="By category"
          subtitle="Every network call, by kind"
        >
          <:info label="About categories">
            Without a host: destinations the wire does not carry, such as a provider's search, a
            configured git remote or a command built from variables.
          </:info>
          <.live_component
            module={IxwayWeb.DataTable}
            id="network-category-table"
            rows={@report.categories}
            row_id={& &1.category}
            row_drill={&NetworkTargetLive.category_path(&1.category, @filter)}
            sort={{:calls, :desc}}
          >
            <:col :let={row} label="Category" sort={&category_label(&1.category)} field={:category}>
              {category_label(row.category)}
            </:col>
            <:col :let={row} label="Calls" sort={:calls} align="right" class="is-num">
              {delimit(row.calls)}
            </:col>
            <:col
              :let={row}
              label="Share"
              sort={& &1.calls}
              field={:share}
              align="right"
              class="is-num"
            >
              {percent_of(row.calls, @report.totals.network_calls)}
            </:col>
            <:col :let={row} label="Errors" sort={:errors} align="right" class="is-num">
              {delimit(row.errors)}
            </:col>
            <:col :let={row} label="Hosts" sort={:hosts} align="right" class="is-num">
              {delimit(row.hosts)}
            </:col>
            <:col
              :let={row}
              label="Without a host"
              sort={:unnamed_calls}
              align="right"
              class="is-num"
            >
              {delimit(row.unnamed_calls)}
            </:col>
            <:col
              :let={row}
              :for={executor <- executors(@report.categories)}
              label={executor_label(executor)}
              sort={&Map.get(&1.by_executor, executor, 0)}
              field={"executor_" <> executor}
              align="right"
              class="is-num"
            >
              {delimit(Map.get(row.by_executor, executor, 0))}
            </:col>
          </.live_component>
          <p class="px-4 py-2 text-xs text-muted">
            Not seen: scripts' internal traffic or MCP servers' own requests.
            <.link navigate={~p"/agents/mcp-servers"} class="link">Remote MCP servers →</.link>
          </p>
        </.panel>
      </div>
    </Layouts.app>
    """
  end

  defp scope_line(filter, nil, _report), do: ScopeLine.read(filter, nil, nil)

  defp scope_line(filter, read_at, report),
    do: ScopeLine.read(filter, {report.totals.network_calls, "network call"}, read_at)

  defp hosts_hint(totals),
    do: "#{totals.public_hosts} public · #{totals.private_hosts} private"

  @doc "A category as a reader names it."
  @spec category_label(category :: String.t()) :: String.t()
  def category_label(category), do: Map.get(@category_labels, category, category)

  @doc "Who executed a network action, as a reader names it."
  @spec executor_label(executor :: String.t()) :: String.t()
  def executor_label(executor), do: Map.get(@executor_labels, executor, executor)

  @doc "A host's scope, as a reader names it."
  @spec scope_label(scope :: String.t()) :: String.t()
  def scope_label(scope), do: Map.get(@scope_labels, scope, scope)

  defp scope_class("public"), do: nil
  defp scope_class(_other), do: "text-muted"

  defp last_call(nil), do: "—"
  defp last_call(at), do: TimeText.display(at, :short)

  defp executors(categories) do
    present = categories |> Enum.flat_map(&Map.keys(&1.by_executor)) |> MapSet.new()
    Enum.filter(NetworkTargets.executors(), &MapSet.member?(present, &1))
  end

  # Why a table on this page is empty, and its title (`IxwayWeb.Filters.empty_reason/2`).
  defp empty_reason(filter), do: Filters.empty_reason(filter, @filter_opts)
  defp empty_title(filter, noun), do: Filters.empty_title(filter, @filter_opts, noun)
end
