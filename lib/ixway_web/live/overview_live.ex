defmodule IxwayWeb.OverviewLive do
  @moduledoc """
  The landing page: what this gateway has done recently.

  The traffic figures are folded once per node
  by `Ixway.Observe.Overview`, which subscribes to the ingest tail, keeps all
  four windows current, coalesces its broadcasts, and reconciles against
  Postgres on a timer. See that module for why the work lives there rather
  than here. The Sessions tile counts the filtered session index asynchronously,
  including its default exclusion of internal traffic.

  ## Two lanes (ADR-0064)

  The page's scope is its URL, read by `IxwayWeb.Filters`: a window plus
  key, model, backend, class, user, person and unit. Which of two lanes
  serves it is `IxwayWeb.OverviewShared.lane/1`:

    * **Unfiltered** — nothing but a window the fold maintains — is the
      fold lane, exactly as before: the traffic tiles require no ledger query, the
      figures come from a `call` into memory, switching windows is a
      resubscribe, and the heading's pulse says the figures are live.
    * **Any clause set**, an absolute range, or a window nobody folds is the
      query lane: `Ixway.Observe.Slice` reads the same figures from the
      rollups where they can answer and the raw ledger where they cannot,
      refreshed on the fold-driven throttle the spend page uses, and the
      heading says "filtered · refreshed *N* s ago" — a filtered figure is
      a query, not a fold, and the page says so rather than let a live
      pulse claim otherwise.

  No default chip hides ixway's own traffic here, unlike `/sessions`: the
  fold has no class partition, so a default `not[class]=` would put every
  reader on the query lane by default and the fold lane would serve nobody.
  The class chips are one click away in the bar.
  """

  use IxwayWeb, :live_view

  import IxwayWeb.ExploreLink, only: [explore_link: 1]
  import IxwayWeb.FilterComponents
  import IxwayWeb.OnboardingComponents, only: [get_started: 1, setup_complete?: 0]
  import IxwayWeb.OverviewShared

  import IxwayWeb.OverviewLive.Panels

  alias Ixway.Observe.{Ledger, Overview, Sessions, Slice}
  alias Ixway.Org
  alias Ixway.Org.{Gate, SpendShare, UnitSeries}
  alias Ixway.Query.Filter

  alias IxwayWeb.{Breakdown, Drill, ExploreLink, Filters, PeriodDelta, ScopeLine}
  alias IxwayWeb.SessionLive.Index, as: SessionIndex
  alias IxwayWeb.TimeText

  # This page's allowlist, and how its URL is read. See `IxwayWeb.Filters`.
  @dims [
          :window,
          :key,
          :model,
          :backend,
          :request_class,
          :user,
          :org_unit,
          :principal
        ] ++ [:work_repository]
  @filter_opts [entity: :requests, default_window: :week]

  @doc """
  The page's allowlist and codec options, for Ask's page context
  (`IxwayWeb.AskContext`), which reads this page's URL the way the page does.
  """
  @spec filter_spec() :: {Filters.dims(), Filters.opts()}
  def filter_spec, do: {@dims, @filter_opts}

  # The query lane refreshes off the fold's broadcasts — a settled request
  # always produces one — throttled to this many seconds, the same pacing
  # the spend page's queried sections use. Idle deployments cost nothing.
  @refresh_throttle_s 15

  # How often the query lane's "refreshed N s ago" stamp is redrawn.
  @tick_ms 5_000

  # The tiles' previous-window figures are re-read at most this often. A
  # relative window's previous slides with it, but a comparison minutes old
  # still answers "is this more than last time"; it is one rollup read, kept
  # off the fold lane's live path.
  @previous_ttl_s 300

  # The figures this page draws; the key and person tables are the spend page's.
  @figures [:summary, :hourly]

  @impl true
  def mount(_params, _session, socket) do
    report? = IxwayWeb.AccessPolicy.organization_report?(socket.assigns.current_scope)
    socket = assign(socket, page_title: "Overview", report?: report?)
    {:ok, if(report?, do: mount_report(socket), else: socket)}
  end

  defp mount_report(socket) do
    socket
    |> assign(:baseline_declared?, baseline_declared?())
    |> assign(:setup_complete?, setup_complete?())
    |> assign(:traffic_history, :unknown)
    |> assign_report_access()
    |> assign(:filter_opts, @filter_opts)
    |> assign(:presets, Filters.org_presets())
    |> assign(:lane, :fold)
    |> assign(:window, nil)
    |> assign(:read_at, nil)
    |> assign(:lanes, %{})
    |> assign(:counts, %{})
    |> assign(:spend_by, :model)
    |> assign(:spend_colors, %{})
    |> assign(:lead_unit, :spend)
    |> assign(:trend, nil)
    |> assign(:trend_period, nil)
    |> assign(:share_period, nil)
    |> assign(:trend_state, :pending)
    |> assign(:trend_key, nil)
    |> assign(:share_unattributed?, false)
    |> assign(:share_rows, [])
    |> assign(:share_state, :pending)
    |> assign(:share_read_at, nil)
    |> assign(:share_key, nil)
    |> assign(:session_count, nil)
    |> assign(:session_delta, nil)
    |> assign(:sessions_read_at, nil)
    |> assign(:units, nil)
    |> assign(:units_state, :hidden)
    |> assign(:units_key, nil)
    |> grant_options()
    |> assign(:now, DateTime.utc_now())
  end

  defp assign_report_access(socket) do
    scope = socket.assigns.current_scope

    Ixway.Access.pass(fn ->
      socket
      |> Filters.assign_reader_dims(@dims, :requests)
      |> assign(
        :share_people?,
        IxwayWeb.AccessPolicy.org_people?(scope) or IxwayWeb.AccessPolicy.unit_people?(scope)
      )
      |> assign(:spend_open?, IxwayWeb.AccessPolicy.allowed?(IxwayWeb.SpendLive, scope))
      |> assign(:sessions_open?, IxwayWeb.AccessPolicy.allowed?(SessionIndex, scope))
      |> assign(:reader, IxwayWeb.AccessPolicy.link_admission(scope))
      |> assign(
        :connect_open?,
        IxwayWeb.AccessPolicy.discoverable?(IxwayWeb.HarnessLive, scope)
      )
      |> assign_grant()
    end)
  end

  # The by-unit lead reads the window and, at most, a unit: any other chip
  # changes the population the stat tiles count, which the rollup the chart
  # folds cannot narrow.
  defp units_chart?(filter),
    do: Enum.all?(Filter.clauses(filter), &match?({:org_unit, op, _} when op in [:eq, :in], &1))

  # The next wider window a quiet one offers, with the words its link uses.
  defp widen_window(:hour), do: :day
  defp widen_window(:day), do: :week
  defp widen_window(:week), do: :month
  defp widen_window(_window), do: nil

  defp widen_label(:day), do: "24 hours"
  defp widen_label(:week), do: "7 days"
  defp widen_label(:month), do: "30 days"

  @impl true
  def handle_params(_params, _uri, %{assigns: %{report?: false}} = socket), do: {:noreply, socket}

  def handle_params(params, _uri, socket) do
    # Re-read on every address, so a withdrawn disclosure closes its
    # dimensions at the next filter change. A changed allowlist rebuilds the
    # options, so the grant narrowing is applied over them again.
    first_join? = connected?(socket) and is_nil(socket.assigns.trend_key)
    dims = socket.assigns.dims
    socket = Filters.assign_reader_dims(socket, @dims, :requests)
    socket = if socket.assigns.dims == dims, do: socket, else: grant_options(socket)
    {filter, socket} = pin_grant(Filters.parse(params, socket.assigns.dims, @filter_opts), socket)

    socket =
      socket
      |> prepare_chart_period(filter)
      |> assign(:filter, filter)
      |> assign(:trend_state, :pending)
      |> assign(:trend_key, System.unique_integer([:positive]))
      |> assign(:units, nil)
      |> assign(:units_key, System.unique_integer([:positive]))
      |> assign(:share_key, System.unique_integer([:positive]))
      |> assign(:share_state, :pending)
      |> assign(:units_state, if(units_chart?(filter), do: :pending, else: :hidden))
      |> assign(:via, Filters.via(params))
      |> assign(:previous, nil)
      |> assign(:previous_at, nil)
      |> assign(:previous_key, System.unique_integer([:positive]))

    socket =
      socket
      |> enter_lane(lane(filter))
      |> assign(session_count: nil, session_delta: nil)
      |> load_sessions()
      |> load_previous()

    # Start the first chart through the same fresh permission check as a panel refresh.
    # Later patches keep the previous chart visible until the replacement reaches the client.
    if first_join?,
      do: handle_event("refresh", %{"section" => "trend"}, socket),
      else: {:noreply, socket}
  end

  # A period change may keep completed charts on screen while their replacement
  # is read. A different population or disclosure policy clears those results.
  defp prepare_chart_period(socket, filter) do
    if socket.assigns.share_period || socket.assigns.trend_period do
      context = chart_context(socket, filter, Gate.settings())

      socket
      |> retain_share(context)
      |> retain_trend(context)
    else
      socket
    end
  end

  defp chart_period(socket, gate) do
    filter = socket.assigns.filter
    %{filter: filter, context: chart_context(socket, filter, gate)}
  end

  defp chart_context(socket, filter, gate),
    do: {socket.assigns.current_scope, socket.assigns.grant, %{filter | time_range: nil}, gate}

  defp retain_share(%{assigns: %{share_period: %{context: context}}} = socket, context),
    do: socket

  defp retain_share(socket, _),
    do: assign(socket, share_period: nil, share_rows: [], share_read_at: nil)

  defp retain_trend(%{assigns: %{trend_period: %{context: context}}} = socket, context),
    do: socket

  defp retain_trend(socket, _), do: assign(socket, trend_period: nil, trend: nil)

  # The fold lane: subscribe to the window and paint its snapshot — no
  # query. The query lane: subscribe to the day window for the settle
  # signal, read the slice now, and start the stamp's clock.
  defp enter_lane(socket, {:fold, window}) do
    socket
    |> assign(:lane, :fold)
    |> assign(:window, window)
    |> assign(:read_at, nil)
    |> assign(:counts, %{})
    |> subscribe_window(window)
    |> apply_snapshot(Overview.snapshot(window))
    |> assign_lead_unit()
    |> check_history()
  end

  defp enter_lane(socket, :query) do
    if connected?(socket) and socket.assigns.lane == :fold,
      do: Process.send_after(self(), :tick, @tick_ms)

    socket
    |> assign(:lane, :query)
    |> assign(:window, nil)
    |> subscribe_window(:day)
    |> read_slice(@figures)
    |> assign_lead_unit()
    |> assign(:now, DateTime.utc_now())
  end

  # Which measure leads the tile row, decided where the summary is read so
  # `render/1` only reads an assign (the lead-unit rule: under half priced,
  # the token tile takes the hero and Spend is a labelled subtotal).
  defp assign_lead_unit(%{assigns: %{summary: summary}} = socket),
    do: assign(socket, :lead_unit, lead_unit(summary.requests, unpriced: summary.unpriced))

  # Only the unfiltered organization fold can show first-client guidance.
  # Keep the retained-history probe off the disconnected render and the live fold.
  defp check_history(%{assigns: %{summary: %{requests: count}}} = socket)
       when is_integer(count) and count > 0,
       do: assign(socket, :traffic_history, true)

  defp check_history(%{assigns: %{traffic_history: :unknown, setup_complete?: false}} = socket) do
    if connected?(socket),
      do:
        socket
        |> assign(:traffic_history, :loading)
        |> start_async(:traffic_history, &Ledger.traffic_seen?/0),
      else: socket
  end

  defp check_history(socket), do: socket

  defp authorized_handle_event("filter", params, socket) do
    {:noreply,
     push_patch(socket,
       to: ~p"/organization?#{Filters.to_params(params, socket.assigns.dims, @filter_opts)}"
     )}
  end

  defp authorized_handle_event("clear", _params, socket),
    do: {:noreply, push_patch(socket, to: ~p"/organization")}

  # The by-unit lead loads when its placeholder reaches the browser
  # (`phx-mounted`), never on mount: opening the dashboard stays as cheap
  # against a large ledger as against an empty one. `refresh` is the one read
  # event; the section says which part is asking.
  defp authorized_handle_event("refresh", %{"section" => "trend"}, socket),
    do: {:noreply, load_trend(socket)}

  # One selector drives both spend panels, so a part wears one colour and one
  # name in the share and in the trend.
  defp authorized_handle_event("share", %{"by" => by}, socket) do
    selected = Enum.find([:model, :unit, :people, :work], &(Atom.to_string(&1) == by))

    if selected && (selected != :people or people_share?(socket)) do
      {:noreply,
       socket
       |> assign(share_rows: [], share_period: nil, share_read_at: nil)
       |> assign(trend: nil, trend_period: nil)
       |> assign(:spend_by, selected)
       |> assign(:spend_colors, %{})
       |> assign(:share_state, :pending)
       |> assign(:share_key, System.unique_integer([:positive]))
       |> assign(:trend_state, :pending)
       |> assign(:trend_key, System.unique_integer([:positive]))
       |> load_share()
       |> load_trend()}
    else
      {:noreply, socket}
    end
  end

  defp authorized_handle_event("share_unattributed", _params, socket),
    do: {:noreply, update(socket, :share_unattributed?, &(not &1))}

  defp authorized_handle_event("refresh", %{"section" => "share"}, socket),
    do: {:noreply, load_share(socket)}

  defp authorized_handle_event("refresh", %{"section" => "units"}, socket),
    do: {:noreply, load_units(socket)}

  defp authorized_handle_event("refresh", _params, %{assigns: %{lane: :query}} = socket),
    do:
      {:noreply,
       socket |> read_slice(@figures) |> assign_lead_unit() |> assign(:now, DateTime.utc_now())}

  defp authorized_handle_event("refresh", _params, socket), do: {:noreply, socket}

  defp people_share?(socket),
    do:
      IxwayWeb.AccessPolicy.org_people?(socket.assigns.current_scope) or
        IxwayWeb.AccessPolicy.unit_people?(socket.assigns.current_scope)

  defp load_trend(%{assigns: %{trend_state: :pending}} = socket) do
    filter = socket.assigns.filter
    by = socket.assigns.spend_by
    key = socket.assigns.trend_key
    gate = Gate.settings()

    socket
    |> assign(:trend_state, :loading)
    |> start_async({:trend, key}, fn -> {SpendShare.trend(filter, by, gate), gate} end)
  end

  defp load_trend(socket), do: socket

  defp load_share(%{assigns: %{share_state: :pending}} = socket) do
    filter = socket.assigns.filter
    by = socket.assigns.spend_by
    key = socket.assigns.share_key
    gate = Gate.settings()

    socket
    |> assign(:share_state, :loading)
    |> start_async({:share, key}, fn -> {SpendShare.read(filter, by, gate), gate} end)
  end

  defp load_share(socket), do: socket

  # One colour per part for the whole page, assigned where the rows are read:
  # the share's named parts when it has them, otherwise the trend's series by
  # their total. Both panels reuse the mapping, so a part keeps its hue.
  defp assign_spend_colors(%{assigns: %{share_rows: [_ | _] = rows}} = socket) do
    entities =
      for row <- rows,
          Map.get(row, :kind) not in [:other, :unattributed],
          do: {row.label, row.value}

    assign(socket, :spend_colors, Breakdown.colors(entities))
  end

  defp assign_spend_colors(%{assigns: %{trend: %{series: [_ | _] = series}}} = socket) do
    entities =
      for row <- series,
          do: {row.label, row.points |> Map.values() |> Enum.reject(&is_nil/1) |> sum_values()}

    assign(socket, :spend_colors, Breakdown.colors(entities))
  end

  defp assign_spend_colors(socket), do: socket

  defp sum_values([]), do: nil
  defp sum_values(values), do: Enum.reduce(values, Decimal.new(0), &Decimal.add(&2, &1))

  defp load_units(%{assigns: %{units_state: :pending}} = socket) do
    filter = socket.assigns.filter
    restrict = restrict_to(filter)
    key = socket.assigns.units_key

    socket
    |> assign(:units_state, :loading)
    |> start_async({:units, key}, fn ->
      UnitSeries.read(filter, restrict: restrict, floor: Gate.settings().min_group_size)
    end)
  end

  defp load_units(socket), do: socket

  defp restrict_to(filter) do
    case requested_units(filter) do
      [] -> nil
      ids -> ids
    end
  end

  # Use the session index's filter defaults and merged conversation population.
  # This grouped count is read off the LiveView process and never at tail rate.
  defp load_sessions(socket) do
    if connected?(socket) do
      {dims, opts} = SessionIndex.filter_spec()
      filter = Filters.parse(Filters.encode(socket.assigns.filter), dims, opts)

      socket
      |> cancel_async(:session_counts)
      |> assign(:sessions_read_at, nil)
      |> start_async(:session_counts, fn ->
        count = Sessions.overview_count(filter)
        previous = Org.previous_window(filter)

        delta =
          previous && PeriodDelta.tile(Org.delta(count, Sessions.overview_count(previous)), :up)

        {count, delta}
      end)
    else
      socket
    end
  end

  defp refresh_sessions(%{assigns: %{sessions_read_at: %DateTime{} = at}} = socket) do
    if DateTime.diff(DateTime.utc_now(), at) >= @refresh_throttle_s,
      do: load_sessions(socket),
      else: socket
  end

  defp refresh_sessions(socket), do: socket

  # The same summary over the window before this one
  # (`Slice.previous_summary/2`, from the hour rollups wherever they can
  # answer), read after the page is connected and outside the LiveView
  # process, so the fold lane's mount still costs no ledger query. The filter
  # is the pinned one, so a unit-scoped reader's comparison stays inside
  # their grant. An unbounded window has no previous: the result is nil and
  # the tiles draw no delta.
  defp load_previous(socket) do
    if connected?(socket) do
      filter = socket.assigns.filter
      key = socket.assigns.previous_key

      socket
      |> assign(:previous_at, DateTime.utc_now())
      |> start_async({:previous, key}, fn -> Slice.previous_summary(filter) end)
    else
      socket
    end
  end

  defp refresh_previous(%{assigns: %{previous_at: %DateTime{} = at}} = socket) do
    if DateTime.diff(DateTime.utc_now(), at) >= @previous_ttl_s,
      do: load_previous(socket),
      else: socket
  end

  defp refresh_previous(socket), do: socket

  @impl true
  def handle_async(:session_counts, {:ok, {count, delta}}, socket),
    do:
      {:noreply,
       assign(socket,
         session_count: count,
         session_delta: delta,
         sessions_read_at: DateTime.utc_now()
       )}

  def handle_async(:session_counts, {:exit, _reason}, socket),
    do:
      {:noreply,
       assign(socket,
         session_count: nil,
         session_delta: nil,
         sessions_read_at: DateTime.utc_now()
       )}

  def handle_async(:traffic_history, {:ok, seen?}, socket),
    do:
      {:noreply,
       assign(socket, :traffic_history, socket.assigns.traffic_history == true or seen?)}

  def handle_async(:traffic_history, {:exit, _}, socket),
    do: {:noreply, assign(socket, :traffic_history, :unknown)}

  def handle_async({:previous, key}, {:ok, summary}, %{assigns: %{previous_key: key}} = socket),
    do: {:noreply, assign(socket, :previous, summary)}

  # A failed comparison is no comparison: the tiles read as bare figures.
  def handle_async({:previous, key}, {:exit, _}, %{assigns: %{previous_key: key}} = socket),
    do: {:noreply, assign(socket, :previous, nil)}

  def handle_async({:previous, _stale}, _result, socket), do: {:noreply, socket}

  def handle_async({:trend, key}, {:ok, {trend, gate}}, %{assigns: %{trend_key: key}} = socket) do
    if socket.assigns.spend_by != :people or
         (people_share?(socket) and Gate.persons_allowed?(Gate.settings())) do
      {:noreply,
       socket
       |> assign(:trend_period, chart_period(socket, gate))
       |> assign(:trend, trend)
       |> assign(:trend_state, :ready)
       |> assign_spend_colors()}
    else
      {:noreply, assign(socket, trend_state: :failed, trend: nil, trend_period: nil)}
    end
  end

  def handle_async({:trend, key}, {:exit, _}, %{assigns: %{trend_key: key}} = socket),
    do: {:noreply, assign(socket, trend_state: :failed, trend: nil, trend_period: nil)}

  def handle_async({:trend, _}, _result, socket), do: {:noreply, socket}

  @impl true
  def handle_async({:share, key}, {:ok, {rows, gate}}, %{assigns: %{share_key: key}} = socket) do
    if socket.assigns.spend_by != :people or
         (people_share?(socket) and Gate.persons_allowed?(Gate.settings())) do
      {:noreply,
       socket
       |> assign(:share_period, chart_period(socket, gate))
       |> assign(:share_rows, rows)
       |> assign(:share_state, :ready)
       |> assign(:share_read_at, DateTime.utc_now())
       |> assign_spend_colors()}
    else
      {:noreply,
       assign(socket, share_state: :failed, share_rows: [], share_period: nil, share_read_at: nil)}
    end
  end

  def handle_async({:share, key}, {:exit, _}, %{assigns: %{share_key: key}} = socket),
    do:
      {:noreply,
       assign(socket, share_state: :failed, share_rows: [], share_period: nil, share_read_at: nil)}

  def handle_async({:share, _}, _result, socket), do: {:noreply, socket}

  def handle_async({:units, key}, {:ok, series}, %{assigns: %{units_key: key}} = socket),
    do: {:noreply, socket |> assign(:units, series) |> assign(:units_state, :ready)}

  def handle_async({:units, key}, {:exit, _reason}, %{assigns: %{units_key: key}} = socket),
    do: {:noreply, assign(socket, :units_state, :failed)}

  def handle_async({:units, _stale}, _result, socket), do: {:noreply, socket}

  @impl true
  def handle_info({:overview, _, _}, %{assigns: %{report?: false}} = socket),
    do: {:noreply, socket}

  def handle_info({:overview, window, snapshot}, %{assigns: %{lane: :fold}} = socket) do
    {:noreply,
     socket
     |> handle_overview(window, snapshot)
     |> assign_lead_unit()
     |> check_history()
     |> refresh_sessions()
     |> refresh_previous()}
  end

  # A broadcast on the query lane is the signal that rows settled, not the
  # figures: those are re-read on the throttle.
  def handle_info({:overview, _window, _snapshot}, socket) do
    if stale?(socket, @refresh_throttle_s),
      do:
        {:noreply,
         socket
         |> read_slice(@figures)
         |> assign_lead_unit()
         |> assign(:now, DateTime.utc_now())
         |> refresh_sessions()
         |> refresh_previous()},
      else: {:noreply, socket}
  end

  def handle_info(:tick, %{assigns: %{lane: :query}} = socket) do
    Process.send_after(self(), :tick, @tick_ms)
    {:noreply, assign(socket, :now, DateTime.utc_now())}
  end

  def handle_info(:tick, socket), do: {:noreply, socket}

  @impl true
  def render(%{report?: false} = assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:overview}
    >
      <.page_heading title="Overview" scope="Your projects" />
      <.link
        :if={@dashboard_shell.admission.applications}
        navigate={~p"/applications"}
        class="link link-primary"
      >View my applications</.link>
      <.link
        :if={@dashboard_shell.admission.workload}
        id="project-workload"
        navigate={~p"/workload"}
        class="link link-primary"
      >View project workload</.link>
    </Layouts.app>
    """
  end

  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:overview}
      filter={@filter}
    >
      <div class="flex flex-wrap items-center justify-between gap-3">
        <%!--
          On the fold lane the pulse says the figures are live rather than
          leaving it to be inferred from numbers that happen to move, and the
          count beside it is what the deltas have folded in since the last
          reconcile — the honest answer to "how much of this hasn't been
          checked against Postgres yet". On the query lane there is no pulse:
          a filtered figure is a query, and the stamp says how old.
        --%>
        <.page_heading
          :if={@lane == :fold}
          title="Overview"
          live
          id="overview-live"
          scope={fold_scope(@filter, @summary)}
          ask={ask_context(@filter, @lane)}
          current_scope={@current_scope}
          views={@saved_views}
        >
          <:info label="About the overview">
            Everything this gateway has proxied in the window, kept current as requests settle.
          </:info>
          <:aside>
            <span
              :if={@live_rows > 0}
              id="overview-live-rows"
              class="badge badge-ghost badge-sm tabular-nums"
            >
              {delimit(@live_rows)} new
            </span>
          </:aside>
        </.page_heading>

        <.page_heading
          :if={@lane == :query}
          title="Overview"
          scope={query_scope(@filter, @summary, @read_at)}
          ask={ask_context(@filter, @lane)}
          current_scope={@current_scope}
          views={@saved_views}
        >
          <:info label="About the overview">
            Everything this gateway has proxied in the window, narrowed to the filter.
          </:info>
          <:aside>
            <span
              id="overview-filtered"
              class="badge badge-ghost badge-sm tabular-nums"
              title={lanes_title(@lanes)}
            >
              filtered · read {TimeText.ago(@read_at, @now)}
            </span>
          </:aside>
        </.page_heading>

        <button
          :if={@lane == :query}
          id="overview-refresh"
          phx-click="refresh"
          class="btn btn-sm btn-ghost"
          title="Re-read now"
        >
          <.icon name="hero-arrow-path" class="size-4" />
        </button>
      </div>

      <.filter_bar
        primary={[:model, :backend, :principal, :org_unit]}
        id="overview-filters"
        dims={@dims}
        filter={@filter}
        opts={@filter_opts}
        options={@options}
        counts={@counts}
        presets={@presets}
      />

      <.scope_banner
        filter={@filter}
        opts={@filter_opts}
        via={@via}
        clear={~p"/organization"}
        options={@options}
      />

      <%!--
        Only ever visible when the accumulated figures disagreed with the
        ledger. That is a bug in the fold, not weather — surfaced rather than
        quietly corrected, because a drift nobody sees is the exact failure
        that made an earlier version refuse to accumulate at all.
      --%>
      <div :if={@drift} id="overview-drift" class="alert alert-warning alert-soft text-sm">
        <.icon name="hero-exclamation-triangle" class="size-4 shrink-0" />
        <span>
          Live figures drifted from the ledger by {@drift.requests} request(s) and have been
          corrected. Window expiry and rows still in flight are already accounted for, so this
          means a settled row was genuinely counted differently in memory than in Postgres.
        </span>
      </div>

      <.get_started
        :if={
          @summary.requests in [nil, 0] and @lane == :fold and not @setup_complete? and
            @traffic_history == false
        }
        id="overview-get-started"
        title="Connect your first client"
        connect_open?={@connect_open?}
      />

      <div id="overview-stats" class="ix-stats">
        <%!-- under half priced the token tile leads and Spend is a labelled subtotal --%>
        <.overview_tokens :if={@lead_unit == :tokens} summary={@summary} tone={:hero} />
        <%!--
          Spend opens its own breakdown over the same scope. With nothing
          priced the tile's one next step is loading prices, so it does not
          drill.
        --%>
        <.stat
          id="overview-spend"
          label={if @lead_unit == :spend, do: "Spend", else: "Spend, subtotal"}
          icon="hero-banknotes"
          tone={if @lead_unit == :spend, do: :hero, else: :neutral}
          hint={spend_hint(@lead_unit, @summary)}
          delta={tile_delta(@summary, @previous, :spend)}
          href={
            if(@spend_open? and not nothing_priced?(@summary),
              do: Drill.to({:spend, @filter}, %{via: :overview, reader: @reader})
            )
          }
        >
          <span
            :if={nothing_priced?(@summary)}
            id="overview-nothing-priced"
            class="text-lg text-base-content/70"
          >
            Nothing priced yet
          </span>
          <.money :if={!nothing_priced?(@summary)} compact amount={@summary.cost_usd} />
          <:note :if={!nothing_priced?(@summary) and cost_parts_text(@summary)}>
            <.cost_parts id="overview-spend-parts" counters={@summary} />
          </:note>
          <:note :if={nothing_priced?(@summary)}>
            <.link
              id="overview-spend-pricing"
              navigate={pricing_refresh_path()}
              class="link link-primary"
            >
              Refresh provider pricing
            </.link>
          </:note>
        </.stat>

        <.stat
          id="stat-sessions"
          label="Sessions"
          icon="hero-chat-bubble-left-right"
          delta={@session_delta}
          href={
            if @sessions_open?, do: Drill.to({:sessions, @filter}, %{via: :overview, reader: @reader})
          }
        >
          <.metric_number value={@session_count} />
        </.stat>

        <%!-- drill: none — a money total; the savings page is its own statement --%>
        <.stat
          id="overview-saved"
          label="Saved vs baseline, all traffic"
          icon="hero-arrow-trending-down"
          tone={saving_tone(@summary.saving_usd)}
          hint={baseline_hint(@summary, @baseline_declared?)}
          delta={tile_delta(@summary, @previous, :saving)}
        >
          <.money compact amount={@summary.saving_usd} />
          <:note :if={not @baseline_declared? and @summary.requests > 0}>
            <.link
              id="overview-saved-baseline"
              navigate={baseline_settings_path()}
              class="link link-primary"
            >
              Declare a baseline in Settings
            </.link>
          </:note>
          <:info label="About this figure">
            Counts every request in scope, including Ixway's own extraction and
            classification calls. The Savings page's Saved covers customer traffic only.
          </:info>
          <:note :if={@baseline_declared?}>
            <.link id="overview-saved-statement" navigate={~p"/savings"} class="link link-primary">
              Customer statement in Savings
            </.link>
          </:note>
        </.stat>

        <%!-- drill: none — a token total is not a list; the request volume chart has the hourly drill --%>
        <%!-- Input is total input; nil (shown —, no cache share) for a window
             that includes hours folded before the rollups recorded it --%>
        <.overview_tokens :if={@lead_unit == :spend} summary={@summary} tone={:neutral} />
      </div>

      <.spend_by_choice by={@spend_by} people?={@share_people?} />

      <div
        id="overview-spend-charts"
        class="grid min-w-0 gap-4 xl:grid-cols-[minmax(0,1fr)_minmax(0,2fr)]"
      >
        <.share_panel
          rows={@share_rows}
          by={@spend_by}
          colors={@spend_colors}
          unattributed?={@share_unattributed?}
          state={@share_state}
          filter={(@share_period && @share_period.filter) || @filter}
          has_result={@share_period != nil}
          load_key={@share_key}
          read_at={@share_read_at}
          reader={@reader}
        />

        <.trend_panel
          state={@trend_state}
          trend={@trend}
          colors={@spend_colors}
          load_key={@trend_key}
          filter={(@trend_period && @trend_period.filter) || @filter}
          has_result={@trend_period != nil}
          reader={@reader}
        />
      </div>

      <span
        :if={@units_state == :pending}
        id={"overview-adoption-load-#{@units_key}"}
        phx-mounted={JS.push("refresh", value: %{section: "units"})}
      />
      <.adoption_panel
        :if={@units_state == :ready and @units.configured?}
        units={@units}
        filter={@filter}
        reader={@reader}
      />

      <.panel
        id="overview-volume"
        title="Request volume"
        subtitle="Per hour"
        viz="overview-volume-viz"
      >
        <:actions>
          <.explore_link id="overview-volume-explore" filter={@filter} spec={volume_spec(@filter)} />
        </:actions>
        <:info label="About request volume">
          Requests per hour, zero-filled. Where you can open the request ledger, a bar opens it
          narrowed to that hour.
        </:info>
        <.volume_viz buckets={@hourly} filter={@filter} reader={@reader} />
        <div :if={@summary.requests in [nil, 0]} id="overview-empty">
          <p
            :if={(@setup_complete? or @traffic_history == true) and @lane == :fold}
            class="px-4 py-6 text-sm text-base-content/70"
          >
            No requests {Filters.window_label(@filter)}
            <.link
              :if={widen_window(@window)}
              id="overview-widen-window"
              patch={~p"/organization?window=#{widen_window(@window)}"}
              class="link"
            >
              · Show {widen_label(widen_window(@window))}
            </.link>
          </p>
          <.empty_state
            :if={not ((@setup_complete? or @traffic_history == true) and @lane == :fold)}
            reason={:window}
            title="No traffic in this window"
          >
            Request volume will appear here once requests arrive.
          </.empty_state>
        </div>
      </.panel>
      {live_render(@socket, IxwayWeb.PinnedQueriesLive,
        id: "pinned-queries-live",
        session: %{"owner_id" => @current_scope.user.id, "user_token" => @authorization_session}
      )}
    </Layouts.app>
    """
  end

  # Spend's coverage line: while Spend leads, the shared unpriced hint; as a
  # subtotal, how many of the requests the subtotal covers.
  defp spend_hint(:spend, summary), do: unpriced_hint(summary)

  defp spend_hint(:tokens, summary) do
    if nothing_priced?(summary),
      do: unpriced_hint(summary),
      else:
        "#{delimit(summary.requests - summary.unpriced)} of #{delimit(summary.requests)} requests priced"
  end

  attr :summary, :map, required: true
  attr :tone, :atom, required: true

  # Input is total input; nil (shown —, no cache share) for a window that
  # includes hours folded before the rollups recorded it.
  defp overview_tokens(assigns) do
    ~H"""
    <.token_tile
      id="overview-tokens"
      icon="hero-hashtag"
      tone={@tone}
      input={@summary[:total_input_tokens]}
      output={@summary.output_tokens}
      cache_read={@summary.cache_read_tokens}
    />
    """
  end

  # A tile's change against the previous window. Money compares only when
  # both windows are wholly priced: a partial total against a partial total
  # is a comparison of whatever happened to have a price, so it draws nothing
  # rather than a percentage that looks measured.
  defp tile_delta(_summary, nil, _figure), do: nil

  defp tile_delta(summary, previous, :spend) do
    if priced?(summary, :unpriced) and priced?(previous, :unpriced),
      do: Org.delta(summary.cost_usd, previous.cost_usd) |> PeriodDelta.tile(:down)
  end

  defp tile_delta(summary, previous, :saving) do
    if priced?(summary, :baseline_unpriced) and priced?(previous, :baseline_unpriced),
      do: Org.delta(summary.saving_usd, previous.saving_usd) |> PeriodDelta.tile(:up)
  end

  defp priced?(summary, field), do: Map.get(summary, field) == 0

  defp fold_scope(filter, summary),
    do: ScopeLine.live({summary.requests, "request"}, nil, extra: [Filters.window_short(filter)])

  defp query_scope(filter, summary, read_at),
    do: ScopeLine.read(filter, {summary.requests, "request"}, read_at, filtered: true)

  defp ask_context(filter, lane),
    do: %{
      page: "Organization overview",
      window: Filters.window_short(filter),
      lane: to_string(lane)
    }

  defp volume_spec(filter) do
    ExploreLink.spec(filter, [%{"time" => "hour"}], [%{"count" => true}], %{
      "shape" => "timeseries",
      "order_by" => [%{"time" => "asc"}]
    })
  end

  @impl true
  def handle_event(_event, _params, %{assigns: %{report?: false}} = socket),
    do: {:noreply, socket}

  def handle_event(event, params, socket) do
    IxwayWeb.AccessPolicy.event(__MODULE__, event, params, socket, fn params, socket ->
      authorized_handle_event(event, params, socket)
    end)
  end
end
