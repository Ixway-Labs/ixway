defmodule IxwayWeb.SessionLive.Show.Connections do
  @moduledoc "MCP servers and network destinations with the calls that contributed to them."

  use IxwayWeb, :html

  import IxwayWeb.SessionLive.Show.Calls,
    only: [
      asked_for: 1,
      call_outcome: 1,
      inspector_drawer: 1,
      ran_under: 1,
      tool_display_name: 1,
      tool_status: 1
    ]

  import IxwayWeb.SessionLive.Show.Clock, only: [stamp: 2]

  alias IxwayWeb.{Drill, NetworkLive}

  defp mcp_origin_label("configured"), do: "Configured"
  defp mcp_origin_label("connector"), do: "Vendor connector"
  defp mcp_origin_label("plugin"), do: "Plugin"
  defp mcp_origin_label("ide"), do: "IDE bridge"
  defp mcp_origin_label("provider"), do: "Provider-hosted"
  defp mcp_origin_label(_), do: "Unknown"

  defp mcp_transport_label("remote"), do: "Remote"
  defp mcp_transport_label("local"), do: "Local"
  defp mcp_transport_label(_), do: "Unknown"

  # Masu rows have one fixed height, so the server table is as tall as its
  # longest tool list needs, up to ten tools; a longer list scrolls in its cell.
  @doc "Summarizes observed calls by tool origin."
  @spec mcp_split_line(split :: [map()]) :: String.t()
  def mcp_split_line(split) do
    calls = fn kind ->
      split |> Enum.find(&(&1.kind == kind)) |> then(&((&1 && &1.calls) || 0))
    end

    "#{delimit(calls.("mcp"))} MCP calls · #{delimit(calls.("builtin"))} built-in · " <>
      "#{delimit(calls.("mcp_helper"))} MCP helper · " <>
      "#{delimit(calls.("function"))} application functions"
  end

  @doc "Reports how many calls named a network destination."
  @spec network_line(summary :: map()) :: String.t()
  def network_line(%{network_calls: calls, tool_calls: tool_calls}),
    do: "#{delimit(calls)} of #{delimit(tool_calls)} tool calls named a network destination"

  defp network_destination(%{host: nil, confidence: "dynamic"}), do: "built at run time"
  defp network_destination(%{host: nil, executed_by: "provider"}), do: "run by the provider"
  defp network_destination(%{host: nil}), do: "not named"
  defp network_destination(%{host: host, port: nil}), do: host

  defp network_destination(%{host: host, port: port}) do
    if String.contains?(host, ":"), do: "[#{host}]:#{port}", else: "#{host}:#{port}"
  end

  # The session's call rows for these ids, in the order they were issued.
  @doc "Selects matching calls in issue order with undated calls last."
  @spec calls_by_id(calls :: [map()], ids :: Enumerable.t()) :: [map()]
  def calls_by_id(calls, ids) do
    wanted = MapSet.new(ids)

    calls
    |> Enum.filter(&MapSet.member?(wanted, &1.id))
    |> sort_issued()
  end

  # One server's calls: each ref resolved to the wire call that carried it.
  # A program that called the same server twice is listed once per call.
  @doc "Resolves server references to direct and nested calls in issue order."
  @spec mcp_server_calls(calls :: [map()], refs :: [map()]) :: [map()]
  def mcp_server_calls(calls, refs) do
    by_id = Map.new(calls, &{&1.id, &1})

    refs
    |> Enum.flat_map(fn ref ->
      case Map.fetch(by_id, ref.call_id) do
        {:ok, call} -> [%{call: call, tool: ref.tool, nested?: ref.nested?}]
        :error -> []
      end
    end)
    |> Enum.sort_by(&issued_key(&1.call))
  end

  defp sort_issued(calls), do: Enum.sort_by(calls, &issued_key/1)

  # Issue order, undated calls last, ties by id so the order is stable.
  defp issued_key(%{issued_at: nil, id: id}), do: {1, 0, id}
  defp issued_key(%{issued_at: at, id: id}), do: {0, DateTime.to_unix(at, :microsecond), id}

  defp outcome_summary(calls) do
    counts = Enum.frequencies_by(calls, &tool_status/1)

    [{"error", "failed"}, {"no result", "no result"}]
    |> Enum.flat_map(fn {status, label} ->
      case Map.get(counts, status, 0) do
        0 -> []
        n -> ["#{delimit(n)} #{label}"]
      end
    end)
    |> case do
      [] when calls == [] -> "—"
      [] -> "None failed"
      parts -> Enum.join(parts, " · ")
    end
  end

  defp network_address(%{host: nil}), do: "No host named"

  defp network_address(destination) do
    scheme = destination.scheme || "scheme not stated"
    port = if destination.port, do: "port #{destination.port}", else: "default port"
    scope = NetworkLive.scope_label(destination.scope)
    "#{scheme} · #{port} · #{scope}"
  end

  defp executor_note("agent"), do: "the agent's own machine opened the connection"
  defp executor_note("provider"), do: "the model provider ran it on its side"
  defp executor_note("mcp_server"), do: "an MCP server connected on the agent's behalf"
  defp executor_note(_executor), do: "the wire does not say which side ran it"

  defp confidence_note("exact"), do: "from a structured argument such as a URL field"
  defp confidence_note("parsed"), do: "parsed from a shell command"
  defp confidence_note("implied"), do: "the program's usual destination; a mirror changes it"
  defp confidence_note("dynamic"), do: "built at run time, so no host could be read"
  defp confidence_note(_confidence), do: "not stated"

  defp network_scope_label("unknown"), do: nil
  defp network_scope_label(scope), do: NetworkLive.scope_label(scope)

  defp network_category_label(category), do: NetworkLive.category_label(category)
  defp network_executor_label(executor), do: NetworkLive.executor_label(executor)

  attr :servers, :list, required: true
  attr :selected, :string, default: nil

  @doc "Lists the MCP servers observed in this session."
  @spec mcp_servers_table(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def mcp_servers_table(assigns) do
    ~H"""
    <.live_component
      module={IxwayWeb.DataTable}
      id="mcp-servers"
      page_size={5}
      row_height={40}
      rows={@servers}
      row_id={&:erlang.phash2(&1.key)}
      row_event={&{"select_mcp", %{"key" => &1.key}}}
      row_current={&(&1.key == @selected)}
    >
      <:col :let={server} label="Server" sort={:label} width={180} class="font-medium">
        {server.label}
      </:col>
      <:col
        :let={server}
        label="Origin"
        field={:origin}
        sort={&mcp_origin_label(&1.origin)}
        width={120}
        class="text-xs"
      >
        {mcp_origin_label(server.origin)}
      </:col>
      <:col
        :let={server}
        label="Transport"
        field={:transport}
        sort={&mcp_transport_label(&1.transport)}
        hidden
        class="text-xs"
      >
        {mcp_transport_label(server.transport)}
      </:col>
      <:col :let={server} label="Calls" sort={:calls} width={108} align="right" class="is-num">
        {delimit(server.calls)}
      </:col>
      <:col :let={server} label="Errors" sort={:errors} width={112} align="right" class="is-num">
        <span :if={server.errors == 0} class="text-base-content/30">0</span>
        <span :if={server.errors > 0} class="text-error">{delimit(server.errors)}</span>
      </:col>
      <:col
        :let={server}
        label="Tools called"
        field={:tools}
        sort={&length(&1.tools)}
        width={220}
        hidden
        grow
      >
        <div class="max-h-full overflow-y-auto whitespace-normal py-1 text-xs">
          <span class="text-base-content/60">
            {ngettext("1 tool", "%{count} tools", length(server.tools))}
          </span>
          <ul class="mt-1 space-y-0.5 font-mono">
            <li :for={tool <- server.tools} class="break-all">
              {tool.tool}
              <span class="tabular-nums text-base-content/60">
                {ngettext("1 call", "%{count} calls", tool.calls)}<span
                  :if={tool.errors > 0}
                  class="text-error"
                >, {tool.errors} failed</span>
              </span>
            </li>
          </ul>
        </div>
      </:col>
    </.live_component>
    """
  end

  attr :destinations, :list, required: true
  attr :selected, :string, default: nil

  @doc "Lists named and inferred destinations and their execution context."
  @spec network_table(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def network_table(assigns) do
    ~H"""
    <.live_component
      module={IxwayWeb.DataTable}
      id="network-destinations"
      page_size={5}
      row_height={40}
      rows={@destinations}
      row_id={&:erlang.phash2(&1.key)}
      row_event={&{"select_network", %{"key" => &1.key}}}
      row_current={&(&1.key == @selected)}
    >
      <:col
        :let={destination}
        label="Destination"
        field={:destination}
        sort={&network_destination/1}
        width={184}
      >
        <span class="block truncate font-mono leading-tight" title={network_destination(destination)}>
          {network_destination(destination)}
        </span>
        <span
          :if={label = network_scope_label(destination.scope)}
          class="block text-xs text-base-content/60"
        >
          {label}
        </span>
      </:col>
      <:col
        :let={destination}
        label="Category"
        field={:category}
        sort={&network_category_label(&1.category)}
        width={124}
        class="text-xs"
      >
        {network_category_label(destination.category)}
      </:col>
      <:col :let={destination} label="Via" sort={:via} width={92} class="font-mono text-xs">
        {destination.via}
      </:col>
      <:col
        :let={destination}
        label="Executed by"
        field={:executed_by}
        sort={&network_executor_label(&1.executed_by)}
        hidden
        class="text-xs"
      >
        {network_executor_label(destination.executed_by)}
      </:col>
      <:col :let={destination} label="Calls" sort={:calls} width={108} align="right" class="is-num">
        {delimit(destination.calls)}
      </:col>
      <:col
        :let={destination}
        label="Errors"
        sort={:errors}
        width={112}
        hidden
        align="right"
        class="is-num"
      >
        <span :if={destination.errors == 0} class="text-base-content/30">0</span>
        <span :if={destination.errors > 0} class="text-error">
          {delimit(destination.errors)}
        </span>
      </:col>
    </.live_component>
    """
  end

  attr :destination, :map, required: true
  attr :calls, :list, required: true
  attr :specifics, :map, default: %{}
  attr :session_id, :string, required: true
  attr :via, :atom, default: nil
  attr :clock, :string, default: "elapsed"

  # One destination's calls. Everything here is what the stored target and
  # the call rows already say — the address's shape, who connected and how
  # sure the reading is — plus what each call asked for when its arguments
  # were retained.
  @doc "Shows the selected destination with the available request details."
  @spec network_inspector(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def network_inspector(assigns) do
    ~H"""
    <.inspector_drawer
      id="network-inspector"
      label={"Calls to " <> network_destination(@destination)}
      close={JS.push("select_network", value: %{key: @destination.key})}
    >
      <:title><span class="font-mono">{network_destination(@destination)}</span></:title>
      <:subtitle>
        {network_category_label(@destination.category)} via
        <span class="font-mono">{@destination.via}</span>
      </:subtitle>
      <dl class="grid grid-cols-1 gap-x-6 gap-y-2 text-xs sm:grid-cols-2">
        <div id="network-inspector-address">
          <dt class="text-base-content/60">Address</dt>
          <dd>{network_address(@destination)}</dd>
        </div>
        <div id="network-inspector-outcomes">
          <dt class="text-base-content/60">Outcomes</dt>
          <dd class="tabular-nums">{outcome_summary(@calls)}</dd>
        </div>
        <div id="network-inspector-executor">
          <dt class="text-base-content/60">Connected from</dt>
          <dd>
            {network_executor_label(@destination.executed_by)}
            <span class="text-base-content/60">— {executor_note(@destination.executed_by)}</span>
          </dd>
        </div>
        <div id="network-inspector-confidence">
          <dt class="text-base-content/60">How it was read</dt>
          <dd>
            {String.capitalize(@destination.confidence)}
            <span class="text-base-content/60">— {confidence_note(@destination.confidence)}</span>
          </dd>
        </div>
      </dl>
      <.inspector_calls
        id="network-inspector-calls"
        calls={Enum.map(@calls, &%{call: &1, tool: nil, nested?: false})}
        specifics={@specifics}
        expected={@destination.calls}
        session_id={@session_id}
        via={@via}
        clock={@clock}
      />
    </.inspector_drawer>
    """
  end

  attr :server, :map, required: true
  attr :calls, :list, required: true
  attr :session_id, :string, required: true
  attr :via, :atom, default: nil
  attr :clock, :string, default: "elapsed"

  # One MCP server's calls: per call the tool, when, and what it cost, and a
  # link to the call's own detail, where its arguments open behind the
  # input toggle.
  @doc "Shows the selected server and the calls attributed to it."
  @spec mcp_inspector(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def mcp_inspector(assigns) do
    ~H"""
    <.inspector_drawer
      id="mcp-inspector"
      label={"Calls to " <> @server.label}
      close={JS.push("select_mcp", value: %{key: @server.key})}
    >
      <:title>{@server.label}</:title>
      <:subtitle>
        {mcp_origin_label(@server.origin)} · {mcp_transport_label(@server.transport)}
      </:subtitle>
      <dl class="grid grid-cols-1 gap-x-6 gap-y-2 text-xs sm:grid-cols-2">
        <div id="mcp-inspector-tools">
          <dt class="text-base-content/60">Tools called</dt>
          <dd class="tabular-nums">{delimit(@server.tools_called)}</dd>
        </div>
        <div id="mcp-inspector-outcomes">
          <dt class="text-base-content/60">Outcomes</dt>
          <dd class="tabular-nums">{outcome_summary(Enum.map(@calls, & &1.call))}</dd>
        </div>
        <div :if={@server.naming} id="mcp-inspector-naming">
          <dt class="text-base-content/60">Named by</dt>
          <dd class="font-mono">{@server.naming}</dd>
        </div>
        <div :if={Enum.any?(@calls, & &1.nested?)} id="mcp-inspector-programs">
          <dt class="text-base-content/60">From code-mode programs</dt>
          <dd class="tabular-nums">{delimit(Enum.count(@calls, & &1.nested?))}</dd>
        </div>
      </dl>
      <.inspector_calls
        id="mcp-inspector-calls"
        calls={@calls}
        expected={@server.calls}
        session_id={@session_id}
        via={@via}
        clock={@clock}
      />
    </.inspector_drawer>
    """
  end

  attr :id, :string, required: true

  attr :calls, :list,
    required: true,
    doc: "`%{call:, tool:, nested?:}`, `tool` nil for the call's own name"

  attr :expected, :integer, required: true

  attr :specifics, :map,
    default: nil,
    doc: "call id => `NetworkSpecifics`; nil when the inspector reads none"

  attr :session_id, :string, required: true
  attr :via, :atom, default: nil
  attr :clock, :string, default: "elapsed"

  # The calls an inspector lists, in the order they were issued, one block
  # each. A line says only what is known: an outcome only when it failed or
  # never came back, "ran under" only when something claimed the call. Each
  # opens its row in the Tool calls table.
  defp inspector_calls(assigns) do
    assigns =
      assign(
        assigns,
        :none_retained?,
        is_map(assigns.specifics) and assigns.calls != [] and
          not Enum.any?(assigns.calls, &Map.has_key?(assigns.specifics, &1.call.id))
      )

    ~H"""
    <section aria-label="Calls" class="space-y-2">
      <h3 class="ix-label">
        {ngettext("1 call", "%{count} calls", length(@calls))}
      </h3>
      <p :if={@none_retained?} id={"#{@id}-not-retained"} class="text-xs text-base-content/60">
        Arguments not stored, so no query or URL to show. Only the host was kept.
      </p>
      <ol id={@id} class="divide-y divide-base-300 rounded-box border border-base-300">
        <li
          :for={%{call: call} = entry <- @calls}
          id={"#{@id}-#{call.id}"}
          class="space-y-1 px-3 py-2"
        >
          <div class="flex flex-wrap items-baseline justify-between gap-x-3">
            <span>
              <.link
                navigate={Drill.to({:session, @session_id, call: call.id}, %{via: @via})}
                class="link link-hover font-mono font-medium"
                title="Open this call's detail, with its arguments"
              >
                {entry.tool || tool_display_name(call)}
              </.link>
              <span :if={entry.nested?} class="text-xs text-base-content/60">in a program</span>
            </span>
            <span class="text-xs tabular-nums text-base-content/60">
              <span :if={call.issued_at}>{stamp(call.issued_at, @clock)}</span>
              <span :if={is_nil(call.issued_at)}>issue time unavailable</span>
            </span>
          </div>
          <.asked_for
            :if={@specifics && Map.get(@specifics, call.id)}
            id={"#{@id}-#{call.id}-asked"}
            specifics={Map.get(@specifics, call.id)}
          />
          <div class="flex flex-wrap items-center gap-x-3 gap-y-0.5 text-xs tabular-nums text-base-content/70">
            <.call_outcome call={call} mode={:line} />
            <span :if={call.result_chars}>{delimit(call.result_chars)} chars back</span>
            <span :if={call.duration_ms}><.duration ms={call.duration_ms} /> round trip</span>
            <span
              :if={call.repeats > 1}
              title="Same tool and arguments, this many times in the session"
            >
              ×{call.repeats} in session
            </span>
            <.ran_under :if={Map.get(call, :ran_under)} attribution={call.ran_under} />
          </div>
        </li>
      </ol>
      <p
        :if={length(@calls) < @expected}
        id={"#{@id}-missing"}
        class="text-xs text-base-content/60"
      >
        {ngettext(
          "1 counted call has no row in this session's tool calls yet.",
          "%{count} counted calls have no row in this session's tool calls yet.",
          @expected - length(@calls)
        )}
      </p>
    </section>
    """
  end
end
