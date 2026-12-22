defmodule IxwayWeb.TrafficLive do
  @moduledoc """
  The Gateway overview combines historical performance with a Hakushi destination map backed by live runtime counters and a
  bounded recent-settlement window. CSS animates only observed active paths.
  Pause freezes the displayed snapshot and stops polling; resume reloads it.
  Batch queries run asynchronously and never overlap or block map interaction.
  """
  use IxwayWeb, :live_view

  import IxwayWeb.FleetCapacityComponents

  import IxwayWeb.TrafficLive.Display
  import IxwayWeb.TrafficLive.Flow

  alias Ixway.Fleet.{PlacementExplanation, Snapshot, SubscriptionPools, Traffic}
  alias Ixway.Observe.Performance

  alias IxwayWeb.{AccessPolicy, Charts, DashboardMetrics, Filters, Metric}
  alias IxwayWeb.Gateway.{Destinations, PerformancePanel}
  alias IxwayWeb.{ScopeLine, TimeText}

  @impl true
  def mount(_params, _session, socket) do
    visible? = AccessPolicy.gateway_metadata?(socket.assigns.current_scope)
    socket = assign(socket, page_title: "Gateway overview", traffic_visible?: visible?)
    {:ok, if(visible?, do: mount_traffic(socket), else: socket)}
  end

  defp mount_traffic(socket) do
    socket =
      socket
      |> assign(
        performance_filter: nil,
        performance_report: nil,
        performance_loading: false,
        performance_failed: false,
        paused: false,
        filter: "all",
        display:
          if(get_connect_params(socket)["compact_viewport"] == true, do: "list", else: "map"),
        destination_query: "",
        selected: nil,
        focused_pool: nil,
        pool_page: 0,
        map_page: 0,
        batches: nil,
        batch_error: false,
        batch_loading: false,
        batch_due: 0,
        placement: nil,
        placement_error: false,
        placement_loading: false,
        placement_due: 0,
        placement_selected: nil,
        timer: nil
      )
      |> load_runtime()

    if connected?(socket), do: socket |> load_batches() |> load_placement() |> arm(), else: socket
  end

  @impl true
  def handle_params(params, _uri, %{assigns: %{traffic_visible?: true}} = socket) do
    filter = PerformancePanel.filter(params)

    if filter == socket.assigns.performance_filter do
      {:noreply, socket}
    else
      socket =
        assign(socket,
          performance_filter: filter,
          performance_loading: true,
          performance_failed: false
        )

      read = PerformancePanel.request(filter, DateTime.utc_now())

      {:noreply,
       if(connected?(socket),
         do:
           socket
           |> cancel_async(:performance)
           |> start_async(:performance, fn -> Performance.report(read) end),
         else: socket
       )}
    end
  end

  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  @impl true
  def handle_info(:refresh, %{assigns: %{traffic_visible?: false}} = socket),
    do: {:noreply, socket}

  def handle_info(:refresh, socket) do
    if socket.assigns.paused do
      {:noreply, socket}
    else
      socket = load_runtime(socket)

      socket =
        if System.monotonic_time(:second) >= socket.assigns.batch_due,
          do: load_batches(socket),
          else: socket

      socket =
        if System.monotonic_time(:second) >= socket.assigns.placement_due,
          do: load_placement(socket),
          else: socket

      {:noreply, arm(socket)}
    end
  end

  @impl true
  def handle_async(:performance, {:ok, report}, socket),
    do: {:noreply, assign(socket, performance_report: report, performance_loading: false)}

  def handle_async(:performance, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, performance_failed: true, performance_loading: false)}

  def handle_async(:batches, {:ok, batches}, socket) do
    socket = assign(socket, batch_loading: false)

    {:noreply,
     if(socket.assigns.paused,
       do: socket,
       else:
         assign(socket,
           batches: batches,
           batch_error: false
         )
     )}
  end

  def handle_async(:batches, {:exit, _reason}, socket) do
    {:noreply, assign(socket, batch_loading: false, batch_error: true)}
  end

  def handle_async(:placement, {:ok, placement}, socket) do
    socket = assign(socket, placement_loading: false)

    {:noreply,
     if(socket.assigns.paused,
       do: socket,
       else: assign(socket, placement: placement, placement_error: false)
     )}
  end

  def handle_async(:placement, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, placement_loading: false, placement_error: true)}

  defp authorized_handle_event("pause", _params, socket) do
    if socket.assigns.paused do
      {:noreply,
       socket
       |> assign(paused: false)
       |> load_runtime()
       |> load_batches()
       |> load_placement()
       |> arm()}
    else
      if socket.assigns.timer, do: Process.cancel_timer(socket.assigns.timer)
      {:noreply, assign(socket, paused: true, timer: nil)}
    end
  end

  defp authorized_handle_event("performance_window", params, socket) do
    query = Filters.to_params(params, [:window], PerformancePanel.filter_opts())
    {:noreply, push_patch(socket, to: ~p"/gateway?#{query}")}
  end

  defp authorized_handle_event("performance_window_clear", _params, socket),
    do: {:noreply, push_patch(socket, to: ~p"/gateway")}

  defp authorized_handle_event("filter", %{"kind" => kind}, socket)
       when kind in ~w(all local cloud unknown),
       do: {:noreply, assign(socket, filter: kind, map_page: 0, focused_pool: nil, pool_page: 0)}

  defp authorized_handle_event("display", %{"mode" => mode}, socket) when mode in ~w(map list),
    do: {:noreply, assign(socket, display: mode)}

  defp authorized_handle_event("search", %{"query" => query}, socket) when is_binary(query),
    do:
      {:noreply,
       assign(socket,
         destination_query: query |> String.slice(0, 120) |> String.trim(),
         map_page: 0
       )}

  defp authorized_handle_event("select", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.destinations ++ socket.assigns.backends, &(&1.id == id)) do
      %{pool: _} ->
        page = if socket.assigns.focused_pool == id, do: socket.assigns.pool_page, else: 0
        {:noreply, assign(socket, selected: id, focused_pool: id, pool_page: page)}

      %{id: ^id} ->
        {:noreply, assign(socket, selected: id)}

      nil ->
        {:noreply, socket}
    end
  end

  defp authorized_handle_event("overview", _params, socket),
    do: {:noreply, assign(socket, selected: nil, focused_pool: nil, pool_page: 0)}

  defp authorized_handle_event("page", %{"direction" => direction}, socket)
       when direction in ~w(next previous) do
    delta = if direction == "next", do: 1, else: -1
    field = if socket.assigns.focused_pool, do: :pool_page, else: :map_page
    {:noreply, assign(socket, field, max(0, socket.assigns[field] + delta))}
  end

  defp authorized_handle_event("inspect_request", %{"id" => id}, socket) do
    rows = if socket.assigns.placement, do: socket.assigns.placement.rows, else: []

    case Enum.find(rows, &(&1.id == id)) do
      nil -> {:noreply, socket}
      row -> {:noreply, assign(socket, placement_selected: row)}
    end
  end

  defp arm(socket) do
    if socket.assigns.timer, do: Process.cancel_timer(socket.assigns.timer)
    assign(socket, :timer, Process.send_after(self(), :refresh, 1_000))
  end

  defp load_runtime(socket) do
    {traffic, unavailable} =
      case Traffic.snapshot() do
        {:ok, snapshot} -> {snapshot, false}
        {:error, :unavailable} -> {%{backends: %{}, seconds: 0, omitted: 0}, true}
      end

    backends = Enum.map(Snapshot.runtime(), &Map.put(&1, :traffic, traffic.backends[&1.id]))

    destinations = SubscriptionPools.destinations(backends)
    focused_pool = Enum.find(destinations, &(&1.id == socket.assigns.focused_pool))

    assign(socket,
      backends: backends,
      destinations: destinations,
      focused_pool: focused_pool && focused_pool.id,
      traffic: traffic,
      traffic_unavailable: unavailable,
      updated_at: DateTime.utc_now(),
      routing_summary: routing_summary()
    )
  end

  defp routing_summary do
    case Ixway.Gateway.Registry.intents() do
      [] ->
        "No routing profiles"

      intents ->
        enforced = Enum.count(intents, &(&1.mode == :enforce))

        "#{length(intents)} routing #{if length(intents) == 1, do: "profile", else: "profiles"} · #{enforced} in enforce mode"
    end
  end

  defp load_batches(%{assigns: %{batch_loading: true}} = socket), do: socket

  defp load_batches(socket) do
    socket
    |> assign(batch_loading: true, batch_due: System.monotonic_time(:second) + 5)
    |> start_async(:batches, fn -> Snapshot.batches() end)
  end

  defp load_placement(%{assigns: %{placement_loading: true}} = socket), do: socket

  defp load_placement(socket) do
    socket
    |> assign(placement_loading: true, placement_due: System.monotonic_time(:second) + 5)
    |> start_async(:placement, fn -> PlacementExplanation.recent() end)
  end

  @impl true
  def render(%{traffic_visible?: false} = assigns), do: Destinations.overview(assigns)

  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:gateway_overview}
    >
      <div id="traffic-flow" class="space-y-5" data-paused={to_string(@paused)}>
        <.page_heading
          title="Gateway overview"
          class="sr-only"
          ask={%{page: "Gateway overview", window: "live"}}
          current_scope={@current_scope}
        />
        <%!-- The page's one scope line: the overview below is live; the performance block states its own window. --%>
        <p id="traffic-scope" class="page-scope text-xs tabular-nums text-base-content/60">
          {ScopeLine.live({length(@destinations), "destination"}, @updated_at,
            state: if(@paused, do: "paused", else: "live")
          )}
        </p>
        <PerformancePanel.summary
          filter={@performance_filter}
          report={@performance_report}
          failed={@performance_failed}
          loading={@performance_loading}
        />

        <div :if={@traffic_unavailable} id="traffic-unavailable" class="alert alert-warning">
          Recent traffic is unavailable: this node's traffic collector did not answer. The in-flight and queue counters below are collected separately and are still current. If this persists across refreshes, restart ixway on this node; the collector may not be running.
        </div>
        <div :if={@traffic.omitted > 0} id="traffic-omitted" class="alert alert-warning">
          {count(@traffic.omitted)} settlements omitted since the collector started because its backend limit was reached. Recent usage is partial.
        </div>

        <%!-- Live load above the map: load, not health (health is the error-rate badge in
             Performance). Each count is stated here once; the definitions sit behind the (i). --%>
        <section
          id="traffic-health"
          class="card border border-base-300 bg-base-100 p-4 space-y-3"
          aria-labelledby="traffic-health-heading"
        >
          <div class="flex flex-wrap items-center gap-2">
            <h2 id="traffic-health-heading" class="font-semibold">Live load</h2>
            <span
              :if={unknown_count(@backends) > 0}
              id="traffic-unknown-location"
              class="badge badge-ghost badge-sm"
            >
              {count(unknown_count(@backends))} unknown execution location
            </span>
            <.info label="About live load">
              In flight is gateway-observed across the connected fleet. Waiting to dispatch is this
              gateway node, before upstream. Batch backlog includes held and scheduled work in the shared
              database{if @batches, do: " (#{count(@batches.scheduled)} scheduled for later)"}.
              <span :if={unknown_count(@backends) > 0}>
                {count(unknown_count(@backends))} backends have unknown execution location; they are
                excluded from local/cloud totals and local-only profiles.
              </span>
            </.info>
          </div>
          <.fact_list>
            <:item label="Local in flight">
              <span id="traffic-health-local">{count(depth(@backends, :local))}</span>
            </:item>
            <:item label="Cloud in flight">
              <span id="traffic-health-cloud">{count(depth(@backends, :cloud))}</span>
            </:item>
            <:item label="Waiting to dispatch">
              <span id="traffic-health-waiting">{count(queued(@backends))}</span>
            </:item>
            <:item label="Batch backlog">
              <span id="traffic-health-backlog">{batch_backlog(@batches)}</span>
            </:item>
          </.fact_list>
        </section>

        <.destination_map
          destinations={@destinations}
          backends={@backends}
          focused_pool={@focused_pool}
          pool_page={@pool_page}
          map_page={@map_page}
          selected={@selected}
          filter={@filter}
          destination_query={@destination_query}
          paused={@paused}
          display={@display}
          traffic_unavailable={@traffic_unavailable}
          seconds={@traffic.seconds}
          hub_rate={hub_rate(@traffic, @traffic_unavailable)}
          hub_settled={hub_settled(@traffic, @traffic_unavailable)}
        />

        <div class="grid grid-cols-1 gap-5 xl:grid-cols-[minmax(0,1fr)_minmax(0,1.5fr)]">
          <section
            id="traffic-batches"
            class="card min-w-0 border border-base-300 bg-base-100 p-5 space-y-4"
          >
            <div class="flex items-center justify-between gap-3">
              <div class="flex min-w-0 items-center gap-2">
                <h2 class="font-semibold">Batch inference</h2>
                <.info label="About batch counts">
                  Ready means due for execution; disabled batches do not dispatch. Running includes
                  worker preparation and capacity waits, so it overlaps gateway activity. Scheduled
                  candidates are not promised backends. Provider-native batch queues are not
                  observed. The backlog total is under Live load.
                </.info>
              </div>
              <.chip :if={@batches} value={if @batches.enabled, do: :enabled, else: :disabled} />
            </div>
            <p :if={@batch_error} id="traffic-batch-error" role="status" class="text-sm text-warning">
              Queue refresh failed. {if @batches,
                do: "Showing the last successful snapshot.",
                else: "Queue depth is unavailable."}
            </p>
            <div :if={@batches} class="space-y-4">
              <.fact_list id="traffic-batch-counts">
                <:item label="Ready">{count(@batches.ready)}</:item>
                <:item label="Scheduled">{count(@batches.scheduled)}</:item>
                <:item label="Running">{count(@batches.running)}</:item>
                <:item label="Collecting">{count(@batches.collecting)}</:item>
                <:item label="Paused">{count(@batches.paused)}</:item>
                <:item label="Oldest pending item">{latency(@batches.oldest_ms)}</:item>
                <:item label="Configured worker slots / node">{count(@batches.concurrency)}</:item>
              </.fact_list>
              <p :if={@batches.retiring > 0} class="text-sm text-base-content/70">
                {count(@batches.retiring)} expired or cancelled awaiting cleanup
              </p>
              <p class="text-xs text-base-content/60">
                Snapshot {TimeText.display(@batches.sampled_at, :clock)} · refreshes every 5s.
              </p>
            </div>
            <div :if={!@batches and !@batch_error} class="space-y-2" role="status">
              <span class="sr-only">Loading durable work…</span>
              <span class="ix-skel is-label"></span>
              <span class="ix-skel"></span>
              <span class="ix-skel"></span>
            </div>
            <.link id="traffic-open-queue" navigate={~p"/gateway/queue"} class="link text-sm">Open jobs →</.link>
          </section>

          <.destination_details
            detail={selected_destination(@selected, @destinations, @backends)}
            backends={@backends}
            seconds={@traffic.seconds}
            traffic_unavailable={@traffic_unavailable}
          />
        </div>
        <section id="traffic-placement" class="card border border-base-300 bg-base-100 p-5 space-y-4">
          <div class="flex flex-wrap items-center justify-between gap-3">
            <h2 class="font-semibold">Placement decisions & shadow proposals</h2>
            <.link navigate="/routing?window=hour" class="btn btn-ghost btn-sm">All routing decisions</.link>
          </div>
          <p
            :if={@placement_error}
            id="traffic-placement-error"
            role="status"
            class="text-sm text-warning"
          >
            Decision refresh failed. {if @placement,
              do: "Showing the last successful sample.",
              else: "Recorded placement evidence is unavailable."}
          </p>
          <div :if={!@placement and !@placement_error} class="space-y-2" role="status">
            <span class="sr-only">Loading recorded placement evidence…</span>
            <span class="ix-skel is-label"></span>
            <span class="ix-skel"></span>
            <span class="ix-skel"></span>
          </div>
          <div :if={@placement} class="space-y-4">
            <.fact_list id="traffic-placement-summary">
              <:item label="Sampled decisions">{count(@placement.summary.sampled)}</:item>
              <:item label="Placement recorded">{count(@placement.summary.recorded)}</:item>
              <:item label="Shadow head changes">{count(@placement.summary.shadow_changed)}</:item>
              <:item label="Enforced decisions">{count(@placement.summary.enforced)}</:item>
              <:item label="Evidence declines">{count(@placement.summary.declined)}</:item>
              <:item label="Pin overrides">{count(@placement.summary.pin_overrides)}</:item>
            </.fact_list>
            <p class="inline-flex items-center gap-1 text-xs text-base-content/60">
              Sample {TimeText.display(@placement.sampled_at, :clock)} · last 15 minutes
              <.info label="About this sample" id="traffic-placement-coverage">
                Latest {count(@placement.limit)} routed settlements within 15 minutes; this sample contains {count(
                  @placement.summary.sampled
                )} decisions, including {count(@placement.summary.shadow)} in shadow ({count(
                  @placement.summary.shadow_comparable
                )} with both heads recorded). Counts describe this bounded sample, not all traffic. Shadow proposals and predicted latency do not measure speedup or savings. {count(
                  @placement.summary.cloud_fallbacks
                )} relays to recorded cloud backends followed a recorded local attempt. Refreshes every 5s.
              </.info>
            </p>
            <p
              :if={@placement.rows == []}
              id="traffic-placement-empty"
              class="text-sm text-base-content/60"
            >
              No routed settlements were recorded in this window.
              <.link navigate={IxwayWeb.Configure.path("routing", [], "routing")} class="link">Configure placement →</.link>
            </p>
            <div :if={@placement.rows != []} class="ix-scroll-x overflow-x-auto">
              <.live_component
                module={IxwayWeb.DataTable}
                id="traffic-placement-decisions"
                rows={placement_rows(@placement.rows)}
                row_id={& &1.id}
                row_drill={&IxwayWeb.Drill.to({:request, &1.id}, %{via: :traffic})}
              >
                <:col :let={row} label="Request" sort={:requested_at}>
                  <span class="text-xs">{TimeText.display(row.requested_at, :clock)}</span>
                  <span class="sr-only">Open recorded request {row.id}</span>
                </:col>
                <:col
                  :let={row}
                  label="Profile / mode"
                  sort={& &1.explanation.intent}
                  field={:profile}
                >
                  {row.explanation.intent || "No profile"}
                  <span class="badge badge-ghost badge-xs">{row.explanation.mode}</span>
                </:col>
                <:col
                  :let={row}
                  label="Recorded relay"
                  sort={&target_text(&1.explanation.relayed)}
                  field={:relayed}
                >
                  <span class="text-xs break-all">{target_text(row.explanation.relayed)}</span>
                </:col>
                <:col
                  :let={row}
                  label="Proposed first backend"
                  sort={&target_text(&1.explanation.proposed)}
                  field={:proposed}
                >
                  <span class="text-xs break-all">{target_text(row.explanation.proposed)}</span>
                </:col>
                <:col :let={row} label="TTFT" sort={:ttft_ms}>
                  {latency(row.ttft_ms)}
                </:col>
                <:col :let={row} label="Upstream TTFT" sort={:upstream_ttft_ms}>
                  {latency(row.upstream_ttft_ms)}
                </:col>
                <:col :let={row} label="Explanation">
                  <button
                    id={"traffic-placement-inspect-#{row.id}"}
                    phx-click="inspect_request"
                    phx-value-id={row.id}
                    class="btn btn-xs btn-ghost"
                  >Explain</button>
                </:col>
              </.live_component>
              <p class="inline-flex items-center gap-1 text-xs text-base-content/60">
                Latest {count(length(placement_rows(@placement.rows)))} sample rows
                <.info label="About TTFT measurements">
                  TTFT runs from request start and includes gateway waits and fallback; upstream TTFT runs from the served attempt's upstream start and includes transport and engine work. A relayed response may still have been interrupted. Neither measurement isolates engine prefill.
                </.info>
              </p>
            </div>
          </div>
          <.placement_detail :if={@placement_selected} row={@placement_selected} />
        </section>
      </div>
      <section
        id="traffic-routing-summary"
        class="rounded-box border border-base-300 bg-base-100 px-5 py-3 text-sm flex flex-wrap items-center justify-between gap-3"
      >
        <span id="traffic-routing-profiles-summary">{@routing_summary}</span>
        <.link
          id="traffic-configure-routing"
          navigate={IxwayWeb.Configure.path("routing", [], "routing")}
          class="link link-primary"
        >Open routing profiles →</.link>
      </section>
    </Layouts.app>
    """
  end

  @doc "Rejects graph edits because the canvas displays observed traffic."
  @spec refuse_canvas_change(change :: term(), context :: term()) :: {:error, String.t()}

  def refuse_canvas_change(_change, _context), do: {:error, "Traffic is an observed view."}

  # Only fields already displayed by the map cross into the graph's node
  # data. Snapshot internals and connection configuration never enter it.
  defp placement_rows(rows), do: Enum.take(rows, 12)

  defp selected_destination(nil, _destinations, _backends), do: nil

  defp selected_destination(id, destinations, backends) do
    members = Enum.flat_map(destinations, &Map.get(&1, :members, []))
    Enum.find(destinations ++ members ++ backends, &(&1.id == id))
  end

  defp destination_details(assigns) do
    ~H"""
    <section
      id="destination-detail"
      class="card min-w-0 border border-base-300 bg-base-100 p-5 space-y-4"
      aria-label="Backend details"
    >
      <div :if={!@detail} class="space-y-4">
        <h2 class="font-semibold">All backends</h2>
        <p class="text-xs text-muted">Live load across {count(length(@backends))} backends.</p>
        <.fact_list id="traffic-overview-load">
          <:item label="Mean in flight">{mean_count(@backends, :in_flight)}</:item>
          <:item label="Mean waiting per resource">
            {mean_count(Enum.uniq_by(@backends, & &1.resource_key), :queued)}
          </:item>
        </.fact_list>
        <.recent_metrics
          traffic={SubscriptionPools.aggregate_traffic(Enum.map(@backends, & &1.traffic))}
          seconds={@seconds}
          unavailable={@traffic_unavailable}
        />
      </div>
      <button :if={@detail} type="button" phx-click="overview" class="link self-start text-sm">
        All backends
      </button>
      <div
        :if={@detail && Map.has_key?(@detail, :pool)}
        id="traffic-pool-detail"
        class="space-y-4"
      >
        <div class="flex flex-wrap justify-between gap-3">
          <div>
            <h2 class="font-semibold break-words">{@detail.label}</h2>
            <p class="mt-1 flex flex-wrap items-center gap-1 text-xs text-muted">
              <.chip>{pool_scope_label(@detail.pool["scope"])}</.chip>
              <.chip value={@detail.pool["type"]} />
            </p>
          </div>
          <.link
            id="traffic-manage-pool"
            navigate="/configure/providers?tab=pools#subscription-pool-management"
            class="btn btn-sm btn-ghost"
          >Manage pools</.link>
        </div>
        <.fact_list id="traffic-pool-load">
          <:item label="In flight">{count(@detail.in_flight)}</:item>
          <:item label="Waiting here">{count(@detail.queued)}</:item>
        </.fact_list>
        <Charts.meter
          id="traffic-pool-quota"
          label="Mean quota"
          value={quota_used(@detail.remaining)}
          unit={:percent}
        />
        <p id="traffic-pool-quota-coverage" class="text-xs text-muted">
          {quota_coverage(@detail.quota_known, @detail.quota_total)}
        </p>
        <div class="flex items-center gap-2 text-xs text-muted">
          <span>Member activity, last {@seconds}s · pools may overlap</span>
          <.info label="About pool measurements">
            Member activity includes all routes through these accounts and can overlap another pool.
            Page totals count each backend once. Percentages are plan fractions, not tokens or dollars.
          </.info>
        </div>
        <.fact_list :if={@detail.traffic} id="traffic-pool-activity">
          <:item label="Settled">{count(@detail.traffic.count)}</:item>
          <:item label="TTFT mean">{latency(@detail.traffic.ttft_ms)}</:item>
          <:item label="UNPRICED requests">{count(@detail.traffic.unpriced)}</:item>
        </.fact_list>
        <.live_component
          module={IxwayWeb.DataTable}
          id="traffic-pool-members"
          page_key={{@detail.profile, Enum.map(@detail.members, & &1.id)}}
          rows={@detail.members}
          row_id={& &1.id}
          paginate={true}
        >
          <:col :let={b} label="Backend" sort={:id}>
            <button type="button" phx-click="select" phx-value-id={b.id} class="link">{b.label}</button>
          </:col>
          <:col :let={b} label="In flight" sort={:in_flight}>{count(b.in_flight)}</:col>
          <:col :let={b} label="Waiting" sort={:queued}>{count(b.queued)}</:col>
          <:col :let={b} label="Quota used" sort={&quota_used(&1.remaining)} class="w-40">
            <Charts.meter
              id={"traffic-pool-member-quota-#{b.id}"}
              value={quota_used(b.remaining)}
              unit={:percent}
              size={:compact}
            />
          </:col>
        </.live_component>
        <.link
          navigate={"/configure/routing?tab=profiles&profile=#{@detail.profile}"}
          class="link text-sm"
        >Open routing profile →</.link>
      </div>
      <div :if={@detail && !Map.has_key?(@detail, :pool)} class="space-y-4">
        <div class="flex flex-wrap justify-between gap-3">
          <div>
            <h2 class="font-semibold break-all">{@detail.id}</h2>
            <p class="mt-1 flex flex-wrap items-center gap-1 text-xs">
              <.route_chip side={@detail.kind} />
              <.chip value={@detail.engine} title="Engine" />
              <.chip value={@detail.provider} title="Provider" />
            </p>
          </div>
          <.link
            navigate={~p"/requests?backend=#{@detail.id}&window=hour"}
            class="btn btn-sm btn-ghost"
          >Requests <.icon name="hero-arrow-up-right" class="size-4" /></.link>
        </div>
        <.fact_list id="traffic-backend-load">
          <:item label="In flight">{count(@detail.in_flight)}</:item>
          <:item label="Resource waiting here">{count(@detail.queued)}</:item>
          <:item label="Advisory parallelism">{count(@detail.parallel)}</:item>
          <:item label="Lifecycle" hint="Only ready backends accept new work">
            <.chip id="traffic-backend-lifecycle" value={@detail.lifecycle} />
          </:item>
        </.fact_list>
        <div
          :if={Map.has_key?(@detail, :quota_windows)}
          id="traffic-member-quota"
          class="space-y-2"
        >
          <h3 class="text-sm font-medium">Subscription quota</h3>
          <Charts.meter
            id="traffic-member-quota-limiting"
            label="Limiting window"
            value={quota_used(@detail.remaining)}
            unit={:percent}
          />
          <div :for={{window, index} <- Enum.with_index(@detail.quota_windows)} class="space-y-1">
            <Charts.meter
              id={"traffic-member-quota-window-#{index}"}
              label={window["name"]}
              value={window_used(window["used_percent"])}
              unit={:percent}
            />
            <p class="text-xs text-muted">Resets {quota_reset(window["reset_at"])}</p>
          </div>
        </div>
        <.resource_reservation id="traffic-resource-reservation" runtime={@detail} />
        <.engine_observation
          id="traffic-engine-observation"
          capacity={@detail.engine_capacity}
          adapter={@detail.observation_adapter}
          workload_scope={@detail.workload_scope}
        />
        <.recent_metrics
          traffic={@detail.traffic}
          seconds={@seconds}
          unavailable={@traffic_unavailable}
        />
      </div>
    </section>
    """
  end

  defp mean_count([], _field), do: "—"

  defp mean_count(rows, field) do
    case total_known(rows, field) do
      nil -> "—"
      total -> Float.round(total / length(rows), 1)
    end
  end

  defp recent_metrics(assigns) do
    ~H"""
    <div>
      <div :if={@traffic} class="space-y-3" id="traffic-recent-metrics">
        <div class="flex items-center justify-between gap-3 text-xs text-base-content/60">
          <span>Settled per second, last {@seconds}s</span>
          <Charts.spark
            id="traffic-recent-spark"
            points={@traffic.series}
            unit={:count}
            label="Settled requests per second"
          />
        </div>
        <.fact_list>
          <:item label="TTFT mean">{latency(@traffic.ttft_ms)}</:item>
          <:item label="Duration mean">{latency(@traffic.duration_ms)}</:item>
          <:item label="Settled">{count(@traffic.count)}</:item>
          <:item label="Errors / interrupted">{count(@traffic.errors)}</:item>
          <:item label={IxwayWeb.Terms.measure(:output)}>
            <.token_count count={@traffic.output_tokens} />
          </:item>
          <:item label="Missing token usage">{count(@traffic.usage_missing)}</:item>
          <:item label="Spend">
            <span id="traffic-detail-spend">
              {traffic_spend(@traffic)}
              <span class="ix-facts-hint">{traffic_cost_parts(@traffic)}</span>
            </span>
          </:item>
          <:item label="UNPRICED requests">{count(@traffic.unpriced)}</:item>
        </.fact_list>
        <p class="inline-flex items-center gap-1 text-xs text-base-content/60">
          Measured over the last {@seconds}s (at most 60s) · {count(@traffic.ttft_samples)} TTFT, {count(
            @traffic.duration_samples
          )} duration samples
          <.info label="About these measurements">
            A live readout: means over the recent window, not percentiles. Latencies include only measured samples. Tokens and spend are known subtotals; unpriced requests have no inferred charge. Spend names any part the pricing policy supplied: an estimate, or requests at $0.00 by policy.
          </.info>
        </p>
      </div>
      <p :if={!@traffic} class="text-sm text-base-content/60">
        {if @unavailable,
          do: "Recent usage is unavailable.",
          else:
            "No settlements observed in the recent window. Active requests appear before their usage settles."}
      </p>
    </div>
    """
  end

  attr :row, :map, required: true

  defp placement_detail(assigns) do
    assigns = assign(assigns, :explanation, assigns.row.explanation)

    ~H"""
    <div id="traffic-placement-detail" class="rounded-lg border border-base-300 p-4 space-y-4">
      <div class="flex flex-wrap items-start justify-between gap-3">
        <div>
          <h3 class="font-semibold">{@explanation.headline}</h3>
          <p class="mt-1 text-sm">{@explanation.relay_label}</p>
        </div>
        <.link
          navigate={IxwayWeb.Drill.to({:request, @row.id}, %{via: :traffic})}
          class="btn btn-ghost btn-sm"
        >Open request</.link>
      </div>
      <p class="inline-flex items-center gap-1 text-xs text-base-content/60">
        Recorded evidence, not current state. {if @row.interrupted,
          do: "The response was interrupted."}
        <.info label="About this evidence">
          Evidence recorded for this request, not current engine state. Placement acts within reviewed model eligibility. Before-placement order may already include a model strategy; reservations, session pins and failed attempts can change which backend relays. Cloud fallback requires an eligible cloud backend.
        </.info>
      </p>
      <dl class="grid gap-3 text-sm sm:grid-cols-3">
        <div>
          <dt class="text-base-content/60">Before placement</dt><dd class="break-all">
            {target_text(@explanation.declared)}
          </dd>
        </div>
        <div>
          <dt class="text-base-content/60">Placement proposal</dt><dd class="break-all">
            {target_text(@explanation.proposed)}
          </dd>
        </div>
        <div>
          <dt class="text-base-content/60">Local-first preference</dt><dd>
            {if @explanation.recorded, do: to_string(@explanation.local_first), else: "Not recorded"}
          </dd>
        </div>
        <div :if={@explanation.pin_target}>
          <dt class="text-base-content/60">Recorded session pin</dt><dd class="break-all">
            {target_text(@explanation.pin_target)}
          </dd>
        </div>
      </dl>
      <ul
        :if={@explanation.constraints != []}
        class="list-disc pl-5 text-sm space-y-1"
        aria-label="Recorded policy constraints"
      >
        <li :for={constraint <- @explanation.constraints}>{constraint}</li>
      </ul>
      <ul
        :if={@explanation.reasons != []}
        class="list-disc pl-5 text-sm space-y-1"
        aria-label="Placement evidence limits"
      >
        <li :for={reason <- @explanation.reasons}>{reason}</li>
      </ul>
      <ol
        :if={@explanation.attempts != []}
        class="space-y-2 text-sm"
        aria-label="Recorded dispatch attempts"
      >
        <li :for={{attempt, index} <- Enum.with_index(@explanation.attempts, 1)}>
          {index}. <span class="font-medium break-all">{target_text(attempt.target)}</span>
          · {attempt.location} · {attempt.label}
          <span :if={attempt.detail} class="text-base-content/60"> · {attempt.detail}</span>
        </li>
      </ol>
      <ul
        :if={@explanation.exclusions != []}
        class="list-disc pl-5 text-sm space-y-1"
        aria-label="Excluded backends"
      >
        <li :for={exclusion <- @explanation.exclusions}>
          <span class="break-all">{target_text(exclusion.target)}</span> · {exclusion.label}
        </li>
      </ul>
      <div :if={@explanation.facts != []} class="space-y-3">
        <h4 class="text-sm font-semibold">Recorded replica evidence</h4>
        <p :for={group <- @explanation.groups} class="text-xs break-all text-base-content/60">
          Replica group: {group.replica_group || "Not recorded"} · model: {group.model ||
            "Not recorded"} · deployment revision: {group.deployment_revision || "Not recorded"}
        </p>
        <div :for={fact <- @explanation.facts} class="rounded-lg bg-base-200 p-3 space-y-2 text-xs">
          <div class="font-semibold break-all">
            {target_text(fact.target)} · {fact.resource || "Resource identity not recorded"}
          </div>
          <dl class="grid gap-2 sm:grid-cols-3">
            <div>
              <dt class="text-base-content/60">Predicted TTFT</dt><dd>
                {latency(fact.predicted_ms)} · estimate only
              </dd>
            </div>
            <div>
              <dt class="text-base-content/60">Profile prefill / decode</dt><dd>
                {Metric.throughput(fact.prefill_tps)} / {Metric.throughput(fact.decode_tps)}
              </dd>
            </div>
            <div>
              <dt class="text-base-content/60">Performance provenance</dt><dd>
                {fact.profile_source}
              </dd>
            </div>
            <div>
              <dt class="text-base-content/60">Calibration at decision</dt><dd>
                {fact.calibration.label} · {count(fact.calibration.samples)} samples · {count(
                  fact.calibration.coverage_warnings
                )} recorded coverage warnings
              </dd>
            </div>
            <div>
              <dt class="text-base-content/60">Recorded calibration expiry</dt><dd>
                {stamp(fact.calibration.expires_at)}
              </dd>
            </div>
            <div>
              <dt class="text-base-content/60">Loaded state / cold-load time</dt><dd>
                {fact.warm} / {latency(fact.load_ms)}
              </dd>
            </div>
            <div>
              <dt class="text-base-content/60">Engine telemetry</dt><dd>{fact.telemetry}</dd>
            </div>
            <div>
              <dt class="text-base-content/60">Observation age at request start</dt><dd>
                {latency(fact.observation_age_ms)}
              </dd>
            </div>
            <div>
              <dt class="text-base-content/60">Recorded resource in flight</dt><dd>
                {count(fact.resource_inflight)}
              </dd>
            </div>
            <div>
              <dt class="text-base-content/60">Effective engine parallelism</dt><dd>
                {count(fact.effective_parallelism)}
              </dd>
            </div>
            <div>
              <dt class="text-base-content/60">Hard admission limit: global / per node</dt><dd>
                {count(fact.global_limit)} / {count(fact.per_node_limit)}
              </dd>
            </div>
            <div>
              <dt class="text-base-content/60">Engine running / waiting</dt><dd>
                {count(fact.engine_running)} / {count(fact.engine_queue)}
              </dd>
            </div>
            <div>
              <dt class="text-base-content/60">Gateway waiting</dt><dd>
                {count(fact.gateway_queue)}
              </dd>
            </div>
            <div>
              <dt class="text-base-content/60">Gateway work bounds complete</dt><dd>
                {to_string(fact.work_complete)}
              </dd>
            </div>
          </dl>
          <p>{fact.scope}</p>
          <ul :if={fact.limits != []} class="list-disc pl-5 space-y-1">
            <li :for={limit <- fact.limits}>{limit}</li>
          </ul>
        </div>
      </div>
      <div :if={@explanation.next_steps != []} id="traffic-placement-next-steps" class="space-y-2">
        <h4 class="text-sm font-semibold">Next actions</h4>
        <ul class="list-disc pl-5 space-y-1 text-sm">
          <li :for={{label, path} <- @explanation.next_steps}>
            <.link navigate={path} class="link link-primary">{label}</.link>
          </li>
        </ul>
      </div>
    </div>
    """
  end

  defp target_text(nil), do: "Not recorded"
  defp target_text(target), do: target.label

  defp hub_rate(_traffic, true), do: 0
  defp hub_rate(traffic, false), do: hub_settled(traffic, false) / 10

  # Settlements across every backend in the last ten seconds: the hub's
  # rate, stated as the count it is read from.
  defp hub_settled(_traffic, true), do: nil

  defp hub_settled(%{backends: backends}, false) do
    Enum.reduce(Map.values(backends), 0, fn b, acc ->
      acc + (b.series |> Enum.take(-10) |> Enum.sum())
    end)
  end

  defp batch_backlog(nil), do: "—"

  defp batch_backlog(batches),
    do: count(batches.ready + batches.scheduled + batches.collecting + batches.paused)

  defp unknown_count(backends), do: Enum.count(backends, &(&1.kind == :unknown))
  defp queued(backends), do: backends |> Enum.uniq_by(& &1.resource_key) |> total_known(:queued)

  defp depth(backends, kind),
    do: backends |> Enum.filter(&(&1.kind == kind)) |> total_known(:in_flight)

  defp total_known(backends, key) do
    if Enum.any?(backends, &is_nil(&1[key])),
      do: nil,
      else: Enum.sum(Enum.map(backends, & &1[key]))
  end

  defp quota_reset(nil), do: "—"
  defp quota_reset(unix), do: unix |> DateTime.from_unix!() |> TimeText.display(:minute)

  # A stored ISO 8601 instant, shown in the reader's zone; `—` when absent
  # or unreadable.
  defp stamp(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> TimeText.display(at, :minute)
      _ -> "—"
    end
  end

  defp stamp(_value), do: "—"

  defp window_used(value) when is_number(value), do: value
  defp window_used(_value), do: nil

  defp quota_coverage(known, total) do
    accounts = if total == 1, do: "account", else: "accounts"
    missing = if known < total, do: " Missing quota is unknown.", else: ""

    "#{count(known)} / #{count(total)} independent #{accounts} measured · fresh limiting-window fractions." <>
      missing
  end

  # A window in which nothing was priced has no spend, not $0.00:
  # every request it settled is counted under UNPRICED beside it.
  defp traffic_spend(%{count: count, unpriced: unpriced}) when count - unpriced <= 0,
    do: "Nothing priced"

  defp traffic_spend(traffic), do: Metric.money(traffic.cost)

  defp traffic_cost_parts(traffic), do: DashboardMetrics.cost_parts_text(traffic)

  @impl true
  def handle_event(_event, _params, %{assigns: %{traffic_visible?: false}} = socket),
    do: {:noreply, socket}

  def handle_event(event, params, socket) do
    AccessPolicy.event(__MODULE__, event, params, socket, fn params, socket ->
      authorized_handle_event(event, params, socket)
    end)
  end
end
