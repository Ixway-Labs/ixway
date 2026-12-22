defmodule IxwayWeb.NetworkTargetLive do
  @moduledoc """
  One network host, or one category of network action, in detail: how the
  calls reached it (tool, program, executor, port, confidence), the hosts a
  category named, and who made the calls. Read by
  `Ixway.Observe.NetworkUsage.detail/3` under the same filter as
  `IxwayWeb.NetworkLive`, which links here.

  ## A category is where unnamed destinations live

  A provider's search, a configured git remote or `curl "$URL"` names no
  host, so on the list page those calls are only a count. A category's page
  lists the tools and sessions behind them.

  ## Population

  An aggregate page (`IxwayWeb.AccessPolicy`): people and sessions are named
  only for a reader who may see people (`AccessPolicy.org_people?/1`);
  anyone else sees their counts. Hosts are connection metadata, shown as on
  the list page.
  """

  use IxwayWeb, :live_view

  import IxwayWeb.FilterComponents

  alias Ixway.Observe.{MCPUsage, NetworkUsage, ToolSource}
  alias IxwayWeb.{AsyncRead, Drill, Filters, MCPLive, NetworkLive, ScopeLine, Terms, TimeText}
  alias Plug.Conn.Query

  @dims [:window, :key, :model, :org_unit, :principal]
  @filter_opts [entity: :requests, default_window: :week]

  @impl true
  def mount(params, _session, socket) do
    {:ok,
     socket
     |> assign(:subject, subject(socket.assigns.live_action, params))
     |> Filters.assign_reader_dims(@dims, :requests)
     |> assign(:filter_opts, @filter_opts)
     |> assign(:presets, Filters.org_presets())
     |> then(&assign(&1, :page_title, title(&1.assigns.subject)))
     |> assign(:reader, IxwayWeb.AccessPolicy.link_admission(socket.assigns.current_scope))
     |> assign(:admitted, MapSet.new())
     |> AsyncRead.init()}
  end

  defp subject(:host, %{"host" => host}), do: {:host, host}
  defp subject(:category, %{"category" => category}), do: {:category, category}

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
         Filters.parse(Map.drop(params, ~w(host category)), &1.assigns.dims, @filter_opts)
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

    {:noreply,
     push_patch(socket,
       to: subject_path(socket.assigns.subject) <> "?" <> Query.encode(query)
     )}
  end

  defp authorized_handle_event("clear", _params, socket),
    do: {:noreply, push_patch(socket, to: subject_path(socket.assigns.subject))}

  defp authorized_handle_event("refresh", _params, socket), do: {:noreply, read(socket)}

  @impl true
  def handle_async(:read, result, socket), do: {:noreply, AsyncRead.landed(result, socket)}

  defp read(socket) do
    %{filter: filter, subject: subject} = socket.assigns
    caller = socket.assigns.current_scope

    AsyncRead.start(socket, fn ->
      detail = NetworkUsage.detail(filter, subject)
      %{detail: detail, admitted: admitted(caller, detail)}
    end)
  end

  # The sessions and outputs a detail lists, narrowed to those whose page
  # admits the reader (`AccessPolicy.admitted_details/2`). Read with the detail.
  defp admitted(_caller, nil), do: MapSet.new()

  defp admitted(caller, detail) do
    refs =
      for(%{id: id} <- Map.get(detail, :sessions, []), do: {:session, id}) ++
        for %{id: id} <- Map.get(detail, :outputs, []), do: {:output, id}

    IxwayWeb.AccessPolicy.admitted_details(caller, refs)
  end

  defp ctx(reader, admitted), do: %{via: :network, reader: reader, admitted: admitted}

  @doc "A host's page, carrying the filter."
  @spec host_path(host :: String.t(), filter :: Ixway.Query.Filter.t()) :: String.t()
  def host_path(host, filter), do: Filters.link(subject_path({:host, host}), filter, @filter_opts)

  @doc "A category's page, carrying the filter."
  @spec category_path(category :: String.t(), filter :: Ixway.Query.Filter.t()) :: String.t()
  def category_path(category, filter),
    do: Filters.link(subject_path({:category, category}), filter, @filter_opts)

  defp subject_path({:host, host}), do: ~p"/agents/network/hosts/#{host}"
  defp subject_path({:category, category}), do: ~p"/agents/network/categories/#{category}"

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
      <.link
        id="network-target-back"
        navigate={Filters.link(~p"/agents/network", @filter, @filter_opts)}
        class="link link-hover text-sm text-muted"
      >
        ← Network
      </.link>
      <div class="flex flex-wrap items-center justify-between gap-3">
        <.page_heading
          title={heading(@subject)}
          scope={scope_line(@filter, assigns[:detail], @read_at)}
          current_scope={@current_scope}
        >
          <:info :if={match?({:host, _}, @subject)} label="About this host">
            Calls whose arguments named this host. Only the host is kept, never the URL, query or
            credentials; whether it connected is not on the wire.
          </:info>
          <:info :if={match?({:category, _}, @subject)} label="About this category">
            Every call of this kind, with or without a host. Without a host: the wire did not carry
            the destination.
          </:info>
        </.page_heading>

        <AsyncRead.status id="network-target" loading={@loading?} label="Network detail" />
      </div>

      <.filter_bar
        id="network-target-filters"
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
        clear={subject_path(@subject)}
        options={@options}
      />

      <AsyncRead.failed id="network-target-failed" failed={@failed} label="Network detail" />

      <div
        :if={is_nil(@read_at) and !@failed}
        id="network-target-skeleton"
        class="space-y-2"
        role="status"
      >
        <span class="sr-only">Loading network detail…</span>
        <span class="ix-skel is-label"></span>
        <span class="ix-skel"></span>
      </div>

      <div :if={@read_at && is_nil(@detail)} id="network-target-empty">
        <.empty_state
          reason={Filters.empty_reason(@filter, @filter_opts)}
          title={Filters.empty_title(@filter, @filter_opts, "calls here")}
        >
          <:action>
            <.link navigate={~p"/agents/network"} class="link">See every host →</.link>
          </:action>
        </.empty_state>
      </div>

      <div :if={@read_at && @detail} id="network-target-figures" class="space-y-6">
        <div class="ix-stats">
          <%!-- drill: none — one subject's figures; the tables below list them --%>
          <.stat id="network-target-calls" label="Calls" icon="hero-globe-alt" tone={:hero}>
            <.metric_number value={@detail.totals.calls} />
          </.stat>
          <.stat
            id="network-target-errors"
            label="Error rate"
            icon="hero-exclamation-triangle"
            tone={if(@detail.totals.errors > 0, do: :warning, else: :neutral)}
            hint={"#{delimit(@detail.totals.errors)} failed calls"}
          >
            {percent_of(@detail.totals.errors, @detail.totals.calls)}
          </.stat>
          <.stat
            id="network-target-people"
            label="People"
            icon="hero-user-group"
            hint={"#{delimit(@detail.totals.sessions)} sessions"}
          >
            <.metric_number value={@detail.totals.people} />
          </.stat>
          <.stat
            :if={match?({:category, _}, @subject)}
            id="network-target-hosts"
            label="Hosts"
            icon="hero-server-stack"
            hint={"#{delimit(unnamed_calls(@detail.hosts))} calls without one"}
          >
            <.metric_number value={Enum.count(@detail.hosts, & &1.host)} />
          </.stat>
        </div>

        <.panel id="network-target-facts" title="At a glance" subtitle="From the calls' arguments">
          <dl class="ix-panel-body grid grid-cols-1 gap-x-6 gap-y-3 text-sm sm:grid-cols-2">
            <.fact :if={@detail.scope} id="network-target-scope" label="Scope">
              {NetworkLive.scope_label(@detail.scope)}
            </.fact>
            <.fact id="network-target-categories" label="Categories">
              {@detail.methods
              |> values(:category)
              |> Enum.map_join(", ", &NetworkLive.category_label/1)}
            </.fact>
            <.fact id="network-target-ports" label="Ports and schemes">
              {ports(@detail.methods)}
            </.fact>
            <.fact id="network-target-executors" label="Executed by">
              {@detail.methods
              |> values(:executed_by)
              |> Enum.map_join(", ", &NetworkLive.executor_label/1)}
            </.fact>
            <.fact id="network-target-harnesses" label="Harnesses">
              {harness_list(@detail.harnesses)}
            </.fact>
            <.fact id="network-target-programs" label="Programs">
              <span class="break-all font-mono text-xs">
                {@detail.methods |> values(:via) |> Enum.join(", ")}
              </span>
            </.fact>
            <.fact id="network-target-first" label="First call">
              {when_at(@detail.totals.first_at)}
            </.fact>
            <.fact id="network-target-last" label={Terms.measure(:last_activity)}>
              {when_at(@detail.totals.last_at)}
            </.fact>
          </dl>
        </.panel>

        <.panel
          :if={match?({:category, _}, @subject)}
          id="network-target-host-panel"
          title="Hosts"
          subtitle="Named hosts, then calls naming none"
        >
          <.live_component
            module={IxwayWeb.DataTable}
            id="network-target-host-table"
            page_size={5}
            rows={@detail.hosts}
            row_id={&:erlang.phash2(&1.host)}
            row_drill={&(&1.host && host_path(&1.host, @filter))}
            sort={{:calls, :desc}}
          >
            <:col :let={row} label="Host" sort={:host}>
              <span :if={row.host} class="font-mono">{row.host}</span>
              <span :if={!row.host} class="text-muted">Without a host</span>
            </:col>
            <:col :let={row} label="Scope" sort={:scope}>
              {if row.host, do: NetworkLive.scope_label(row.scope), else: "—"}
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
          </.live_component>
        </.panel>

        <.panel id="network-target-methods" title="Calls by tool" subtitle="By tool and program">
          <:info label="About methods">
            The tool the agent called and the program or tool that connects. An MCP tool opens its
            server; its own further requests are not visible.
          </:info>
          <.live_component
            module={IxwayWeb.DataTable}
            id="network-target-method-table"
            page_size={5}
            rows={@detail.methods}
            row_id={
              &:erlang.phash2(
                {&1.tool_name, &1.via, &1.category, &1.host, &1.port, &1.executed_by, &1.confidence}
              )
            }
            row_drill={&mcp_server_path(&1.tool_name, @filter)}
            sort={{:calls, :desc}}
          >
            <:col :let={row} label="Tool" sort={:tool_name}>
              <span class="font-mono text-xs">{row.tool_name}</span>
            </:col>
            <:col :let={row} label="Program" sort={:via}>
              <span class="font-mono text-xs">{row.via}</span>
            </:col>
            <:col :let={row} :if={match?({:host, _}, @subject)} label="Category" sort={:category}>
              {NetworkLive.category_label(row.category)}
            </:col>
            <:col :let={row} :if={match?({:category, _}, @subject)} label="Host" sort={:host}>
              <span :if={row.host} class="font-mono text-xs">{row.host}</span>
              <span :if={!row.host} class="text-muted">—</span>
            </:col>
            <:col :let={row} label="Port" sort={:port}>{port(row)}</:col>
            <:col :let={row} label="Executed by" sort={:executed_by}>
              {NetworkLive.executor_label(row.executed_by)}
            </:col>
            <:col :let={row} label="Confidence" sort={:confidence}>
              <span :if={row.confidence} class="badge badge-ghost badge-sm">
                {IxwayWeb.Terms.humanize(row.confidence)}
              </span>
              <span :if={is_nil(row.confidence)} class="text-base-content/30">—</span>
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
            <:col :let={row} label={Terms.measure(:last_activity)} sort={:last_at}>
              <span class="text-muted">{when_at(row.last_at)}</span>
            </:col>
          </.live_component>
        </.panel>

        <.panel
          :if={@people?}
          id="network-target-people-panel"
          title="People"
          subtitle="Calls and sessions"
        >
          <:info label="About people">
            People the calls' requests resolve to. Unattributed gathers calls nobody maps to.
          </:info>
          <.live_component
            module={IxwayWeb.DataTable}
            id="network-target-people-table"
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

        <.panel :if={@people?} id="network-target-sessions" title="Sessions" subtitle="Latest first">
          <.live_component
            module={IxwayWeb.DataTable}
            id="network-target-session-table"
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

        <p :if={!@people?} id="network-target-people-hidden" class="text-sm text-muted">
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

  defp title({:host, host}), do: host <> " · Network"
  defp title({:category, category}), do: NetworkLive.category_label(category) <> " · Network"

  defp heading({:host, host}), do: host
  defp heading({:category, category}), do: NetworkLive.category_label(category)

  # An MCP tool's server page; nil for any other tool.
  defp mcp_server_path(tool_name, filter) do
    source = ToolSource.classify(tool_name)

    if ToolSource.mcp?(source),
      do: MCPLive.server_path(MCPUsage.server_key(source), filter)
  end

  defp values(rows, field),
    do:
      rows
      |> Enum.map(&Map.get(&1, field))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.sort()

  defp ports(methods) do
    case methods |> Enum.map(&port/1) |> Enum.reject(&(&1 == "—")) |> Enum.uniq() do
      [] -> "—"
      ports -> Enum.join(ports, ", ")
    end
  end

  defp port(%{scheme: nil, port: nil}), do: "—"
  defp port(%{scheme: scheme, port: nil}), do: scheme
  defp port(%{scheme: nil, port: port}), do: ":#{port}"
  defp port(%{scheme: scheme, port: port}), do: "#{scheme}:#{port}"

  defp unnamed_calls(hosts),
    do: hosts |> Enum.reject(& &1.host) |> Enum.map(& &1.calls) |> Enum.sum()

  defp harness_list([]), do: "—"
  defp harness_list(harnesses), do: Enum.map_join(harnesses, ", ", &harness_label/1)

  # A product label from the shared vocabulary; these tables say "Other"
  # for a session whose harness was not identified.
  defp harness_label(nil), do: "Other"
  defp harness_label("other"), do: "Other"
  defp harness_label(harness), do: IxwayWeb.Terms.label(:harness, harness)

  defp scope_line(filter, %{totals: %{calls: calls}}, read_at),
    do: ScopeLine.read(filter, {calls, "call"}, read_at)

  defp scope_line(filter, _detail, read_at), do: ScopeLine.read(filter, nil, read_at)

  defp when_at(nil), do: "—"
  defp when_at(at), do: TimeText.display(at, :short)
end
