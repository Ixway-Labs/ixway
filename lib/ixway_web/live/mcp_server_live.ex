defmodule IxwayWeb.MCPServerLive do
  @moduledoc """
  One MCP server in detail: what the gateway knows about how it is set up,
  its tools with what their definitions and results cost, the hosts its own
  tools were sent to, and who called it. Read by `Ixway.Observe.MCPUsage.server/3`
  under the same filter as `IxwayWeb.MCPLive`, which links here.

  ## Configuration is what the wire shows

  A server's command, URL and credentials live in harness configuration
  that never reaches the model. What the page can state is the server's
  name, how harnesses spelled it, whether a provider or vendor ran it
  (proving a remote transport), and whether its definitions were sent with
  requests or loaded on demand.

  Two sources add the transport itself, and Connections names each line's
  source. A request that declared the server to its provider (Anthropic
  `mcp_servers`, a Responses `mcp` tool) states its URL origin or
  connector, and whether it sent credentials (ADR-0296). Codex's telemetry
  names `stdio` or the configured URL's origin for each MCP call
  (`Ixway.Execution.OTLPLogs`). The tool names infer the rest. Each origin
  is placed as loopback, private or public.

  "Declared" is never "connected": a declaration is what the request asked
  for, and only the provider's own calls show the server was reached.

  ## Keys and saved links

  A client-side server keeps its name as its key, so a saved
  `/agents/mcp-servers/github` opens what it always did. A provider-reached
  server of the same name has its own `~<provider>-…` key; each page names
  the other under "Same name, reached another way", and an old link whose
  calls all turned out to be provider-reached says where they went.

  ## Population

  An aggregate page (`IxwayWeb.AccessPolicy`): people and sessions are
  named only for a reader who may see people (`AccessPolicy.org_people?/1`);
  anyone else sees their counts.
  """

  use IxwayWeb, :live_view

  import IxwayWeb.FilterComponents

  alias Ixway.Observe.MCPUsage
  alias IxwayWeb.{AsyncRead, Drill, Filters, MCPLive, Metric, ScopeLine, Terms, TimeText}

  @dims [:window, :key, :model, :org_unit, :principal]
  @filter_opts [entity: :requests, default_window: :week]

  @origin_labels %{
    "configured" => "Configured by the user",
    "connector" => "Vendor connector",
    "plugin" => "Plugin",
    "ide" => "IDE bridge",
    "provider" => "Provider-hosted"
  }

  @transport_notes %{
    "remote" => "Remote: a provider or vendor ran its calls",
    "local" => "Local: the IDE bridge runs on the machine",
    "unknown" => "Unknown: stdio or HTTP is harness configuration"
  }

  @definition_notes %{
    "sent" => "Sent with requests",
    "on_demand" => "On demand: code mode or tool search loaded them",
    "none" => "None in this window"
  }

  @impl true
  def mount(%{"server" => key}, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "MCP server")
     |> assign(:reader, IxwayWeb.AccessPolicy.link_admission(socket.assigns.current_scope))
     |> assign(:admitted, MapSet.new())
     |> assign(:key, key)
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
     # The path segment names the page's subject, not a filter.
     |> then(
       &assign(
         &1,
         :filter,
         Filters.parse(Map.drop(params, ["server"]), &1.assigns.dims, @filter_opts)
       )
     )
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
    query = Filters.to_params(params, socket.assigns.dims, @filter_opts)
    {:noreply, push_patch(socket, to: ~p"/agents/mcp-servers/#{socket.assigns.key}?#{query}")}
  end

  defp authorized_handle_event("clear", _params, socket),
    do: {:noreply, push_patch(socket, to: ~p"/agents/mcp-servers/#{socket.assigns.key}")}

  defp authorized_handle_event("refresh", _params, socket), do: {:noreply, read(socket)}

  @impl true
  def handle_async(:read, result, socket) do
    socket = AsyncRead.landed(result, socket)

    title =
      case socket.assigns[:detail] do
        %{server: %{label: label}} -> label <> " · MCP server"
        _none -> "MCP server"
      end

    {:noreply, assign(socket, :page_title, title)}
  end

  defp read(socket) do
    %{filter: filter, key: key, current_scope: caller} = socket.assigns

    AsyncRead.start(socket, fn ->
      case MCPUsage.server(filter, key) do
        nil ->
          %{detail: nil, related: MCPUsage.related(filter, key), admitted: MapSet.new()}

        detail ->
          %{detail: detail, related: detail.related, admitted: admitted(caller, detail)}
      end
    end)
  end

  # The sessions and outputs a detail lists, narrowed to those whose page
  # admits the reader (`AccessPolicy.admitted_details/2`). Read with the detail.
  defp admitted(caller, detail) do
    refs =
      for(%{id: id} <- Map.get(detail, :sessions, []), do: {:session, id}) ++
        for %{id: id} <- Map.get(detail, :outputs, []), do: {:output, id}

    IxwayWeb.AccessPolicy.admitted_details(caller, refs)
  end

  defp ctx(reader, admitted), do: %{via: :mcp, reader: reader, admitted: admitted}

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
      <.link
        id="mcp-server-back"
        navigate={Filters.link(~p"/agents/mcp-servers", @filter, @filter_opts)}
        class="link link-hover text-sm text-muted"
      >
        ← MCP servers
      </.link>
      <div class="flex flex-wrap items-center justify-between gap-3">
        <.page_heading
          title={title(@key, assigns[:detail])}
          scope={scope_line(@filter, assigns[:detail], @read_at)}
          current_scope={@current_scope}
        >
          <:info label="About this server">
            One server and the way it is reached, under the page's filter. A client-side server's
            command, URL and credentials never reach the gateway; one declared to a provider shows
            its origin, never its credentials.
          </:info>
        </.page_heading>

        <AsyncRead.status id="mcp-server" loading={@loading?} label="MCP server" />
      </div>

      <.filter_bar
        id="mcp-server-filters"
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
        clear={~p"/agents/mcp-servers/#{@key}"}
        options={@options}
      />

      <AsyncRead.failed id="mcp-server-failed" failed={@failed} label="MCP server" />

      <div
        :if={is_nil(@read_at) and !@failed}
        id="mcp-server-skeleton"
        class="space-y-2"
        role="status"
      >
        <span class="sr-only">Loading MCP server…</span>
        <span class="ix-skel is-label"></span>
        <span class="ix-skel"></span>
      </div>

      <div :if={@read_at && is_nil(@detail)} id="mcp-server-empty">
        <.empty_state
          reason={Filters.empty_reason(@filter, @filter_opts)}
          title={Filters.empty_title(@filter, @filter_opts, "calls to this server")}
        >
          <:action>
            <.link navigate={~p"/agents/mcp-servers"} class="link">See every server →</.link>
          </:action>
        </.empty_state>
        <.related_servers
          :if={assigns[:related] not in [nil, []]}
          id="mcp-server-moved"
          related={@related}
          filter={@filter}
        />
      </div>

      <div :if={@read_at && @detail} id="mcp-server-figures" class="space-y-6">
        <div class="ix-stats">
          <%!-- drill: none — one server's figures; the tables below list them --%>
          <.stat id="mcp-server-calls" label="Calls" icon="hero-wrench" tone={:hero}>
            <.metric_number value={@detail.server.calls} />
          </.stat>
          <.stat
            id="mcp-server-errors"
            label="Error rate"
            icon="hero-exclamation-triangle"
            tone={if(@detail.server.errors > 0, do: :warning, else: :neutral)}
            hint={"#{delimit(@detail.server.errors)} failed calls"}
          >
            {percent_of(@detail.server.errors, @detail.server.calls)}
          </.stat>
          <.stat
            id="mcp-server-people"
            label="People"
            icon="hero-user-group"
            hint={"#{delimit(@detail.server.sessions)} sessions"}
          >
            <.metric_number value={@detail.server.people} />
          </.stat>
          <.stat
            id="mcp-server-definition-tokens"
            label="Definition tokens"
            icon="hero-document-text"
            hint={"#{delimit(@detail.server.tools_offered)} tools sent"}
          >
            <MCPLive.definition_tokens server={@detail.server} compact />
          </.stat>
          <.stat
            id="mcp-server-result-tokens"
            label="Result tokens"
            icon="hero-arrow-uturn-left"
            hint={"#{Metric.display(carried(@detail.results), :count).text} carried"}
          >
            <.token_count count={result_total(@detail.results)} compact />
            <:info label="About result tokens">
              Input tokens of each call's result the first time a request sent it. Carried counts
              every later request that sent it again.
            </:info>
          </.stat>
        </div>

        <.panel
          id="mcp-server-config"
          title="MCP details"
          subtitle="From names, requests and telemetry"
        >
          <dl class="ix-panel-body grid grid-cols-1 gap-x-6 gap-y-3 text-sm sm:grid-cols-2">
            <.fact id="mcp-server-origin" label="Kind">
              {kind_label(@detail.server)}
            </.fact>
            <.fact id="mcp-server-transport" label="Connections" wide>
              <span
                :for={{connection, index} <- Enum.with_index(@detail.connections)}
                id={"mcp-server-connection-#{index}"}
                class="block"
              >
                <span class="font-medium">{connection_source(connection)}</span>
                <span :if={where = connection_where(connection)} class="break-all font-mono text-xs">
                  · {where}
                </span>
                <span class="text-muted">· {connection_facts(connection)}</span>
              </span>
            </.fact>
            <.fact id="mcp-server-definitions" label="Definitions">
              {Map.get(definition_notes(), @detail.server.definitions)}
            </.fact>
            <.fact id="mcp-server-harnesses" label="Harnesses">
              {harness_list(@detail.server.harnesses)}
            </.fact>

            <.fact id="mcp-server-tools" label="Tools">
              {@detail.server.tools_called} called · {@detail.server.tools_offered} sent
            </.fact>
            <.fact id="mcp-server-first" label="First call">
              {when_at(@detail.server.first_at)}
            </.fact>
            <.fact id="mcp-server-last" label="Last call">
              {when_at(@detail.server.last_at)}
            </.fact>
            <.fact id="mcp-server-names" label="Names on the wire" wide>
              <span class="flex flex-wrap gap-x-4 gap-y-1">
                <span :for={name <- @detail.server.names} class="break-all font-mono text-xs">
                  {name}
                </span>
              </span>
            </.fact>
          </dl>
        </.panel>

        <.related_servers
          :if={@detail.related != []}
          id="mcp-server-related"
          related={@detail.related}
          filter={@filter}
        />

        <.panel id="mcp-server-tools-panel" title="Calls by tool" subtitle="Calls and tokens">
          <:info label="About the tools">
            A code-mode program returns one result for all its calls, so each call takes an even
            share. On demand: called, but its definition was never sent with a request.
          </:info>
          <.live_component
            module={IxwayWeb.DataTable}
            id="mcp-server-tool-table"
            page_size={5}
            rows={tool_rows(@detail)}
            row_id={& &1.tool}
            row_drill={&tool_drill(&1, @filter, @reader)}
            sort={{:calls, :desc}}
          >
            <:col :let={row} label="Tool" sort={:tool}>
              <span class="font-mono" title={row.name}>{row.tool}</span>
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
              label="Definition tokens"
              sort={:definition_tokens}
              align="right"
              class="is-num"
            >
              <MCPLive.definition_tokens tool={row} />
            </:col>
            <:col
              :let={row}
              label="Result tokens"
              sort={:result_tokens}
              align="right"
              class="is-num"
            >
              {delimit(row.result_tokens)}
            </:col>
            <:col
              :let={row}
              label="Per call"
              sort={:per_call}
              align="right"
              class="is-num"
            >
              {if row.per_call, do: delimit(row.per_call), else: "—"}
            </:col>
            <:col
              :let={row}
              label="Carried"
              sort={:carried_tokens}
              align="right"
              class="is-num"
            >
              {delimit(row.carried_tokens)}
            </:col>
            <:col :let={row} label={Terms.measure(:last_activity)} sort={:last_at}>
              <span class="text-muted">{when_at(row.last_at)}</span>
            </:col>
          </.live_component>
        </.panel>

        <.panel id="mcp-server-endpoints" title="Endpoints" subtitle="Hosts its tools were sent to">
          <:info label="About endpoints">
            Hosts named in URLs passed to this server's browser or fetch tools. The server's own
            connections, and a stdio server's process, never reach the gateway.
          </:info>
          <p
            :if={@detail.endpoints == []}
            id="mcp-server-no-endpoints"
            class="ix-panel-body text-sm text-muted"
          >
            No URL passed to its tools in this window.
          </p>
          <.live_component
            :if={@detail.endpoints != []}
            module={IxwayWeb.DataTable}
            id="mcp-server-endpoint-table"
            page_size={5}
            rows={@detail.endpoints}
            row_id={&:erlang.phash2({&1.host, &1.category, &1.tool})}
            row_drill={&(&1.host && IxwayWeb.NetworkTargetLive.host_path(&1.host, @filter))}
            sort={{:calls, :desc}}
          >
            <:col :let={row} label="Host" sort={:host}>
              <span class="font-mono">{row.host || "not on the wire"}</span>
            </:col>
            <:col :let={row} label="Tool" sort={:tool}>
              <span class="font-mono">{row.tool}</span>
            </:col>
            <:col :let={row} label="Category" sort={:category}>{row.category}</:col>
            <:col :let={row} label="Confidence" sort={:confidence}>
              <.confidence_chip value={row.confidence} />
            </:col>
            <:col :let={row} label="Calls" sort={:calls} align="right" class="is-num">
              {delimit(row.calls)}
            </:col>
          </.live_component>
        </.panel>

        <.panel
          :if={@people?}
          id="mcp-server-people-panel"
          title="People"
          subtitle="Calls and sessions"
        >
          <:info label="About people">
            People the calls' requests resolve to. Unattributed gathers calls nobody maps to.
          </:info>
          <.live_component
            module={IxwayWeb.DataTable}
            id="mcp-server-people-table"
            page_size={5}
            rows={@detail.people}
            row_id={&(&1.id || "unattributed")}
            row_drill={&(&1.id && Drill.to({:principal, &1.id}, ctx(@reader, @admitted)))}
            sort={{:calls, :desc}}
          >
            <:col :let={row} label="Person" sort={:name}>
              {row.name || if(row.id, do: "Unnamed person", else: Terms.missing(:person))}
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
            <:col :let={row} label={Terms.measure(:last_activity)} sort={:last_at}>
              <span class="text-muted">{when_at(row.last_at)}</span>
            </:col>
          </.live_component>
        </.panel>

        <.panel :if={@people?} id="mcp-server-sessions" title="Sessions" subtitle="Latest first">
          <.live_component
            module={IxwayWeb.DataTable}
            id="mcp-server-session-table"
            page_size={5}
            rows={@detail.sessions}
            row_id={& &1.id}
            row_drill={&Drill.to({:session, &1.id}, ctx(@reader, @admitted))}
            sort={{:last_at, :desc}}
          >
            <:col :let={row} label="Session" sort={:id}>
              <.short_id value={row.id} />
            </:col>
            <:col :let={row} label={Terms.measure(:last_activity)} sort={:last_at} field={:last_at}>
              <span class="text-muted">{when_at(row.last_at)}</span>
            </:col>
            <:col :let={row} label="Person" sort={:person}>
              {row.person || Terms.missing(:person)}
            </:col>
            <:col :let={row} label="Harness" sort={:harness}>{harness_label(row.harness)}</:col>
            <:col :let={row} label="Tools">
              <span class="font-mono text-xs">{Enum.join(row.tools, ", ")}</span>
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
          </.live_component>
        </.panel>

        <p :if={!@people?} id="mcp-server-people-hidden" class="text-sm text-muted">
          People and sessions are named only for readers who may see people.
        </p>
      </div>
    </Layouts.app>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :wide, :boolean, default: false, doc: "spans both columns, for a long list"
  slot :inner_block, required: true

  defp fact(assigns) do
    ~H"""
    <div id={@id} class={["min-w-0", @wide && "sm:col-span-2"]}>
      <dt class="text-xs uppercase tracking-wide text-muted">{@label}</dt>
      <dd class="mt-0.5 break-words">{render_slot(@inner_block)}</dd>
    </div>
    """
  end

  attr :value, :any, required: true, doc: "an endpoint's confidence word, or nil"

  # `status_badge/1` speaks request outcomes only, so a confidence is a neutral
  # chip in the same badge style: a category, never warning-coloured.
  defp confidence_chip(assigns) do
    ~H"""
    <span :if={@value} class="badge badge-ghost badge-sm">
      {IxwayWeb.Terms.humanize(@value)}
    </span>
    <span :if={is_nil(@value)} class="text-base-content/30">—</span>
    """
  end

  attr :id, :string, required: true
  attr :related, :list, required: true
  attr :filter, :any, required: true

  # Rows with this server's name reached another way: where an old
  # name-only link's provider calls went, and the way back.
  defp related_servers(assigns) do
    ~H"""
    <.panel id={@id} title="Same name, reached another way" subtitle="Separate servers">
      <:info label="About related servers">
        A server a provider reaches is not the client-side server that shares its name, so each
        has its own page.
      </:info>
      <ul class="ix-panel-body space-y-1 text-sm">
        <li :for={row <- @related}>
          <.link navigate={MCPLive.server_path(row.key, @filter)} class="link">
            {row.label}
          </.link>
          <span class="text-muted">· {related_reach(row)}</span>
        </li>
      </ul>
    </.panel>
    """
  end

  defp kind_label(%{reach: "provider"} = server), do: MCPLive.source_label(server)
  defp kind_label(%{origin: origin}), do: Map.get(@origin_labels, origin, origin)

  defp related_reach(%{reach: "provider", provider: provider}),
    do: "reached by " <> MCPLive.provider_label(provider)

  defp related_reach(_row), do: "configured in a client"

  @connection_sources %{
    "client_reported" => "Reported by Codex",
    "name_inferred" => "Inferred from tool names"
  }

  defp connection_source(%{source: "provider_declared", provider: provider}),
    do: "Declared to " <> MCPLive.provider_label(provider)

  defp connection_source(%{source: source}), do: Map.get(@connection_sources, source, source)

  # The address a line names: an origin, a connector's id, or a tunnel.
  defp connection_where(%{origin: "stdio"}), do: "local process (stdio)"
  defp connection_where(%{origin: origin}) when is_binary(origin), do: origin
  defp connection_where(%{connector_id: id}) when is_binary(id), do: id
  defp connection_where(%{transport: "tunnel"}), do: "private tunnel"
  defp connection_where(_connection), do: nil

  defp connection_facts(%{source: "provider_declared"} = connection) do
    [
      transport_word(connection.transport),
      scope_word(connection.scope),
      auth_word(connection.auth_mode),
      "in #{delimit(connection.requests || 0)} requests",
      contact(connection.calls)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp connection_facts(%{source: "client_reported"} = connection),
    do:
      Enum.join(
        [scope_word(connection.scope), "#{delimit(connection.calls)} reported calls"],
        " · "
      )

  defp connection_facts(%{source: "name_inferred"} = connection) do
    note = Map.get(@transport_notes, connection.transport, "Unknown")
    if connection.calls > 0, do: note <> " · #{delimit(connection.calls)} calls", else: note
  end

  defp transport_word("url"), do: "by URL"
  defp transport_word("connector"), do: "provider connector"
  defp transport_word("tunnel"), do: "via tunnel"
  defp transport_word(_unknown), do: nil

  defp scope_word(nil), do: nil
  defp scope_word("unknown"), do: nil
  defp scope_word(scope), do: scope

  defp auth_word("token"), do: "token sent"
  defp auth_word("headers"), do: "credential headers sent"
  defp auth_word("none"), do: "no credentials"
  defp auth_word(_unknown), do: "credentials unclear"

  # A declaration proves nothing was reached; the provider's calls do.
  defp contact(0), do: "no provider call seen"
  defp contact(calls), do: "#{delimit(calls)} provider calls"

  defp definition_notes, do: @definition_notes

  defp title(_key, %{server: %{label: label}}), do: label
  defp title("unnamed:" <> _origin, _detail), do: "Unnamed MCP server"
  defp title(key, _detail), do: key

  # Tools joined to their result tokens, with a per-call figure.
  defp tool_rows(%{server: server, results: results}) do
    Enum.map(server.tools, fn tool ->
      result = Map.get(results, tool.tool, %{result_tokens: 0, carried_tokens: 0})

      tool
      |> Map.merge(result)
      |> Map.put(:per_call, if(tool.calls > 0, do: round(result.result_tokens / tool.calls)))
    end)
  end

  # A tool whose definition was sent opens its tokens on the composition
  # page; a code-mode call's tokens sit under the program there, not the tool.
  defp tool_drill(%{offered?: true, name: name}, filter, reader) when is_binary(name),
    do: Drill.to({:tool, name, filter}, %{via: :mcp, reader: reader})

  defp tool_drill(_row, _filter, _reader), do: nil

  defp result_total(results),
    do: results |> Map.values() |> Enum.map(& &1.result_tokens) |> Enum.sum()

  defp carried(results),
    do: results |> Map.values() |> Enum.map(& &1.carried_tokens) |> Enum.sum()

  defp harness_list([]), do: "—"
  defp harness_list(harnesses), do: Enum.map_join(harnesses, ", ", &harness_label/1)

  # A product label from the shared vocabulary; these tables say "Other"
  # for a session whose harness was not identified.
  defp harness_label(nil), do: "Other"
  defp harness_label("other"), do: "Other"
  defp harness_label(harness), do: IxwayWeb.Terms.label(:harness, harness)

  defp scope_line(filter, %{server: %{calls: calls}}, read_at),
    do: ScopeLine.read(filter, {calls, "call"}, read_at)

  defp scope_line(filter, _detail, read_at), do: ScopeLine.read(filter, nil, read_at)

  defp when_at(nil), do: "—"
  defp when_at(at), do: TimeText.display(at, :short)
end
