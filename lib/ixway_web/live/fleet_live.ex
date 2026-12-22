defmodule IxwayWeb.FleetLive do
  @moduledoc """
  Live backend state: what each backend is, how loaded it is, and what the
  router currently believes about it.

  Everything here was already being computed and had nowhere to be seen.
  In-flight depth is the *only* saturation signal an engine like Ollama can
  give — it exposes no `/metrics` — so a gateway that measured it and never
  showed it was asking the operator to trust a number they could not inspect.

  Live health reads the same ETS tables used by routing. Provider/model edits
  use the operator control plane, and retrospective reports query the ledger
  off the request path. Discovery proposes metadata for operator review.

  ## Last contact

  Each card says whether its backend has ever been reached and how its most
  recent request ended, because a backend saved a minute ago and a healthy
  idle one otherwise read the same: nothing in flight, no estimate. The
  state comes from `Ixway.Observe.BackendContact` — one ledger read per
  backend set rather than per render (a backend added while the page is open
  costs one more read, for that backend) — and is kept current by folding
  the settled rows `Ixway.Observe.TailDigest` already publishes, so a first
  request flips the card without a reload. There is deliberately no "send a
  test request" button beside it: that would spend provider budget on the
  operator's behalf.
  """

  use IxwayWeb, :live_view

  alias Ixway.Fleet.{Snapshot, Traffic}
  import IxwayWeb.FleetCapacityComponents

  alias Ixway.Gateway.{
    Backend,
    Capability,
    InFlight,
    ModelAlias,
    Registry,
    Saturation,
    Utilization,
    WaitEstimate
  }

  alias Ixway.Latency.Trainer
  alias Ixway.Observe.{BackendContact, Displacement, Diversion, TailDigest}
  alias Ixway.Operator.Settings
  alias Ixway.Pricing.{OnPrem, ResourceWindow, UndeclaredPrice}
  alias Ixway.Query.Filter

  alias IxwayWeb.{
    Charts,
    DataTable,
    Drill,
    DurationText,
    Filters,
    ProviderName,
    RequestOutcome,
    ScopeLine,
    TimeText
  }

  # Fast enough to watch a request queue and drain, slow enough that an idle
  # dashboard is not a busy loop.
  @refresh_ms 1_000

  # The displacement retrospective is a Postgres aggregate over a week of rows,
  # so it does *not* ride the one-second refresh above — it is recomputed only
  # when a viewer mounts. A backwards-looking week does not move in a second.
  @displacement_window_s 7 * 24 * 3600

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      :timer.send_interval(@refresh_ms, self(), :refresh)
      Phoenix.PubSub.subscribe(Ixway.PubSub, TailDigest.topic())
    end

    {:ok,
     socket
     |> start_evaluations()
     |> assign(:page_title, "Providers")
     # Assigned here and not in `load/1`: `load/1` runs every second, and this
     # is a week-wide Postgres aggregate. A backwards-looking week does not
     # move in a second, and putting it on that timer would turn one open
     # dashboard into a permanent load.
     |> assign(:displacement, displacement())
     |> assign(:diversion, diversion())
     |> assign(:contacts, %{})
     |> assign(:contacted_ids, MapSet.new())
     |> assign(:evaluations, :loading)
     |> assign(:ledger_days, Settings.value!("retention.ledger_days"))
     |> assign(
       :local_policy,
       UndeclaredPrice.describe(:local, UndeclaredPrice.policy(:local))
     )
     |> load()}
  end

  @impl true
  def handle_info(:refresh, socket), do: {:noreply, load(socket)}

  def handle_info({:tail_digest, %{rows: rows}}, socket) do
    {:noreply, update(socket, :contacts, &BackendContact.fold(&1, rows))}
  end

  @impl true
  def handle_async(:evaluations, {:ok, evaluations}, socket),
    do: {:noreply, assign(socket, :evaluations, evaluations)}

  def handle_async(:evaluations, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, :evaluations, [])}

  # The learned-latency evaluations are a Postgres read, so it runs once off
  # the one-second refresh and off the mount.
  defp start_evaluations(socket) do
    if connected?(socket),
      do: start_async(socket, :evaluations, &Trainer.latest_evaluations/0),
      else: socket
  end

  defp load(socket) do
    runtime = Map.new(Snapshot.runtime(), &{&1.id, &1})
    configured = Registry.backends() |> Enum.map(&Backend.normalize/1)

    resources =
      case ResourceWindow.snapshots() do
        {:ok, resources} -> resources
        _ -> %{}
      end

    backends = Enum.map(configured, &describe(&1, runtime[&1.id], configured, resources))

    traffic =
      case Traffic.snapshot() do
        {:ok, snapshot} -> snapshot.backends
        {:error, :unavailable} -> %{}
      end

    socket
    |> assign(:backends, backends)
    |> assign(:traffic, traffic)
    |> assign(:aliases, Registry.aliases())
    |> assign(:capabilities, Capability.all())
    |> assign(:inflight_available, not InFlight.unavailable?())
    |> assign(:now, current_minute())
    |> load_contacts(Enum.map(backends, & &1.backend.id))
  end

  # Only backends this page has not read yet are queried: on mount that is
  # all of them, afterwards only one an operator has just added. The one-second
  # refresh otherwise never touches Postgres.
  defp load_contacts(socket, ids) do
    case Enum.reject(ids, &MapSet.member?(socket.assigns.contacted_ids, &1)) do
      [] ->
        socket

      unread ->
        socket
        |> update(:contacts, &BackendContact.merge(BackendContact.latest(unread), &1))
        |> update(:contacted_ids, &MapSet.union(&1, MapSet.new(unread)))
    end
  end

  # Relative ages are drawn to the minute, so the cards change once a minute
  # rather than on every refresh.
  defp current_minute do
    System.system_time(:second) |> div(60) |> Kernel.*(60) |> DateTime.from_unix!()
  end

  defp displacement do
    to = DateTime.utc_now()
    Displacement.report(DateTime.add(to, -@displacement_window_s, :second), to)
  end

  # Same window, same reasoning: a capacity decision is not a one-second
  # figure, and this is a Postgres aggregate over a week of routing decisions.
  defp diversion do
    to = DateTime.utc_now()
    Diversion.report(DateTime.add(to, -@displacement_window_s, :second), to)
  end

  defp describe(backend, runtime, configured, resources) do
    runtime = runtime || unavailable_runtime(backend)
    resource = resources[Backend.capacity_key(backend)] || %{state: :unknown, complete?: false}

    models =
      configured
      |> Enum.filter(&(Backend.capacity_key(&1) == Backend.capacity_key(backend)))
      |> Enum.map(& &1.cost_model)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq_by(&physical_cost_identity/1)

    resource_cost =
      case models do
        [model] -> OnPrem.resource_window(model, resource)
        _ -> :unknown
      end

    %{
      backend: backend,
      runtime: runtime,
      depth: runtime.in_flight,
      limit: backend.max_parallel,
      diverting?: Saturation.diverting?(backend.id),
      mean_ms: WaitEstimate.mean_duration_ms(backend.id),
      predicted_ms: WaitEstimate.predict_ms(backend.id),
      utilization: Utilization.observed(backend.id),
      elapsed: InFlight.elapsed_ms(backend.id),
      capacity: runtime.engine_capacity,
      resource: resource,
      resource_cost: resource_cost,
      resource_depth: runtime.resource_in_flight,
      resource_limit: runtime.resource_parallel
    }
  end

  defp unavailable_runtime(backend) do
    %{
      in_flight: nil,
      resource_in_flight: nil,
      resource_parallel: nil,
      engine_capacity: %{state: :unavailable, snapshot: nil, age_ms: nil},
      dispatch_enabled: false,
      dispatch: %{},
      queued: nil,
      queue_limit: nil,
      resource_key: Backend.capacity_key(backend),
      observation_adapter: to_string(backend.engine)
    }
  end

  defp physical_cost_identity(model) do
    model
    |> Map.take(~w(idle_watts peak_watts usd_per_kwh capital_usd amortization_months)a)
    |> Map.new(fn {key, value} -> {key, if(is_number(value), do: value * 1.0, else: value)} end)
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
      active={:backends}
    >
      <.page_heading
        title="Providers"
        live
        id="backends-live"
        scope={ScopeLine.live({length(@backends), "backend"}, @now)}
        ask={%{page: "Providers", window: "live"}}
        current_scope={@current_scope}
      >
        <:info label="About providers">
          Each backend's live health and capacity. Configure providers (Providers & Models)
          holds connections, models and credentials.
        </:info>
      </.page_heading>
      <IxwayWeb.Configure.TabNav.providers current_scope={@current_scope} current="backends" />
      <div class="ix-section-head">
        <h2>Backends</h2>
      </div>

      <.panel
        :if={@backends != []}
        id="backend-health"
        title="Backend health"
        subtitle="Live · errors over last 60s"
      >
        <:info label="About backend health">
          In flight is gateway-observed across this node and fresh connected peers, against the
          declared limit, which is advisory. The error spark is errors over settlements per
          second on this node's collector, for the last 60 seconds; a second with no settlements
          draws no point. State is the backend's lifecycle, whether it is diverting or its
          in-flight accounting is unavailable, and, as a fact rather than a status, the last
          request when it failed. Load is the in-flight meter.
        </:info>
        <.live_component
          module={DataTable}
          id="backend-health-table"
          rows={Enum.map(@backends, &health_row(&1, @contacts, @traffic))}
          row_id={& &1.id}
          sort={{:id, :asc}}
        >
          <:col :let={row} label="Backend" sort={:id}>
            <a href={"#backend-#{row.id}"} class="link link-hover">
              <ProviderName.name backend={row.id} id={"backend-#{row.id}-name"} class="flex flex-col" />
            </a>
          </:col>
          <%!-- Its own column: a name with a display label is already two lines, and a third overlaps the next row. --%>
          <:col :let={row} label="Engine · location" sort={:engine} width={220} min_width={200}>
            <div class="flex flex-wrap items-center gap-1">
              <.chip :if={to_string(row.engine) != to_string(row.side)} value={row.engine} />
              <.route_chip side={row.side} />
            </div>
          </:col>
          <:col :let={row} label="State" sort={:status_rank} field={:status}>
            <div class="flex flex-col items-start gap-1">
              <div class="flex flex-wrap gap-1">
                <.chip value={row.lifecycle} id={"health-lifecycle-#{dom_id(row.id)}"} />
                <.chip :if={row.diverting?} value="diverting" />
                <.chip :if={row.unavailable?} value="unavailable" />
              </div>
              <.last_failure
                :if={row.failure}
                id={"health-failure-#{dom_id(row.id)}"}
                at={row.failure.at}
                now={@now}
                detail={row.failure.detail}
                href={row.failure.href}
              />
            </div>
          </:col>
          <:col :let={row} label="In flight" sort={:depth} width={260} min_width={260}>
            <Charts.meter
              id={"health-meter-#{dom_id(row.id)}"}
              value={row.depth}
              limit={row.limit}
              unit={:count}
              label="In flight"
              soft
              size={:compact}
            />
          </:col>
          <:col :let={row} label="Errors">
            <Charts.spark
              id={"health-spark-#{dom_id(row.id)}"}
              points={row.error_series}
              unit={:ratio}
              label="Error rate, last 60s"
              last
            />
          </:col>
        </.live_component>
      </.panel>

      <section
        id="backends-config-summary"
        class="flex flex-wrap items-center justify-between gap-3 rounded-box border border-base-300 bg-base-100 px-5 py-3 text-sm"
      >
        <span id="backends-config-summary-text">
          {length(@backends)} {if length(@backends) == 1, do: "backend", else: "backends"} · {length(
            @capabilities
          )} model {if length(@capabilities) == 1, do: "capability", else: "capabilities"} · {length(
            @aliases
          )} {if length(@aliases) == 1, do: "alias", else: "aliases"}
        </span>
        <span class="flex flex-wrap gap-4">
          <.link
            id="backends-configure-backends"
            navigate={IxwayWeb.Configure.path("gateway")}
            class="link link-primary"
          >Configure providers</.link>
          <.link
            id="backends-configure-pricing"
            navigate={IxwayWeb.Configure.path("gateway", [], "pricing")}
            class="link link-primary"
          >Settings › Model Pricing</.link>
        </span>
      </section>

      <.panel id="latency-gate" title="Learned latency gate" subtitle="Held-out winners only">
        <:info label="About the learned latency gate">
          A learned wait model replaces the analytic estimate for a backend only after it beats
          that estimate on held-out samples. Rejected models are listed but never used.
          Learned and analytic TTFT error are each estimator's mean absolute percentage error
          against the held-out samples.
        </:info>
        <div
          :if={@evaluations == :loading}
          id="latency-gate-loading"
          class="ix-skel"
          role="status"
          aria-label="Loading"
        >
        </div>
        <div
          :if={@evaluations == []}
          id="latency-gate-empty"
          class="px-4 py-6 text-sm text-base-content/60"
        >
          No backend has enough recorded TTFT snapshots for an evaluation yet. Until one wins,
          routing uses the analytic estimator.
        </div>
        <.live_component
          :if={is_list(@evaluations) and @evaluations != []}
          module={DataTable}
          id="latency-gate-evaluations"
          rows={@evaluations}
          row_id={& &1.backend_id}
          row_drill={&Drill.to({:backend, &1.backend_id}, %{via: :backends})}
        >
          <:col :let={e} label="Backend" sort={:backend_id}>
            <ProviderName.name backend={e.backend_id} class="text-xs" />
          </:col>
          <:col :let={e} label="State" sort={&if(&1.accepted, do: 0, else: 1)} field={:state}>
            <span class={[
              "badge badge-sm",
              e.accepted && "badge-success",
              !e.accepted && "badge-ghost"
            ]}>{if e.accepted, do: "active", else: "rejected"}</span>
          </:col>
          <:col :let={e} label="Learned TTFT error" sort={:learned_mape} align="right" class="is-num">
            {percent(e.learned_mape)}
          </:col>
          <:col
            :let={e}
            label="Analytic TTFT error"
            sort={:analytic_mape}
            align="right"
            class="is-num"
          >
            {percent(e.analytic_mape)}
          </:col>
          <:col :let={e} label="Holdout" sort={:test_samples} align="right" class="is-num">
            {delimit(e.test_samples)}
          </:col>
        </.live_component>
      </.panel>

      <div class="mt-8">
        <h2 class="text-lg font-semibold">Backend detail</h2>
      </div>

      <div
        :if={!@inflight_available}
        class="alert alert-warning"
        id="inflight-unavailable"
      >
        <.icon name="hero-exclamation-triangle" class="size-5" />
        <span>
          In-flight accounting is unavailable, so saturation cannot be measured and every
          backend reports unavailable gateway accounting. Missing counters do not mean idle.
        </span>
      </div>

      <div :if={@backends == []}>
        <.empty_state reason={:none_yet} title="No backends declared">
          Add a provider connection under Providers & Models to start routing traffic.
        </.empty_state>
      </div>

      <div id="fleet-backends" class="grid min-w-0 grid-cols-1 gap-4 xl:grid-cols-2">
        <%!--
          The card is the backend's page (ADR-0064): every backend cell on
          the dashboard lands on `#backend-<id>`, so the id is the anchor.
        --%>
        <.panel
          :for={entry <- @backends}
          id={"backend-#{entry.backend.id}"}
          title={ProviderName.text(entry.backend.id)}
          subtitle={entry.backend.base_url || "Provider default endpoint"}
          class="min-w-0 [&>header]:flex-wrap [&>header>div:last-child]:max-w-full [&>header>div:last-child]:flex-wrap"
        >
          <:actions>
            <.route_chip side={location_side(entry.backend)} />
            <.chip value={entry.backend.lifecycle} />
            <.chip
              :if={entry.diverting?}
              id={"diverting-#{entry.backend.id}"}
              title="Latched: new requests prefer another candidate until depth falls and the dwell expires"
            >
              <.icon name="hero-arrow-uturn-right" class="size-3" /> diverting
            </.chip>
          </:actions>

          <div
            id={"backend-#{entry.backend.id}-kinds"}
            class="flex flex-wrap items-center gap-1 border-b border-base-300 px-4 py-2"
          >
            <.chip value={entry.backend.engine} title="Engine" />
            <.chip title="Provider">{Backend.logical_provider(entry.backend) || "No provider"}</.chip>
            <.chip title="Dialect">{dialect_label(entry.backend.dialect)}</.chip>
            <.chip :if={entry.backend.transport_provider} title="Transport">
              via {entry.backend.transport_provider}
            </.chip>
          </div>

          <p
            :if={entry.runtime[:pending_transition]}
            id={"backend-#{entry.backend.id}-handoff"}
            class="px-4 py-3 text-sm text-warning"
          >
            Waiting for resource handoff from {entry.runtime.pending_transition.from} to {entry.runtime.pending_transition.to}.
            <.info label="About resource handoff">
              Existing leases must finish; the latest configured state resumes automatically. This differs from a manual Drain.
            </.info>
          </p>

          <.last_contact
            id={"backend-#{entry.backend.id}-contact"}
            backend_id={entry.backend.id}
            contact={@contacts[entry.backend.id]}
            now={@now}
            ledger_days={@ledger_days}
          />

          <div class="grid gap-4 p-4 sm:grid-cols-2">
            <div>
              <p class="text-xs font-medium text-base-content/60">
                Oldest in flight
                <.info label="About in flight">
                  Lease age on this gateway. The in-flight count against the declared limit is the meter in the health table above; it spans this gateway and fresh connected peers.
                </.info>
              </p>
              <p class="mt-1 text-2xl font-semibold tabular-nums">
                <span :if={entry.elapsed == []}>—</span>
                <span :if={entry.elapsed != []}>{DurationText.format(Enum.max(entry.elapsed))}</span>
              </p>
            </div>

            <div>
              <p class="text-xs font-medium text-base-content/60">Estimated wait, now</p>
              <p class="mt-1 text-2xl font-semibold tabular-nums">
                <.estimate value={entry.predicted_ms} />
              </p>
              <p class="mt-1 text-xs text-base-content/60">
                mean generation, rolling <.estimate value={entry.mean_ms} />
              </p>
            </div>

            <div>
              <p class="text-xs font-medium text-base-content/60">
                Request occupancy
                <.info label="About request occupancy">
                  Successful upstream request-seconds per wall-clock second in the current window, at most 30 minutes. Parallel requests can exceed 100%; this is not GPU utilization.
                </.info>
              </p>
              <p class="mt-1 text-2xl font-semibold tabular-nums">
                <.utilization value={entry.utilization} />
              </p>
            </div>

            <div>
              <p class="text-xs font-medium text-base-content/60">
                Cost basis
                <.info label="About the cost basis">
                  <span :if={entry.runtime[:resource_cost_model]}>
                    Declared power and capital facts support resource-window estimates. Request-level hardware allocation remains UNPRICED until stable, exclusive physical use is proven over the whole interval.
                  </span>
                  <span :if={entry.runtime[:resource_cost_model] && !entry.backend.cost_model}>
                    This endpoint uses the shared resource's hardware budget.
                  </span>
                  <span :if={Backend.local?(entry.backend) && !entry.runtime[:resource_cost_model]}>
                    Configured token rates retain their pricing authority when the resource has no hardware budget. Without a declared rate, local tokens are {@local_policy} (Settings › Model Pricing).
                  </span>
                  <span :if={!Backend.local?(entry.backend) && !entry.runtime[:resource_cost_model]}>
                    Cloud backends are priced from the catalog.
                  </span>
                </.info>
              </p>
              <p class="mt-1 text-sm">
                <span :if={entry.runtime[:resource_cost_model]} class="badge badge-ghost badge-sm">
                  {if OnPrem.model_complete?(entry.runtime.resource_cost_model),
                    do: "Hardware cost: UNPRICED — request allocation unproven",
                    else: "Hardware cost: UNPRICED — hardware facts incomplete"}
                </span>
                <span :if={!entry.runtime[:resource_cost_model]} class="text-base-content/60">
                  {if Backend.local?(entry.backend),
                    do: "Hardware cost: UNPRICED — no resource hardware declaration",
                    else: "catalog pricing"}
                </span>
              </p>
            </div>
          </div>

          <div
            class="border-t border-base-300 px-4 py-3 text-xs"
            id={"backend-#{entry.backend.id}-capacity"}
          >
            <.engine_observation
              id={"backend-#{entry.backend.id}-observations"}
              capacity={entry.capacity}
              adapter={entry.runtime.observation_adapter}
              workload_scope={entry.runtime[:workload_scope] || "shared"}
            />
            <.resource_reservation
              id={"backend-#{entry.backend.id}-reservation"}
              runtime={entry.runtime}
            />
            <p :if={entry.backend.resource_group} class="mt-1">
              Shared resource: {entry.backend.resource_group}
            </p>
            <p :if={entry.backend.resource_group} class="mt-1">
              Resource in flight: {entry.resource_depth || "unavailable"}{if entry.resource_limit,
                do: " / #{entry.resource_limit} declared concurrent (advisory)"}.
              <.info label="About resource in flight">
                This total covers all endpoints in the resource group.
              </.info>
            </p>
            <p :if={entry.backend.replica_group} class="mt-1">
              Equivalent replicas: {entry.backend.replica_group}
            </p>
            <p :if={entry.backend.deployment_revision} class="mt-1 break-all">
              Deployment revision: {entry.backend.deployment_revision}
            </p>
          </div>

          <div class="border-t border-base-300 px-4 py-3">
            <p class="text-xs font-medium text-base-content/60">Models</p>
            <div class="mt-1.5 flex flex-wrap gap-1">
              <span :for={model <- entry.backend.models} class="badge badge-ghost badge-sm font-mono">
                {model}
              </span>
              <span :if={entry.backend.models == []} class="text-xs text-base-content/60">
                none declared
              </span>
            </div>
          </div>
        </.panel>
      </div>

      <.resource_windows entries={local_resource_windows(@backends)} />

      <%!--
        The Models table above is where capabilities are edited; this is what
        routing holds right now, for every model on every backend, and how it
        learned it. Same capability names in both, so the two read as one
        record rather than two vocabularies.
      --%>
      <.panel
        id="capabilities-in-effect"
        title="Capabilities in effect"
        subtitle="By model and backend"
      >
        <:info label="About capabilities in effect">
          What routing uses for each model on each backend, and where it came from. A model
          with no row is not restricted.
        </:info>
        <div :if={@capabilities == []}>
          <.empty_state reason={:none_yet} title="No capabilities recorded yet">
            Declare them in the Models table above, or
            <.link
              navigate={IxwayWeb.Configure.path("operations") <> "#operation-card-probe_capabilities"}
              class="link link-primary"
            >ask your local engines</.link> what their models support.
          </.empty_state>
        </div>

        <%!--
          The model cell opens the pair's composition over the week the fleet
          panels measure; the backend cell lands on its card above.
        --%>
        <.live_component
          :if={@capabilities != []}
          module={DataTable}
          id="fleet-capabilities"
          rows={Enum.map(@capabilities, &capability_row/1)}
          row_id={& &1.id}
          row_drill={&composition_href(&1.backend, &1.model)}
          sort={{:backend, :asc}}
        >
          <:col :let={row} label="Model" sort={:model} class="font-mono text-xs">
            {row.model}
          </:col>
          <:col :let={row} label="Backend" sort={:backend}>
            <a
              href={Drill.backend_anchor(row.backend) || backend_requests_href(row.backend)}
              class="link link-hover"
            >{row.backend}</a>
          </:col>
          <:col :let={row} label="Capabilities" sort={:count}>
            <span :for={capability <- row.capabilities} class="badge badge-ghost badge-xs mr-1">
              {capability}
            </span>
          </:col>
          <:col :let={row} label="Source" sort={:source}>
            <span class={["badge badge-sm", provenance_class(row.provenance)]}>{row.source}</span>
          </:col>
        </.live_component>
      </.panel>

      <.panel title="Aliases" subtitle="Intent axes to backends">
        <:info label="About aliases">
          Intent axes resolved to ordered candidate backends.
        </:info>
        <div :if={@aliases == []}>
          <.empty_state reason={:none_yet} title="No aliases declared" />
        </div>
        <%!--
          An alias is what clients ask for: its name opens the ledger by
          requested model; each target lands on its backend's card.
        --%>
        <.live_component
          :if={@aliases != []}
          module={DataTable}
          id="fleet-aliases"
          rows={@aliases}
          row_id={&dom_id(&1.name)}
          row_drill={&alias_requests_href(&1.name)}
          sort={{:name, :asc}}
        >
          <:col :let={model_alias} label="Alias" sort={:name}>
            <span class="font-mono text-xs font-medium">{model_alias.name}</span>
          </:col>
          <:col
            :let={model_alias}
            label="Targets"
            sort={&length(&1.targets)}
            field={:targets}
            class="text-xs"
          >
            <a
              :for={target <- model_alias.targets}
              href={Drill.backend_anchor(target.backend) || backend_requests_href(target.backend)}
              class="badge badge-ghost badge-xs mr-1 link-hover"
            >
              {target.backend}/{target.model}
            </a>
          </:col>
          <:col :let={model_alias} label="Effort" sort={:effort} class="text-xs">
            {model_alias.effort || "—"}
          </:col>
          <:col
            :let={model_alias}
            label="Residency"
            sort={&to_string(&1.residency)}
            field={:residency}
            class="text-xs"
          >
            {model_alias.residency}
          </:col>
          <:col
            :let={model_alias}
            label="Latency SLO"
            sort={&ModelAlias.slo_ms/1}
            field={:slo}
            class="text-xs"
          >
            {slo_label(model_alias)}
          </:col>
        </.live_component>
      </.panel>

      <%!--
        Both halves of this already existed and neither was ever read: the
        gateway records every diversion with the depth and limit that caused it,
        and the declared cost model knows what a box costs to own. The report
        puts the two recurring numbers side by side and stops there.
      --%>
      <.panel
        title="Diversion cost"
        subtitle={"Diverted spend · #{Filters.preset_label(:week)}"}
      >
        <:info label="About diversion cost">
          <strong>Absorbable</strong>
          is arithmetic on recorded data: the depth each request faced against a doubled limit.
          It is not a queueing model, and it is an upper bound because adding capacity changes
          arrival patterns. Diverted spend is what the <em>fallback</em>
          charged, which overstates what is avoidable: serving locally is not free, and its
          cost is the column beside it. "Cannot tell" means no cost model is declared for that
          backend, which is a different answer from "keep diverting".
        </:info>
        <div :if={not @diversion.measurable?}>
          <.empty_state reason={:none} title="Nothing diverted in this window">
            No local backend hit its limit, so there is no capacity question to answer.
          </.empty_state>
        </div>
        <.live_component
          :if={@diversion.measurable?}
          module={DataTable}
          id="fleet-diversion"
          rows={@diversion.backends}
          row_id={& &1.backend_id}
          sort={{:diverted_requests, :desc}}
        >
          <%!--
            The diverted requests are routing decisions with a `diverted`
            outcome on this backend, over the seven days the panel reads.
          --%>
          <:col :let={row} label="Backend" sort={:backend_id}>
            <.link
              id={"diversion-#{row.backend_id}-decisions"}
              navigate={diversion_href(row)}
              class="link link-hover font-medium"
            >
              {row.backend_id}
            </.link>
          </:col>
          <:col :let={row} label="Diverted" sort={:diverted_requests} align="right">
            {delimit(row.diverted_requests)}
            <span :if={row.absorbable_with_one_more > 0} class="text-xs text-base-content/60">
              ({delimit(row.absorbable_with_one_more)} absorbable)
            </span>
          </:col>
          <:col :let={row} label="Share" sort={:diverted_share} align="right">
            {percent(row.diverted_share)}
          </:col>
          <:col
            :let={row}
            label="Diverted spend / mo"
            sort={:diverted_monthly_usd}
            align="right"
          >
            <.money amount={row.diverted_monthly_usd} />
          </:col>
          <:col
            :let={row}
            label="One more node / mo"
            sort={:node_monthly_usd}
            align="right"
          >
            <.money amount={row.node_monthly_usd} />
          </:col>
          <:col :let={row} label="Verdict" sort={&verdict_rank(&1.pays_for_itself?)} field={:verdict}>
            <span :if={row.pays_for_itself? == nil} class="badge badge-ghost badge-sm">
              cannot tell
            </span>
            <span :if={row.pays_for_itself? == true} class="badge badge-warning badge-sm">
              a node would have cost less
            </span>
            <span :if={row.pays_for_itself? == false} class="badge badge-success badge-sm">
              diverting is cheaper
            </span>
          </:col>
        </.live_component>
      </.panel>

      <%!--
        A retrospective, not a model. The gateway has been recording the queue
        depth each request faced beside the TTFT it went on to experience, and
        this is the first thing to read it. A predictive displacement-cost
        model would come later; this exists to answer the cheaper question first —
        did contention cost anything worth modelling?
      --%>
      <.panel
        title="Displacement"
        subtitle={"Queueing cost · #{Filters.preset_label(:week)}"}
      >
        <:info label="About displacement">
          Differences are carried <strong>signed</strong>: a backend under no contention nets
          out near zero rather than accumulating a confident positive cost out of sampling
          noise. A dash means no requests were ever dispatched into an empty queue there, which
          is "not measured", not "cost nothing". Delay <em>suffered</em>
          only: the row records how many requests were in flight, not which, so attributing the
          delay to whoever caused it would be an invention.
        </:info>
        <div :if={not @displacement.measurable?}>
          <.empty_state reason={:pending} title="Nothing measurable yet">
            A backend needs requests dispatched into an empty queue to have a baseline.
          </.empty_state>
        </div>
        <.live_component
          :if={@displacement.measurable?}
          module={DataTable}
          id="fleet-displacement"
          rows={@displacement.backends}
          row_id={&(&1.backend_id || "unknown")}
          sort={{:added_ms_total, :desc}}
        >
          <%!--
            The backend cell lands on its card; the magnifier opens the ledger
            for that backend over the week measured here. The ledger cannot
            say which of them were contended, so the drill claims the backend
            and the week, nothing narrower.
          --%>
          <:col :let={row} label="Backend" sort={& &1.backend_id} field={:backend}>
            <a
              :if={row.backend_id}
              href={Drill.backend_anchor(row.backend_id) || backend_requests_href(row.backend_id)}
              class="link link-hover font-medium"
            >
              {row.backend_id}
            </a>
            <span :if={is_nil(row.backend_id)}>—</span>
          </:col>
          <:col
            :let={row}
            label={"Uncontended #{IxwayWeb.Terms.measure(:ttft)} p50"}
            sort={:baseline_ttft_p50_ms}
            align="right"
          >
            {ms(row.baseline_ttft_p50_ms)}
          </:col>
          <:col
            :let={row}
            label="Contended requests"
            sort={:contended_requests}
            align="right"
          >
            {delimit(row.contended_requests)}
          </:col>
          <:col
            :let={row}
            label="Added wait each"
            sort={:added_ms_per_contended}
            align="right"
          >
            {ms(row.added_ms_per_contended)}
          </:col>
          <:col
            :let={row}
            label="Added wait total"
            sort={:added_ms_total}
            align="right"
          >
            {ms(row.added_ms_total)}
          </:col>
          <:col :let={row} label="Requests" align="right">
            <.drill
              id={"displacement-#{row.backend_id || "unknown"}-drill"}
              href={backend_requests_href(row.backend_id)}
              kind={:scope}
              label="Requests on this backend over the week"
            />
          </:col>
        </.live_component>
      </.panel>
    </Layouts.app>
    """
  end

  attr :id, :string, required: true
  attr :backend_id, :string, required: true
  attr :contact, :map, default: nil
  attr :now, DateTime, required: true
  attr :ledger_days, :integer, default: nil

  defp last_contact(%{contact: nil} = assigns) do
    ~H"""
    <p
      id={@id}
      data-state="none"
      class="flex items-center gap-2 border-b border-base-300 px-4 py-2 text-sm text-base-content/60"
    >
      <.icon name="hero-signal-slash" class="size-4 shrink-0" />
      <span>{no_contact_text(@ledger_days)}</span>
    </p>
    """
  end

  defp last_contact(assigns) do
    assigns = assign(assigns, :outcome, RequestOutcome.describe(assigns.contact.status, nil))

    ~H"""
    <p
      id={@id}
      data-state={Atom.to_string(@outcome.kind)}
      class={[
        "flex items-center gap-2 border-b border-base-300 px-4 py-2 text-sm",
        contact_tone(@outcome.kind)
      ]}
    >
      <.icon name={contact_icon(@outcome.kind)} class="size-4 shrink-0" />
      <.link
        navigate={contact_href(@backend_id, @contact)}
        title={@outcome.gloss}
        class="link link-hover"
      >
        {contact_text(@contact, @outcome, @now)}
      </.link>
    </p>
    """
  end

  defp no_contact_text(nil), do: "No requests yet"
  defp no_contact_text(1), do: "No requests in the last day"
  defp no_contact_text(days), do: "No requests in the last #{days} days"

  # An error leads with when it happened: the operator's next question is
  # what changed at that minute. A success leads with how long ago, which is
  # the question an idle backend raises.
  defp contact_text(contact, %{kind: :failed} = outcome, now),
    do: ["Last error ", clock(contact.at, now), " · ", error_detail(contact, outcome)]

  defp contact_text(contact, outcome, now),
    do: "Last request #{TimeText.ago(contact.at, now)} · #{outcome.label}"

  defp error_detail(%{http_status: status}, _outcome) when is_integer(status) and status >= 400,
    do: Integer.to_string(status)

  defp error_detail(_contact, outcome), do: outcome.label

  defp clock(at, now) do
    if DateTime.to_date(at) == DateTime.to_date(now),
      do: TimeText.display(at, :clock),
      else: TimeText.display(at, :short)
  end

  defp contact_tone(:ok), do: "text-success"
  defp contact_tone(:failed), do: "text-error"
  defp contact_tone(_other), do: "text-warning"

  defp contact_icon(:ok), do: "hero-check-circle"
  defp contact_icon(:failed), do: "hero-exclamation-circle"
  defp contact_icon(_other), do: "hero-minus-circle"

  # The ledger for this backend from the minute of its latest request, so the
  # row the card describes is listed first. Minute-floored so a busy backend's
  # link does not change on every settled request.
  defp contact_href(backend_id, %{at: at}) do
    from = %{DateTime.truncate(at, :second) | second: 0}

    Drill.to(
      {:requests, Filter.put(Filter.new(:requests), {:backend, :eq, backend_id})},
      %{window: %{from: from, to: nil}, via: :backends}
    )
  end

  # The dashboard's one duration rule, and a dash for absent. A negative value
  # is a delta and keeps its minus sign.
  defp ms(nil), do: Phoenix.HTML.raw(~s(<span class="text-base-content/30">&mdash;</span>))
  defp ms(value), do: DurationText.format(value)

  attr :value, :any, required: true

  defp estimate(assigns) do
    ~H"""
    <span :if={@value == :unknown} class="text-base-content/60" title="Not enough samples yet">
      —
    </span>
    <span :if={@value != :unknown}>{format_estimate(@value)}</span>
    """
  end

  defp format_estimate(ms) when is_number(ms), do: DurationText.format(ms)

  attr :value, :any, required: true

  defp utilization(assigns) do
    ~H"""
    <span :if={@value == :unknown} class="text-base-content/60" title="Not enough history yet">
      —
    </span>
    <span :if={@value != :unknown}>{format_utilization(@value)}</span>
    """
  end

  defp format_utilization(fraction) when is_number(fraction), do: percent(fraction)

  defp verdict_rank(nil), do: 2
  defp verdict_rank(true), do: 0
  defp verdict_rank(false), do: 1

  defp local_resource_windows(backends) do
    backends
    |> Enum.filter(&Backend.local?(&1.backend))
    |> Enum.uniq_by(&Backend.capacity_key(&1.backend))
  end

  defp resource_windows(assigns) do
    ~H"""
    <.panel
      :if={@entries != []}
      title="Observed resource windows"
      subtitle="Declared power, allocated once"
    >
      <:info label="About observed resource windows">
        Declared power estimates are allocated once per resource across settled upstream
        intervals. Source: gateway upstream intervals and declared power. This is an estimate;
        queued time and client backpressure may be included. Physical GPU utilization and
        measured energy remain unknown.
      </:info>
      <div
        :for={entry <- @entries}
        id={"resource-window-#{entry.backend.id}"}
        class="border-b border-base-300 px-4 py-3 last:border-b-0"
      >
        <p class="font-medium">{entry.backend.resource_group || entry.backend.id}</p>
        <p class="mt-1 text-xs text-base-content/65">
          Coverage: {entry.resource.state}.
          <.info label="About coverage">
            Includes received successful, failed and interrupted upstream work; excludes running work. Windows reset with the collector.
          </.info>
        </p>
        <p class="mt-1 text-xs text-base-content/65">
          Retained completed intervals: {Map.get(entry.resource, :interval_count, "—")} · missing interval facts: {Map.get(
            entry.resource,
            :missing_intervals,
            "—"
          )} · bounded-away work: {if Map.get(entry.resource, :omitted),
            do: "yes",
            else: "none reported"}. {if entry.resource[:window_ms],
            do: "Window: #{DurationText.format(entry.resource.window_ms)}."}
        </p>
        <div :if={entry.resource_cost != :unknown} class="mt-2">
          <% {:ok, costs} = entry.resource_cost %>
          <p class="text-sm">
            Estimated resource cost: <.money amount={costs.total} />
            · occupied {DurationText.format(costs.occupied_ms)} in {DurationText.format(
              costs.window_ms
            )}
          </p>
          <p :for={{id, allocated} <- Enum.sort(costs.allocations)} class="mt-1 text-xs">
            {id}: <.money amount={allocated} />
          </p>
        </div>
        <p :if={entry.resource_cost == :unknown} class="mt-1 text-xs text-base-content/65">
          Allocation unavailable.
          <.info label="About unavailable allocation">
            Needs complete observed intervals and one consistent declared power and capital model for the resource.
          </.info>
        </p>
      </div>
    </.panel>
    """
  end

  defp capability_row({{backend_id, model}, descriptor}) do
    %{
      id: "#{backend_id}-#{dom_id(model)}",
      backend: backend_id,
      model: model,
      capabilities: MapSet.to_list(descriptor.capabilities),
      count: MapSet.size(descriptor.capabilities),
      provenance: descriptor.provenance,
      source: provenance_label(descriptor.provenance)
    }
  end

  # One row of the lead table, from what the page already holds: the live
  # runtime, the last request's outcome and the collector's per-second
  # settlement buckets.
  defp health_row(entry, contacts, traffic) do
    contact = contacts[entry.backend.id]
    stats = traffic[entry.backend.id]

    %{
      id: entry.backend.id,
      engine: entry.backend.engine,
      side: location_side(entry.backend),
      lifecycle: entry.backend.lifecycle,
      diverting?: entry.backend.lifecycle == :ready and entry.diverting?,
      unavailable?: entry.backend.lifecycle == :ready and is_nil(entry.depth),
      failure: failure_fact(entry.backend.id, contact),
      status: state_word(entry, contact),
      status_rank: state_rank(entry, contact),
      depth: entry.depth,
      limit: entry.limit,
      error_series: (stats && stats.error_series) || List.duplicate(nil, 60)
    }
  end

  # The sort key for the State column, in the order the facts are shown:
  # lifecycle, diverting, unavailable accounting, then a failed last request.
  defp state_rank(%{backend: %{lifecycle: lifecycle}}, _contact) when lifecycle != :ready, do: 0
  defp state_rank(%{diverting?: true}, _contact), do: 1
  defp state_rank(%{depth: nil}, _contact), do: 2
  defp state_rank(entry, contact), do: if(failure_fact(entry.backend.id, contact), do: 3, else: 4)

  defp state_word(%{backend: %{lifecycle: lifecycle}}, _contact) when lifecycle != :ready,
    do: to_string(lifecycle)

  defp state_word(%{diverting?: true}, _contact), do: "diverting"
  defp state_word(%{depth: nil}, _contact), do: "unavailable"
  defp state_word(_entry, _contact), do: "ready"

  # The most recent request, when it failed, as a fact for `<.last_failure>`.
  defp failure_fact(_backend_id, nil), do: nil

  defp failure_fact(backend_id, contact) do
    outcome = RequestOutcome.describe(contact.status, nil)

    if outcome.kind == :failed,
      do: %{
        at: contact.at,
        detail: error_detail(contact, outcome),
        href: contact_href(backend_id, contact)
      }
  end

  # Where a backend runs, for the one local / cloud chip: the declared
  # location, or for a legacy backend the one its engine implies.
  defp location_side(%{location: location}) when location in [:local, :cloud, :unknown],
    do: location

  defp location_side(backend), do: if(Backend.local?(backend), do: :local, else: :cloud)

  defp slo_label(model_alias) do
    case ModelAlias.slo_ms(model_alias) do
      nil -> "—"
      ms -> DurationText.format(ms)
    end
  end

  defp provenance_label(:verified), do: "Checked with the engine"
  defp provenance_label(:declared), do: "Operator declaration"
  defp provenance_label(:observed), do: "Seen in traffic"
  defp provenance_label(_unknown), do: "Unknown"

  defp dialect_label(:anthropic), do: "Anthropic Messages"
  defp dialect_label(:openai_chat), do: "OpenAI Chat"
  defp dialect_label(:responses), do: "OpenAI Responses"
  defp dialect_label(nil), do: "Provider-native"
  defp dialect_label(other), do: to_string(other)

  defp provenance_class(:verified), do: "badge-success"
  defp provenance_class(:declared), do: "badge-info"
  defp provenance_class(_unknown), do: "badge-ghost"

  # A (backend × model) pair's composition over the week the fleet's panels
  # measure — what that pair's tokens were.
  defp composition_href(backend_id, model) do
    Drill.to(
      {:composition,
       Filter.new(:requests)
       |> Filter.put({:backend, :eq, backend_id})
       |> Filter.put({:model, :eq, model})},
      %{window: :week, via: :backends}
    )
  end

  # The ledger by what clients asked for: an alias is a requested model.
  defp alias_requests_href(name) do
    Drill.to(
      {:requests, Filter.put(Filter.new(:requests), {:requested_model, :eq, name})},
      %{window: :week, via: :backends}
    )
  end

  # The ledger for one backend over the displacement panel's week; the
  # unknown row has no backend to name.
  defp backend_requests_href(nil), do: nil

  defp backend_requests_href(backend_id) do
    Drill.to(
      {:requests, Filter.put(Filter.new(:requests), {:backend, :eq, backend_id})},
      %{window: :week, via: :backends}
    )
  end

  # The routing page narrowed to this backend's diverted decisions, over the
  # week the diversion panel measures.
  defp diversion_href(%{backend_id: backend_id}) do
    Drill.to(
      {:routing,
       Filter.new(:requests)
       |> Filter.put({:backend, :eq, backend_id})
       |> Filter.put({:routing_outcome, :eq, "diverted"})},
      %{window: :week, via: :backends}
    )
  end
end
