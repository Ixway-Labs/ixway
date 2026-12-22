defmodule IxwayWeb.MCPLive do
  @moduledoc """
  The MCP servers the organization's agents use: which servers, which of
  their tools, how often they fail, and what their definitions cost to
  carry. Read by `Ixway.Observe.MCPUsage`; server, tool and transport come
  from the names harnesses put on the wire (`Ixway.Observe.ToolSource`).

  ## Transport is stated, not guessed

  A client-side server's transport (stdio or HTTP) is harness configuration
  that never reaches the model, so most servers read **Unknown**. Only a
  provider-executed call or a vendor connector proves a remote server, and
  only the IDE bridge proves a local one. The page counts the unknowns
  rather than folding them into either side.

  ## Declared to a provider

  A server a request declared to its provider (Anthropic `mcp_servers`, a
  Responses `mcp` tool) has its own row, apart from a client-side server of
  the same name (ADR-0296), with the declared origin under its transport.
  "Declared" is what the request asked for; only the provider's calls show
  it was reached, so a declared row with no calls says so.

  ## Population

  Calls are placed by the request that first carried them, so the filter's
  window, key, person and unit narrow calls exactly as they narrow requests.
  People are counted, never named: the page is an aggregate read
  (`IxwayWeb.AccessPolicy`). Definition tokens are the composition's
  `tool_defs` attributions for each server's tools, in the same window; a
  server called with none sent reads `—`, with the reason in its title. Each row opens
  `IxwayWeb.MCPServerLive` under the same filter.
  """

  use IxwayWeb, :live_view

  import IxwayWeb.FilterComponents

  alias Ixway.Observe.MCPUsage
  alias IxwayWeb.{AsyncRead, Breakdown, Filters, ScopeLine, Terms, TimeText}

  @dims [:window, :key, :model, :org_unit, :principal]
  @filter_opts [entity: :requests, default_window: :week]

  @doc "The page's allowlist and codec options, for the tab strip and Ask."
  @spec filter_spec() :: {Filters.dims(), Filters.opts()}
  def filter_spec, do: {@dims, @filter_opts}

  @kind_labels %{
    "mcp" => "MCP servers",
    "mcp_helper" => "MCP helpers (harness)",
    "builtin" => "Harness built-ins",
    "function" => "Application functions"
  }

  @origin_labels %{
    "configured" => "Configured",
    "connector" => "Vendor connector",
    "plugin" => "Plugin",
    "ide" => "IDE bridge",
    "provider" => "Provider-hosted"
  }

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "MCP servers")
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
       to: ~p"/agents/mcp-servers?#{Filters.to_params(params, socket.assigns.dims, @filter_opts)}"
     )}
  end

  defp authorized_handle_event("clear", _params, socket),
    do: {:noreply, push_patch(socket, to: ~p"/agents/mcp-servers")}

  defp authorized_handle_event("refresh", _params, socket), do: {:noreply, read(socket)}

  @impl true
  def handle_async(:read, result, socket), do: {:noreply, AsyncRead.landed(result, socket)}

  defp read(socket) do
    filter = socket.assigns.filter

    AsyncRead.start(socket, fn ->
      report = MCPUsage.report(filter)

      %{
        report: report,
        server_colors: Breakdown.colors(Enum.map(report.servers, &{&1.key, &1.calls}))
      }
    end)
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
      active={:mcp}
      filter={@filter}
    >
      <div class="flex flex-wrap items-center justify-between gap-3">
        <.page_heading
          title="MCP servers"
          scope={scope_line(@filter, @read_at, assigns[:report])}
          ask={%{page: "MCP servers", window: Filters.window_short(@filter)}}
          current_scope={@current_scope}
          views={@saved_views}
        >
          <:info label="About MCP servers">
            The Model Context Protocol servers agents called or carried, read from tool names on the
            wire. Built-in harness tools are counted separately.
          </:info>
        </.page_heading>

        <AsyncRead.status id="mcp" loading={@loading?} label="MCP usage" />
      </div>
      <Layouts.page_tabs active={:mcp} filter={@filter} current_scope={@current_scope} />

      <.filter_bar
        id="mcp-filters"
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
        clear={~p"/agents/mcp-servers"}
        options={@options}
      />

      <AsyncRead.failed id="mcp-failed" failed={@failed} label="MCP usage" />

      <div :if={is_nil(@read_at) and !@failed} id="mcp-skeleton" class="space-y-2" role="status">
        <span class="sr-only">Loading MCP usage…</span>
        <span class="ix-skel is-label"></span>
        <span class="ix-skel"></span>
        <span class="ix-skel"></span>
      </div>
      <div :if={@read_at && @loading?} class="ix-pending-bar" role="status">
        <span class="sr-only">Refreshing</span>
      </div>

      <div :if={@read_at && @report.servers == []} id="mcp-empty">
        <.empty_state reason={empty_reason(@filter)} title={empty_title(@filter, "MCP servers")}>
          <:action :if={empty_reason(@filter) == :window}>
            <.link navigate={~p"/agents/composition"} class="link">See every tool's tokens →</.link>
          </:action>
        </.empty_state>
      </div>

      <div :if={@read_at && @report.servers != []} id="mcp-figures" class="space-y-6">
        <div class="ix-stats">
          <%!-- drill: none — the server table below lists these figures; Composition holds per-tool tokens --%>
          <.stat
            id="mcp-definition-tokens"
            label="Definition tokens"
            icon="hero-document-text"
            tone={:hero}
            hint="MCP tool schemas"
          >
            <.token_count count={@report.totals.definition_tokens} compact />
            <:info label="About definition tokens">
              Attributed input tokens spent carrying MCP tool definitions in context, called or not.
            </:info>
          </.stat>
          <.stat
            id="mcp-servers"
            label="MCP servers"
            icon="hero-puzzle-piece"
            hint={"#{@report.totals.remote} remote · #{@report.totals.declared} declared"}
          >
            <.metric_number value={@report.totals.servers} />
            <:info label="About transport">
              Remote is proven only for provider-hosted calls and vendor connectors; the transport of
              any other server never reaches the gateway and reads Unknown. Declared: a request named
              the server to its provider.
            </:info>
          </.stat>
          <.stat
            id="mcp-calls"
            label="MCP calls"
            icon="hero-wrench"
            hint={"#{percent_of(@report.totals.mcp_calls, @report.totals.tool_calls)} of tool calls"}
          >
            <.metric_number value={@report.totals.mcp_calls} />
          </.stat>
          <.stat
            id="mcp-errors"
            label="MCP error rate"
            icon="hero-exclamation-triangle"
            tone={if(@report.totals.mcp_errors > 0, do: :warning, else: :neutral)}
            hint={"#{delimit(@report.totals.mcp_errors)} failed calls"}
          >
            {percent_of(@report.totals.mcp_errors, @report.totals.mcp_calls)}
            <:info label="About MCP errors">
              Calls whose result the harness marked as an error. Unanswered calls are not failures.
            </:info>
          </.stat>
          <.stat
            id="mcp-people"
            label="People using MCP"
            icon="hero-user-group"
            hint={"#{delimit(@report.totals.sessions)} sessions"}
          >
            <.metric_number value={@report.totals.people} />
            <:info label="About people">
              Distinct people the calls' requests resolve to; calls nobody maps to count only as
              sessions.
            </:info>
          </.stat>
        </div>

        <Breakdown.breakdown
          id="mcp-server-calls"
          panel_id="mcp-server-table"
          default="table"
          title="Calls by server"
          subtitle="By carrying request"
          rows={server_parts(@report.servers, @filter)}
          unit={:count}
          total={@report.totals.mcp_calls}
          caption="calls"
          colors={@server_colors}
          heading="Server"
          measure="Calls"
        >
          <:info label="About the server table">
            One row per server and the way it is reached: a provider-reached server never shares a
            row with a client one of the same name. A dash in Definition tokens: called, but its
            definitions never rode a request.
          </:info>
          <:table>
            <.live_component
              module={IxwayWeb.DataTable}
              id="mcp-servers-table"
              rows={@report.servers}
              row_id={&:erlang.phash2(&1.key)}
              row_drill={&server_path(&1.key, @filter)}
              sort={{:calls, :desc}}
            >
              <:col :let={row} label="Server" sort={:label}>
                <span class="font-medium">{row.label}</span>
                <span class="badge badge-ghost badge-sm ml-1">{source_label(row)}</span>
              </:col>
              <:col :let={row} label="Transport" sort={:transport}>
                <span class={transport_class(row.transport)}>{transport_label(row.transport)}</span>
                <span
                  :for={origin <- declared_origins(row)}
                  class="block break-all font-mono text-xs text-muted"
                >
                  {origin}
                </span>
              </:col>
              <:col :let={row} label="Harnesses">
                {Enum.map_join(row.harnesses, ", ", &harness_label/1)}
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
              <:col
                :let={row}
                label="Definition tokens"
                sort={:definition_tokens}
                align="right"
                class="is-num"
              >
                <.definition_tokens server={row} />
              </:col>
              <:col :let={row} label="Tools">
                <details id={"mcp-tools-" <> Integer.to_string(:erlang.phash2(row.key))}>
                  <summary class="cursor-pointer whitespace-nowrap text-sm">
                    {row.tools_called} called · {row.tools_offered} offered
                  </summary>
                  <%!-- sort: none — already ordered by calls, then definition tokens --%>
                  <%!-- drill: none — a tool is a row of its server, already open here --%>
                  <table class="table table-xs mt-1">
                    <thead>
                      <tr>
                        <th>Tool</th>
                        <th class="text-right">Calls</th>
                        <th class="text-right">Errors</th>
                        <th class="text-right">Definition tokens</th>
                      </tr>
                    </thead>

                    <tbody>
                      <tr :for={tool <- row.tools} title={tool.name}>
                        <td class="font-mono">{tool.tool}</td>
                        <td class="text-right tabular-nums">{delimit(tool.calls)}</td>
                        <td class="text-right tabular-nums">{delimit(tool.errors)}</td>
                        <td class="text-right tabular-nums">
                          <.definition_tokens tool={tool} />
                        </td>
                      </tr>
                    </tbody>
                  </table>
                </details>
              </:col>
              <:col :let={row} label={Terms.measure(:last_activity)} sort={:last_at}>
                <span class="text-muted">{last_call(row.last_at)}</span>
              </:col>
            </.live_component>
          </:table>
        </Breakdown.breakdown>

        <Breakdown.breakdown
          id="mcp-source-calls"
          panel_id="mcp-split"
          title="Calls by tool source"
          subtitle="Every tool call"
          rows={source_parts(@report.split)}
          unit={:count}
          total={@report.totals.tool_calls}
          caption="calls"
          heading="Source"
          measure="Calls"
        >
          <:info label="About the split">
            MCP helpers are harness tools that list or read MCP resources. Application functions are
            tools an SDK caller defined itself.
          </:info>
          <:table>
            <div class="overflow-x-auto">
              <%!-- sort: none — fixed source order, so the split reads stably --%>
              <%!-- drill: none — four fixed sources, each a share of the same calls --%>
              <table id="mcp-split-table" class="table table-sm">
                <thead>
                  <tr>
                    <th>Source</th>
                    <th class="text-right">Calls</th>
                    <th class="text-right">Share</th>
                    <th class="text-right">Errors</th>
                    <th :for={harness <- harnesses(@report.split)}>{harness_label(harness)}</th>
                  </tr>
                </thead>

                <tbody>
                  <tr :for={row <- @report.split} id={"mcp-split-" <> row.kind}>
                    <td>{Map.get(kind_labels(), row.kind, row.kind)}</td>
                    <td class="text-right tabular-nums">{delimit(row.calls)}</td>
                    <td class="text-right tabular-nums">
                      {percent_of(row.calls, @report.totals.tool_calls)}
                    </td>
                    <td class="text-right tabular-nums">{delimit(row.errors)}</td>
                    <td :for={harness <- harnesses(@report.split)} class="text-right tabular-nums">
                      {delimit(Map.get(row.by_harness, harness, 0))}
                    </td>
                  </tr>
                </tbody>
              </table>
            </div>
          </:table>
        </Breakdown.breakdown>
      </div>
    </Layouts.app>
    """
  end

  @doc """
  A server's definition tokens, or the value state `—` when its tools were
  called but no definition rode a request, with the reason in its title: a
  Codex code-mode program reads them inside its sandbox, so 0 would read as a
  measurement of nothing.
  """
  attr :server, :map, default: nil

  attr :compact, :boolean,
    default: false,
    doc: "the tile form: 1.23M with the exact count on hover"

  attr :tool, :map, default: nil

  @spec definition_tokens(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def definition_tokens(%{server: %{definitions: "on_demand"}} = assigns), do: on_demand(assigns)

  def definition_tokens(%{tool: %{offered?: false, calls: calls}} = assigns) when calls > 0,
    do: on_demand(assigns)

  def definition_tokens(assigns) do
    assigns = assign(assigns, :tokens, (assigns.server || assigns.tool).definition_tokens)
    ~H"<.token_count count={@tokens} compact={@compact} />"
  end

  defp on_demand(assigns) do
    ~H"""
    <span
      class="text-base-content/30"
      title="Called, but definitions never sent upfront: code mode or tool search loaded them"
    >
      —
    </span>
    """
  end

  @doc "The server page for a row's key, carrying the filter."
  @spec server_path(key :: String.t(), filter :: Ixway.Query.Filter.t()) :: String.t()
  def server_path(key, filter),
    do: Filters.link(~p"/agents/mcp-servers/#{key}", filter, @filter_opts)

  defp kind_labels, do: @kind_labels

  defp scope_line(filter, nil, _report), do: ScopeLine.read(filter, nil, nil)

  defp scope_line(filter, read_at, report),
    do: ScopeLine.read(filter, {report.totals.tool_calls, "tool call"}, read_at)

  defp server_parts(servers, filter),
    do:
      Enum.map(
        servers,
        &%{label: &1.label, key: &1.key, value: &1.calls, drill: server_path(&1.key, filter)}
      )

  defp source_parts(split),
    do:
      Enum.map(
        split,
        &%{label: Map.get(kind_labels(), &1.kind, &1.kind), key: &1.kind, value: &1.calls}
      )

  defp origin_label(origin), do: Map.get(@origin_labels, origin, origin)

  @doc """
  Where a row's server is reached from, as a reader reads it: a
  client-side server by its kind, a provider-reached one by the provider —
  "Declared to Anthropic" when a request named it, "Run by Anthropic" when
  only the provider's calls did. Shared with the server page.
  """
  @spec source_label(row :: map()) :: String.t()
  def source_label(%{reach: "provider", provider: provider, declared_requests: n})
      when n > 0,
      do: "Declared to " <> provider_label(provider)

  def source_label(%{reach: "provider", provider: provider}),
    do: "Run by " <> provider_label(provider)

  def source_label(%{origin: origin}), do: origin_label(origin)

  @doc "A provider's name for a label."
  @spec provider_label(provider :: String.t() | nil) :: String.t()
  def provider_label("anthropic"), do: "Anthropic"
  def provider_label("openai"), do: "OpenAI"
  def provider_label(nil), do: "a provider"
  def provider_label(other), do: other

  # What the row's declarations name: each origin, or a connector's id.
  defp declared_origins(%{connections: connections}) do
    for %{source: "provider_declared"} = connection <- connections,
        label = connection.origin || connection.connector_id,
        uniq: true,
        do: label
  end

  # A product label from the shared vocabulary; these tables say "Other"
  # for a session whose harness was not identified.
  defp harness_label(nil), do: "Other"
  defp harness_label("other"), do: "Other"
  defp harness_label(harness), do: IxwayWeb.Terms.label(:harness, harness)

  defp transport_label("remote"), do: "Remote"
  defp transport_label("local"), do: "Local"
  defp transport_label(_unknown), do: "Unknown"

  defp transport_class("unknown"), do: "text-muted"
  defp transport_class(_known), do: nil

  defp last_call(nil), do: "—"
  defp last_call(at), do: TimeText.display(at, :short)

  defp harnesses(split) do
    split |> Enum.flat_map(&Map.keys(&1.by_harness)) |> Enum.uniq() |> Enum.sort()
  end

  # Why a table on this page is empty, and its title (`IxwayWeb.Filters.empty_reason/2`).
  defp empty_reason(filter), do: Filters.empty_reason(filter, @filter_opts)
  defp empty_title(filter, noun), do: Filters.empty_title(filter, @filter_opts, noun)
end
