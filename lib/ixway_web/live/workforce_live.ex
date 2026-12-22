defmodule IxwayWeb.WorkforceLive do
  @moduledoc """
  Who spent it, and what for — the org tree as a drillable page
  (ADR-0065, ADR-0066, ADR-0067).

  One view, three levels. The URL names the level through the shared
  filter codec — nothing (`/workforce`) is the organisation, `?org_unit=`
  is a unit, `?principal=` is a person or agent (or `unattributed`, the
  remainder nobody claims) — and `window=` bounds it. Every level renders
  the same shape: the scope's spend with its unpriced count, its sessions
  by archetype, its activity mix with the residual buckets stated, what
  came out of it (durable outputs and the labeler's work products, with the
  producing turns' cost beside the count — two numbers, never a ratio), its
  priced waste partition, adoption where the roster is marked complete, and
  the coverage line that sizes every label-shaped figure. The children
  table conserves: units + direct members (+ unattributed at the org) equal
  the total above it, and the unattributed row is never omitted.

  Every level also shows two more things. Each tile carries its change
  against the previous window of the same length (`Ixway.Org.deltas/3`,
  read through the same readers with a shifted range; none for an
  unbounded window), and a *Debt & opportunity* panel shows the
  inference-debt recommendations whose introducing requests fall in the
  scope (`Ixway.Org.debt/2`) — only when an intel generation exists, with
  withheld reasons left withheld (ADR-0042).

  ## The gate

  `Ixway.Org.Gate` runs on every read. Principal rows are folded into a
  stated row when `insights.individual_level` is off or the floor is above
  one; a unit under `insights.min_group_size` active members folds into
  its parent's total with a row saying so; prose beside a name — a
  session's purpose, an output's title — renders only with
  `insights.individual_narratives` on. A `principal=` the gate refuses is
  an ignored chip and the org renders, never a silent slice (R5). The
  header states all three settings' effect and links to where they change.

  ## Read off the mount

  A browser revisiting the unfiltered organization window can reuse its own
  report for thirty seconds. New arrivals appear on the next scheduled refresh
  or an explicit Refresh, both of which read the current data. Directory or
  privacy changes invalidate retained reports.

  The reads walk the labeled plane like `IxwayWeb.InsightsLive`'s, so they
  run in one `start_async` task: the join returns on a skeleton, the panels
  arrive together, and a refresh keeps the last answer on screen. Nothing
  here is folded from the ingest tail; labels land minutes after traffic.
  """

  use IxwayWeb, :live_view

  import IxwayWeb.FilterComponents

  import IxwayWeb.OverviewShared,
    only: [
      assign_grant: 1,
      grant_options: 1,
      grant_read_options: 1,
      pin_grant: 2,
      refuse_foreign_principal: 2
    ]

  import IxwayWeb.SpendMapComponents, only: [spend_map: 1, parse_split: 1]

  import IxwayWeb.WorkforceLive.Panels

  alias Ixway.Observe.Extract
  alias Ixway.Observe.Extract.Insights
  alias Ixway.Observe.Slice
  alias Ixway.Org
  alias Ixway.Org.{Gate, SpendMap, WorkforceSnapshots}
  alias Ixway.Query.{Filter, ReadPolicy}
  alias IxwayWeb.{Breakdown, Drill, Filters, PersonProse}
  alias IxwayWeb.{ScopeLine, SpendMapComponents}

  # This page's allowlist, and how its URL is read. See `IxwayWeb.Filters`.
  @dims [:window, :org_unit, :principal] ++ [:work_repository]
  @filter_opts [entity: :requests, default_window: :week]

  @doc """
  The page's allowlist and codec options, for Ask's page context
  (`IxwayWeb.AskContext`), which reads this page's URL the way the page does.
  """
  @spec filter_spec() :: {Filters.dims(), Filters.opts()}
  def filter_spec, do: {@dims, @filter_opts}

  @empty_totals %{
    requests: 0,
    unpriced: 0,
    cost_usd: nil,
    saving_usd: nil,
    input_tokens: nil,
    output_tokens: nil,
    total_input_tokens: nil
  }

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "People")
     |> assign(:reader, IxwayWeb.AccessPolicy.link_admission(socket.assigns.current_scope))
     |> assign(:admitted, MapSet.new())
     |> Filters.assign_reader_dims(@dims, :requests)
     |> assign(:filter_opts, @filter_opts)
     |> assign(:presets, Filters.org_presets())
     |> assign(:extraction_off?, Extract.configured_backend() == :off)
     |> assign(:loading?, true)
     |> assign(:loaded?, false)
     |> assign(:failed, nil)
     |> assign(:read_at, nil)
     |> assign(:refresh_timer, nil)
     |> assign(:map_split, :person)
     |> assign(:map_zoom, nil)
     |> assign(:lead_unit, :spend)
     |> assign(:person_colors, %{})
     |> assign(:map_colors, %{})
     |> assign(:model_colors, %{})
     |> assign(:person_pages, %{"sessions" => 1, "outputs" => 1})
     |> assign(:paging, %{"map-sessions" => Pagination.new()})
     |> assign(:can_change_narratives, PersonProse.can_change?(socket.assigns[:current_scope]))
     |> assign_grant()
     |> grant_options()
     |> assign(empty_results())}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    gate = ReadPolicy.gate(socket.assigns.authorization_read_scope.read_policy)
    # A changed allowlist rebuilds the options, so the grant narrowing is
    # applied over them again.
    dims = socket.assigns.dims
    socket = Filters.assign_reader_dims(socket, @dims, :requests)
    socket = if socket.assigns.dims == dims, do: socket, else: grant_options(socket)
    {filter, socket} = pin_grant(Filters.parse(params, socket.assigns.dims, @filter_opts), socket)
    {filter, socket} = refuse_foreign_principal(filter, socket)
    {filter, refusal} = gate_filter(filter, gate)

    socket =
      socket
      |> assign(:gate, gate)
      |> assign(:filter, filter)
      |> assign(:refusal, refusal)
      |> assign(:via, Filters.via(params))

    {:noreply, if(connected?(socket), do: read(cancel_async(socket, :read)), else: socket)}
  end

  # A `principal=` the gate refuses is parked as an ignored chip, with the
  # reason, and the page renders the level above it. The unattributed
  # remainder is not a person and is never refused.
  defp gate_filter(%Filter{} = filter, gate) do
    case {Org.scope_of(filter), Gate.person_refusal(gate)} do
      {{:principal, id}, refusal} when not is_nil(refusal) ->
        reason = if refusal == :individual_level_off, do: refusal, else: :below_floor

        filter =
          filter
          |> Filter.drop(:principal)
          |> Map.update!(:invalid, &(&1 ++ [%{param: "principal", raw: id, reason: reason}]))

        {filter, refusal}

      _allowed ->
        {filter, nil}
    end
  end

  defp authorized_handle_event("filter", params, socket) do
    {:noreply,
     push_patch(socket,
       to: ~p"/workforce?#{Filters.to_params(params, socket.assigns.dims, @filter_opts)}"
     )}
  end

  defp authorized_handle_event("clear", _params, socket),
    do: {:noreply, push_patch(socket, to: ~p"/workforce")}

  defp authorized_handle_event("refresh", _params, socket) do
    if organization_window?(socket.assigns),
      do: {:noreply, read_results(socket, true)},
      else: {:noreply, read(socket, true)}
  end

  defp authorized_handle_event("person_page", _params, %{assigns: %{loading?: true}} = socket),
    do: {:noreply, socket}

  defp authorized_handle_event("person_page", %{"table" => table, "page" => page}, socket)
       when table in ["sessions", "outputs"] and is_binary(page) do
    case Integer.parse(page) do
      {page, ""} when page > 0 ->
        filter = socket.assigns.filter
        grant = socket.assigns.grant
        opts = [limit: 26, offset: (page - 1) * 25]

        {:noreply,
         start_async(socket, {:person_page, table}, fn ->
           result =
             if table == "sessions",
               do: Org.sessions(filter, opts),
               else: Org.products(filter, opts)

           {filter, grant, table, page, result}
         end)}

      _ ->
        {:noreply, socket}
    end
  end

  defp authorized_handle_event(event, params, socket) when event in ~w(paginate page_size) do
    {:noreply, update(socket, :paging, &Pagination.apply_event(&1, params))}
  end

  # The spend map's view state: how blocks split, and which group fills the
  # frame. Neither is in the URL; a new read starts from the whole level.
  defp authorized_handle_event("group", %{"by" => by}, socket) do
    case parse_split(by) do
      nil ->
        {:noreply, socket}

      split ->
        {:noreply,
         socket |> assign(:map_split, split) |> assign(:map_zoom, nil) |> assign_colors()}
    end
  end

  defp authorized_handle_event("zoom", %{"block" => block, "group" => group}, socket),
    do:
      {:noreply,
       socket
       |> assign(:map_zoom, %{block: block, group: group})
       |> assign(:paging, %{"map-sessions" => Pagination.new()})}

  defp authorized_handle_event("zoom", _params, socket),
    do: {:noreply, assign(socket, :map_zoom, nil)}

  @impl true
  def handle_async({:person_page, _table}, _result, %{assigns: %{loading?: true}} = socket),
    do: {:noreply, socket}

  def handle_async({:person_page, _table}, {:exit, {:shutdown, :cancel}}, socket),
    do: {:noreply, socket}

  def handle_async({:person_page, table}, {:ok, {filter, grant, table, page, result}}, socket) do
    socket = assign_grant(socket)
    gate = Gate.settings()

    if filter == socket.assigns.filter and grant == socket.assigns.grant and
         IxwayWeb.AccessPolicy.allowed?(__MODULE__, socket.assigns.current_scope) and
         is_nil(Gate.person_refusal(gate)) do
      key = if table == "sessions", do: :sessions, else: :products

      {:noreply,
       socket
       |> assign(:gate, gate)
       |> assign(key, result)
       |> update(:person_pages, &Map.put(&1, table, page))
       |> assign_admitted()}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:person_page, _table}, {:exit, _reason}, socket),
    do: {:noreply, put_flash(socket, :error, "Could not load this page. Try again.")}

  def handle_async(:read, {:ok, {ticket, results}}, socket) do
    WorkforceSnapshots.store(ticket, results)
    {:noreply, deliver(socket, results)}
  end

  def handle_async(:read, {:exit, {:shutdown, :cancel}}, socket), do: {:noreply, socket}

  def handle_async(:read, {:exit, reason}, socket) do
    {:noreply, socket |> assign(:loading?, false) |> assign(:failed, reason)}
  end

  @impl true
  def handle_info(
        {:timeout, timer, :refresh_people},
        %{assigns: %{refresh_timer: timer}} = socket
      ) do
    if socket.assigns.loading?,
      do: {:noreply, schedule_refresh(socket, WorkforceSnapshots.lifetime())},
      else: {:noreply, read_results(socket, true)}
  end

  def handle_info({:timeout, _old_timer, :refresh_people}, socket), do: {:noreply, socket}

  defp schedule_refresh(socket, delay) do
    if previous = socket.assigns.refresh_timer, do: Process.cancel_timer(previous)
    timer = if delay, do: :erlang.start_timer(delay, self(), :refresh_people)
    assign(socket, :refresh_timer, timer)
  end

  defp read(socket, refresh? \\ false) do
    socket =
      socket
      |> cancel_async({:person_page, "sessions"})
      |> cancel_async({:person_page, "outputs"})
      |> grant_read_options()
      |> assign(:person_pages, %{"sessions" => 1, "outputs" => 1})
      |> assign(:map_zoom, nil)

    read_results(socket, refresh?)
  end

  defp read_results(socket, refresh?) do
    %{filter: filter, grant: grant, authorization_read_scope: scope} = socket.assigns
    gate = ReadPolicy.gate(scope.read_policy)
    socket = assign(socket, gate: gate, failed: nil)

    case snapshot(socket, refresh?) do
      {:hit, results, remaining} ->
        socket |> schedule_refresh(remaining) |> deliver(results)

      {:miss, ticket} ->
        socket
        |> schedule_refresh(if(ticket, do: WorkforceSnapshots.lifetime()))
        |> assign(:loading?, true)
        |> start_async(:read, fn -> {ticket, read_plane(filter, gate, grant)} end)
    end
  end

  # Retain only a complete organization's unfiltered window. An individual
  # drill or a unit grant always goes to its scoped readers.
  defp organization_window?(%{
         grant: nil,
         current_scope: %{auth_session_id: session},
         filter: %Filter{where: nil, invalid: []}
       }),
       do: not is_nil(session)

  defp organization_window?(_), do: false

  defp snapshot(%{assigns: assigns}, refresh?) do
    if organization_window?(assigns) do
      scope = assigns.authorization_read_scope
      caller = assigns.current_scope

      key =
        {caller.actor_id, caller.auth_session_id, scope.revision, scope.projects,
         scope.aggregate_projects, scope.self_projects, scope.people, scope.content,
         scope.read_policy, assigns.filter.time_range}

      WorkforceSnapshots.checkout(key, refresh?)
    else
      {:miss, nil}
    end
  end

  defp deliver(socket, results) do
    socket
    |> assign(loading?: false, loaded?: true)
    |> assign(results)
    |> assign_lead_unit()
    |> assign_colors()
    |> assign_admitted()
  end

  # Dollars lead until fewer than half of the requests in scope are priced
  # (`lead_unit/2`); read once here, never in `render/1`.
  defp assign_lead_unit(%{assigns: %{level: %{total: total}}} = socket),
    do: assign(socket, :lead_unit, lead_unit(total.requests, unpriced: total.unpriced))

  # Colour is assigned once per view, where the rows are read: the largest
  # people (the Spend by person panel and the map's person split) and models
  # (a person's Spend by model) each keep one hue everywhere they are drawn.
  defp assign_colors(%{assigns: assigns} = socket) do
    person_colors = SpendMapComponents.colors(assigns.spend_map, :person)

    map_colors =
      if assigns.map_split == :person,
        do: person_colors,
        else: SpendMapComponents.colors(assigns.spend_map, assigns.map_split)

    socket
    |> assign(:person_colors, person_colors)
    |> assign(:map_colors, map_colors)
    |> assign(:model_colors, Breakdown.colors(Enum.map(assigns.models, &{&1.model, &1.cost_usd})))
  end

  # The sessions and outputs this level links to, narrowed to those whose page
  # admits the reader (`AccessPolicy.admitted_details/2`). Read for the reader,
  # never stored with a shared snapshot.
  defp assign_admitted(%{assigns: assigns} = socket) do
    refs =
      for(id <- Map.keys(Map.get(assigns.spend_map, :sessions, %{})), do: {:session, id}) ++
        for(%{id: id} <- assigns.sessions.recent, id, do: {:session, id}) ++
        for %{id: id} <- assigns.products.recent, do: {:output, id}

    assign(
      socket,
      :admitted,
      IxwayWeb.AccessPolicy.admitted_details(assigns.current_scope, refs)
    )
  end

  # Every drill on the page: its window, its origin, and the reader it asks
  # each target page about (`IxwayWeb.Drill`'s `reader`).
  defp ctx(filter, reader, admitted),
    do: %{window: filter.time_range, via: :workforce, reader: reader, admitted: admitted}

  defp empty_results do
    %{
      level: %{scope: :org, units: [], principals: [], unattributed: nil, total: @empty_totals},
      rows: %{rows: [], folded: nil, suppressed: nil},
      trail: [],
      spend_map: SpendMap.empty(),
      models: [],
      activity: [],
      sessions: %{archetypes: [], recent: []},
      products: %{
        outputs: [],
        output_count: 0,
        repositories: [],
        work_products: [],
        work_product_count: 0,
        recent: [],
        producing_turns: 0,
        turn_cost_usd: nil,
        producing_requests: 0,
        producing_priced_requests: 0,
        producing_unpriced_requests: 0
      },
      waste: nil,
      adoption: nil,
      coverage: nil,
      identities: [],
      deltas: nil,
      debt: nil
    }
  end

  # One task, one pass, sequential, like the Insights page: these read the
  # same plane and share one mapping and one fold of the window's buckets.
  defp read_plane(filter, gate, grant) do
    mapping = Org.global_mapping()
    buckets = Org.window_buckets(filter)
    level = filter |> Org.spend(mapping: mapping, buckets: buckets) |> restrict(grant)
    # A grant of several roots reads as the org level cut down to them; the
    # adoption and previous-window reads below have no such cut, so they
    # stand aside rather than total the whole org.
    cut? = grant != nil and level.scope == :org
    opts = [limit: 26, recent: leaf?(level.scope)]
    sessions = Org.sessions(filter, opts)
    products = Org.products(filter, opts)
    waste = filter |> Org.waste() |> Map.take([:total_usd, :unpriced])

    %{
      level: level,
      rows: Gate.apply(gate, child_rows(level)),
      trail: level |> trail(mapping) |> in_grant(grant),
      spend_map: SpendMap.read(filter, level, gate, mapping: mapping),
      activity: Org.activity(filter),
      sessions: sessions,
      products: products,
      waste: waste,
      adoption: if(cut?, do: nil, else: Org.adoption(filter, mapping: mapping, buckets: buckets)),
      coverage: Org.coverage(filter),
      identities: identities(level),
      models:
        if(match?({:principal, _}, level.scope),
          do: Slice.read(filter, figures: [:models]).models,
          else: []
        ),
      # The same four figures over the previous window, and the scope's
      # inference debt.
      deltas:
        if(cut?,
          do: nil,
          else:
            Org.deltas(
              filter,
              %{
                spend: level.total.cost_usd,
                requests: level.total.requests,
                sessions: Enum.sum(Enum.map(sessions.archetypes, & &1.sessions)),
                outputs: products.output_count,
                waste: waste.total_usd,
                saved: level.total.saving_usd,
                unpriced: level.total.unpriced
              },
              mapping: mapping
            )
            |> tile_deltas()
        ),
      debt: filter |> Org.debt() |> Map.take([:available?, :recommendations]),
      read_at: DateTime.utc_now()
    }
  end

  # The comparison window moves on each read. Only its figures feed the tiles.
  defp tile_deltas(nil), do: nil
  defp tile_deltas(deltas), do: Map.delete(deltas, :previous)

  defp restrict(level, nil), do: level
  defp restrict(level, grant), do: Org.restrict_level(level, grant)

  # A unit-scoped reader's breadcrumb starts at their grant: the units above
  # it are not theirs to name.
  defp in_grant(trail, nil), do: trail

  defp in_grant(trail, grant) do
    Enum.filter(trail, fn
      %{target: {:org_unit, id}} -> id in grant
      _person -> true
    end)
  end

  # The rows the children table draws, in the gate's vocabulary: a unit
  # row carries its active member count, a principal row its person.
  defp child_rows(level) do
    units =
      Enum.map(level.units, fn node ->
        %{
          grain: :unit,
          id: node.unit.id,
          label: node.unit.name,
          kind: node.unit.kind,
          members: node.active,
          totals: node.totals
        }
      end)

    people =
      Enum.map(level.principals, fn row ->
        %{
          grain: :principal,
          id: row.principal.id,
          label: row.principal.display_name,
          kind: row.principal.kind,
          unit: row.unit && row.unit.name,
          totals: row.totals
        }
      end)

    units ++ people
  end

  # The breadcrumb: the org, the unit's ancestors by path, the unit, the
  # person. Each step is a level of this page.
  defp trail(level, mapping) do
    case level.scope do
      :org ->
        []

      :unattributed ->
        [
          %{
            label: IxwayWeb.Terms.missing(:person),
            target: {:principal, Org.unattributed_value()}
          }
        ]

      {:missing, _grain, _id} ->
        []

      {:unit, unit} ->
        unit_trail(unit, mapping)

      {:principal, principal} ->
        unit = Org.unit_at(mapping, principal.id, DateTime.utc_now())

        if(unit, do: unit_trail(unit, mapping), else: []) ++
          [%{label: principal.display_name, target: {:principal, principal.id}}]
    end
  end

  defp unit_trail(unit, mapping) do
    mapping.units
    |> Map.values()
    |> Enum.filter(
      &(&1.project_id == unit.project_id and String.starts_with?(unit.path, &1.path <> "/"))
    )
    |> Enum.sort_by(& &1.path)
    |> Kernel.++([unit])
    |> Enum.map(&%{label: &1.name, target: {:org_unit, &1.id}})
  end

  defp identities(%{scope: {:principal, _principal}, principals: rows}),
    do: rows |> Enum.flat_map(& &1.identities) |> Enum.uniq() |> Enum.sort()

  defp identities(%{scope: :unattributed, unattributed: %{identities: ids}}), do: ids
  defp identities(_level), do: []

  ## Rendering

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:workforce}
      filter={@filter}
    >
      <div class="flex flex-wrap items-center justify-between gap-3">
        <.page_heading
          title="People"
          scope={scope_line(@filter, @read_at, @level)}
          ask={ask_context(@filter, @level.scope)}
          current_scope={@current_scope}
          views={@saved_views}
        >
          <:info label="About people">
            Who spent it and what for — org, unit, person or agent, each conserving to the ledger.
          </:info>
        </.page_heading>

        <div class="flex items-center gap-2">
          <span :if={@loading?} id="workforce-loading" class="loading loading-dots loading-xs"></span>
          <button
            id="workforce-refresh"
            aria-label="Refresh workforce"
            phx-click="refresh"
            class="btn btn-sm btn-ghost"
          >
            <.icon name="hero-arrow-path" class="size-4" />
          </button>
        </div>
      </div>

      <.filter_bar
        primary={[:principal, :org_unit, :work_repository]}
        id="workforce-filters"
        dims={@dims}
        filter={@filter}
        opts={@filter_opts}
        options={@options}
        presets={Filters.presets_with(@presets, @filter)}
      />

      <.scope_banner
        filter={@filter}
        opts={@filter_opts}
        via={@via}
        clear={~p"/workforce"}
        options={@options}
      />

      <p :if={@refusal} id="workforce-person-refused" class="text-sm text-warning">
        <.icon name="hero-eye-slash" class="size-4" />
        {refusal_text(@refusal)} — showing the organization instead.
      </p>

      <div
        :if={@extraction_off?}
        id="workforce-extraction-off"
        class="alert alert-warning alert-soft text-sm"
      >
        <.icon name="hero-tag" class="size-4" />
        <span>
          Live labeling is disabled. Existing stored labels remain available;
          new activity will not be labeled until labeling is enabled.
        </span>
      </div>

      <%!--
        The reason is in the server log already (the task's crash report);
        an inspected Elixir term tells the reader nothing they can act on.
      --%>
      <div :if={@failed} id="workforce-failed" class="alert alert-error text-sm">
        <.icon name="hero-exclamation-triangle" class="size-4" />
        <span>
          This page could not be read. Refresh to try again; if it keeps failing, the server log
          has the details.
        </span>
      </div>

      <.breadcrumb
        :if={@trail != []}
        trail={@trail}
        ctx={ctx(@filter, @reader, @admitted)}
      />

      <div :if={match?({:missing, _, _}, @level.scope)} id="workforce-missing" class="text-sm">
        <.empty_state
          reason={:none}
          title="Not in the tree"
        >
          It may have been retired or belong to another project.
        </.empty_state>
      </div>

      <div
        :if={not @loaded? and !@failed}
        id="workforce-skeleton"
        class="space-y-2"
        role="status"
      >
        <span class="sr-only">Loading people…</span>
        <span class="ix-skel is-label"></span>
        <span class="ix-skel"></span>
        <span class="ix-skel"></span>
      </div>

      <div :if={@loaded? and not match?({:missing, _, _}, @level.scope)} class="space-y-4">
        <.stat_row
          level={@level}
          session_count={Enum.sum_by(@sessions.archetypes, & &1.sessions)}
          waste={@waste}
          scope_filter={scope_filter(@filter)}
          ctx={ctx(@filter, @reader, @admitted)}
          deltas={@deltas}
          lead_unit={@lead_unit}
        />

        <.person_overview
          :if={leaf?(@level.scope)}
          models={@models}
          sessions={@sessions}
          products={@products}
          gate={@gate}
          filter={@filter}
          colors={@model_colors}
          activity={@activity}
          debt={@debt}
          scope_filter={scope_filter(@filter)}
          ctx={ctx(@filter, @reader, @admitted)}
        />

        <.coverage_line coverage={@coverage} />

        <.panel
          :if={not leaf?(@level.scope)}
          id="workforce-map-panel"
          viz="workforce-map-viz"
          title="Spend by work"
          subtitle="By part, work and session"
        >
          <:info label="About this map">
            The spend of this level as nested blocks: its units and people, what their work was,
            and the sessions that did it, each sized by its spend. A session is hatched when it
            shipped nothing — no commit, pull request, merge or deployment. A pull request has no
            cost of its own, so the spend of the session that opened it is shown as its estimated
            cost.
          </:info>
          <.spend_map
            map={@spend_map}
            split={@map_split}
            zoom={@map_zoom}
            gate={@gate}
            ctx={ctx(@filter, @reader, @admitted)}
            page={@paging["map-sessions"]}
            filter={@filter}
            colors={@map_colors}
          />
          <.summaries
            activity={@activity}
            residual={Insights.residual_labels()}
            sessions={@sessions}
            products={@products}
            debt={@debt}
            scope_filter={scope_filter(@filter)}
            ctx={ctx(@filter, @reader, @admitted)}
          />
        </.panel>

        <.children_panel
          :if={not leaf?(@level.scope)}
          level={@level}
          rows={@rows}
          colors={@person_colors}
          ctx={ctx(@filter, @reader, @admitted)}
          filter={@filter}
        />

        <.person_panel
          :if={leaf?(@level.scope)}
          level={@level}
          products={@products}
          person_pages={@person_pages}
          identities={@identities}
          sessions={@sessions}
          filter={@filter}
          gate={@gate}
          can_change_narratives={@can_change_narratives}
          ctx={ctx(@filter, @reader, @admitted)}
        />

        <.adoption_panel
          :if={@adoption}
          adoption={@adoption}
          gate={@gate}
          ctx={ctx(@filter, @reader, @admitted)}
        />
        <.person_identity
          :if={leaf?(@level.scope)}
          level={@level}
          identities={@identities}
          ctx={ctx(@filter, @reader, @admitted)}
        />
      </div>
    </Layouts.app>
    """
  end

  defp leaf?(scope), do: match?({:principal, _}, scope) or scope == :unattributed

  defp scope_line(filter, nil, _level), do: ScopeLine.read(filter, nil, nil)

  defp scope_line(filter, read_at, level),
    do: ScopeLine.read(filter, {level.total.requests, "request"}, read_at)

  defp ask_context(filter, scope),
    do: %{page: "People", window: Filters.window_short(filter), level: level_name(scope)}

  defp level_name({:unit, _unit}), do: "unit"
  defp level_name({:principal, _principal}), do: "person"
  defp level_name(scope) when scope in [:org, :unattributed], do: Atom.to_string(scope)
  defp level_name(_scope), do: "org"

  # The page's own narrowing — the node it shows — without the window,
  # which `Drill` merges from the context for the targets that read one.
  defp scope_filter(%Filter{} = filter) do
    filter
    |> Filter.clauses()
    |> Enum.filter(fn {field, _op, _value} -> field in [:org_unit, :principal] end)
    |> Enum.reduce(Filter.new(:requests), &Filter.put(&2, &1))
  end

  defp refusal_text(:individual_level_off),
    do: "Person pages are off (insights.individual_level)"

  defp refusal_text({:floor, floor}),
    do: "A person is a group of one, under the floor of #{floor} (insights.min_group_size)"

  attr :trail, :list, required: true
  attr :ctx, :map, required: true

  defp breadcrumb(assigns) do
    ~H"""
    <nav id="workforce-trail" aria-label="Level" class="breadcrumbs text-sm">
      <ul>
        <li>
          <.link
            id="workforce-trail-org"
            navigate={Drill.to({:workforce, Filter.new(:requests)}, @ctx)}
          >
            Organization
          </.link>
        </li>
        <li :for={{step, i} <- Enum.with_index(@trail)}>
          <.link id={"workforce-trail-#{i}"} navigate={Drill.to(step.target, @ctx)}>
            {step.label}
          </.link>
        </li>
      </ul>
    </nav>
    """
  end

  @impl true
  def handle_event(event, params, socket) do
    IxwayWeb.AccessPolicy.event(__MODULE__, event, params, socket, fn params, socket ->
      authorized_handle_event(event, params, socket)
    end)
  end
end
