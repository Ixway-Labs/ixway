defmodule IxwayWeb.SpendLive do
  @moduledoc """
  What has been spent, and what could not be priced.

  Spend by model and backend is the first question. The CFO question is
  narrower — *whose* spend, against *whose* budget — and the key and user
  slices plus the burn-down answer it. The auditable savings
  statement is `/savings`; reconciliation against a provider invoice is
  `/spend/reconcile` (`IxwayWeb.ReconcileLive`), a tab beside this page and
  Prompt cache.

  Each of the three slice tables exports as CSV (`IxwayWeb.SpendExportController`,
  rows from `IxwayWeb.SpendTables`, the same function this page draws with)
  and opens in Explore as the same question over the same window, with the
  unpriced count the planner adds beside every summed cost.

  The unpriced count is shown next to every total on purpose. A spend figure
  that silently omits the rows it could not price is the unknown-as-zero failure in
  aggregate, and harder to catch than the per-row version because nothing
  looks missing.

  ## Why every table on this page is folded, not queried

  This module renders and nothing else. Like `IxwayWeb.OverviewLive`, it reads
  `Ixway.Observe.Overview` — one process per node that folds the ingest tail
  into every window the dashboard offers, coalesces its broadcasts, and
  reconciles against Postgres on a timer. See that module for why the work
  lives there.

  The key and user tables could have been a per-viewer query against
  `Ixway.Observe.Spend`, which is where they come from at reconcile. They are
  not, for a reason beyond cost: the headline total above them is folded live,
  and a queried table drifts behind it between reads. A page whose slices
  visibly fail to sum to their own total has disproved its own conservation
  claim in front of the reader, whatever the audit says.

  Two sections are deliberate exceptions, refreshed on a throttle off the
  fold rather than per event. The burn-down reads declared budgets and
  durable spend rollups, not the ledger. The composition-spend section does
  read the ledger — attribution rows are derivation output and cannot ride
  the ingest tail — and its queries identify themselves via telemetry
  options so the fold-not-query guard in `SpendLiveTest` still catches any
  *unmarked* ledger aggregate.

  ## Two lanes (ADR-0064)

  The page's scope is its URL, read by `IxwayWeb.Filters`: a window plus
  key, model, backend, class, user, person and unit. Unfiltered — nothing
  but a window the fold maintains — is the fold lane above, live and
  instant. Any clause set, an absolute range, or a window nobody folds
  puts the page on the query lane: `Ixway.Observe.Slice` reads the same
  figures from the spend and ledger rollups where they can answer and the
  raw ledger where they cannot, on the same throttle as the queried
  sections, and the heading trades its pulse for the read form of the scope
  line (`7d · filtered · 1,234 requests · read 14:03 UTC`). The purpose and composition sections take the same filter
  on both lanes; the burn-down is a budget valve and stays whole.

  No default chip hides ixway's own traffic here, unlike `/sessions`: the
  fold has no class partition, so a default `not[class]=` would put every
  reader on the query lane by default. The class chips are in the bar.

  Spend windows at `:day`, `:week` and `:month`. The aggregator maintains
  `:month` for exactly this page, which is what keeps the longest window on
  the dashboard off a per-viewer aggregate over a month of ledger.
  """

  use IxwayWeb, :live_view

  import IxwayWeb.ExploreLink, only: [explore_link: 1]
  import IxwayWeb.FilterComponents
  import IxwayWeb.OverviewShared

  import IxwayWeb.SpendLive.Links
  import IxwayWeb.SpendLive.Panels

  alias Ixway.Observe.{Composition, Overview, Slice, Spend}
  alias Ixway.Observe.Extract.Insights
  alias Ixway.Observe.Extract.WorkContext.Scope, as: WorkContextScope
  alias Ixway.Org
  alias Ixway.Org.SpendShare
  alias Ixway.Query.Filter

  alias IxwayWeb.{AccessPolicy, Breakdown, Charts, Drill, ExploreLink, Filters}

  alias IxwayWeb.{Configure, PeriodDelta, ScopeLine, Terms, TimeText}
  alias IxwayWeb.{PricingNote, SpendTables}
  alias IxwayWeb.SessionLive.Index, as: SessionsIndex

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

  # Spend admits aggregate readers (finance), and ADR-0214 keeps people from
  # them unless `people_read` is granted, so the person dimensions and the By
  # person panel are offered only to people readers; the repository breakdown
  # and dimension are content, offered only to `content_read` readers.

  # Budgets move only when requests settle, and a settled request always
  # produces a fold — so the burn-down refreshes off the fold rather than off a
  # timer, throttled to this many seconds. Idle deployments cost nothing.
  @burndown_throttle_s 15

  # The figures this page draws: everything but the histogram.
  @figures [:summary, :models, :keys, :identities]

  # The Spend tile's previous period and the spend-over-time bins are
  # re-read at most this often off the fold (and on Refresh or a new
  # address): both are queries, and a comparison or a past bin a minute
  # old still reads true. Their ledger reads tag themselves for the
  # fold-not-query guard in `SpendLiveTest`.
  @history_ttl_s 60
  @history_telemetry [telemetry_options: [spend_history: true]]

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Spend")
     |> assign(:reader, AccessPolicy.link_admission(socket.assigns.current_scope))
     |> assign_people()
     |> assign(:filter_opts, @filter_opts)
     |> assign(:presets, Filters.money_presets())
     |> assign(:paging, %{"people" => Pagination.new()})
     |> assign(:sorts, %{"people" => {:cost_usd, :desc}})
     |> assign(:lane, :fold)
     |> assign(:window, nil)
     |> assign(:read_at, nil)
     |> assign(:lanes, %{})
     |> assign(:counts, %{})
     |> assign(:updated_at, nil)
     |> assign(:baseline_declared?, baseline_declared?())
     |> assign(:previous, nil)
     |> assign(:spend_delta, nil)
     |> assign(:trend, nil)
     |> assign(:trend_state, :pending)
     |> assign(:history_key, nil)
     |> assign(:history_at, nil)
     |> assign(:history_loading?, false)
     |> load_people()
     |> load_burndown()}
  end

  @doc """
  The page's allowlist and codec options, for the CSV export that reads
  the same URL (`IxwayWeb.SpendExportController`) and the tab strip, which
  carries into this page only what it reads (`IxwayWeb.Layouts.page_tabs/1`).
  """
  @spec filter_spec() :: {Filters.dims(), Filters.opts()}
  def filter_spec, do: {@dims, @filter_opts}

  # People dimensions (`:user`, `:principal`) need `people_read` and the
  # repository dimension needs `content_read`: see `Filters.reader_dims/3`.
  defp assign_people(socket), do: Filters.assign_reader_dims(socket, @dims, :requests)

  # The columns the By person table sorts by; matched by name, never converted.
  @people_sort_fields [:label, :unit, :requests, :cost_usd]

  @impl true
  def handle_params(params, _uri, socket) do
    # Re-read on every address, so a withdrawn people grant closes the
    # person dimensions at the next filter change rather than at remount.
    socket = assign_people(socket)
    filter = Filters.parse(params, socket.assigns.dims, @filter_opts)

    socket =
      socket
      |> assign(:filter, filter)
      |> assign(:via, Filters.via(params))
      |> assign(previous: nil, trend: nil, trend_state: :pending)
      |> assign(:history_key, System.unique_integer([:positive]))
      |> enter_lane(lane(filter))
      |> load_composition()
      |> load_purpose()
      |> load_history()

    {:noreply, socket}
  end

  # The fold lane: subscribe to the window and paint its snapshot — no
  # ledger query. The query lane: subscribe to the day window for the
  # settle signal, read the slice now, and start the stamp's clock.
  defp enter_lane(socket, {:fold, window}) do
    socket
    |> assign(:lane, :fold)
    |> assign(:window, window)
    |> assign(:read_at, nil)
    |> assign(:updated_at, DateTime.utc_now())
    |> assign(:counts, %{})
    |> subscribe_window(window)
    |> apply_snapshot(Overview.snapshot(window))
    |> assign_figure_rows()
  end

  defp enter_lane(socket, :query) do
    socket
    |> assign(:lane, :query)
    |> assign(:window, nil)
    |> subscribe_window(:day)
    |> read_slice(@figures)
    |> assign_figure_rows()
  end

  defp authorized_handle_event(event, params, socket) when event in ~w(paginate page_size) do
    {:noreply, update(socket, :paging, &Pagination.apply_event(&1, params))}
  end

  defp authorized_handle_event("sort", %{"table" => "people", "field" => field}, socket) do
    case Enum.find(@people_sort_fields, &(Atom.to_string(&1) == field)) do
      nil ->
        {:noreply, socket}

      field ->
        natural = if field in [:label, :unit], do: :asc, else: :desc
        sort = next_sort(socket.assigns.sorts["people"], field, natural)

        {:noreply,
         socket
         |> update(:sorts, &Map.put(&1, "people", sort))
         |> update(:paging, &Map.put(&1, "people", Pagination.new()))}
    end
  end

  defp authorized_handle_event("filter", params, socket) do
    {:noreply,
     push_patch(socket,
       to: ~p"/spend?#{Filters.to_params(params, socket.assigns.dims, @filter_opts)}"
     )}
  end

  defp authorized_handle_event("clear", _params, socket),
    do: {:noreply, push_patch(socket, to: ~p"/spend")}

  defp authorized_handle_event("refresh", _params, socket),
    do: {:noreply, socket |> refresh_queried() |> load_history()}

  @impl true
  def handle_info({:overview, window, snapshot}, socket) do
    {:noreply,
     socket
     |> handle_overview(window, snapshot)
     |> assign_figure_rows()
     |> stamp_fold()
     |> maybe_refresh_queried()}
  end

  # The fold lane's "updated" time is the last fold it painted; the query
  # lane has `read_at` instead.
  defp stamp_fold(%{assigns: %{lane: :fold}} = socket),
    do: assign(socket, :updated_at, DateTime.utc_now())

  defp stamp_fold(socket), do: socket

  # The queried sections share the fold-driven throttle: budgets,
  # attributions and — on the query lane — the headline figures all move
  # only when requests settle, and a settled request always produces a fold.
  defp maybe_refresh_queried(socket) do
    stale? =
      DateTime.diff(DateTime.utc_now(), socket.assigns.burndown_at, :second) >=
        @burndown_throttle_s

    if stale?, do: refresh_queried(socket), else: socket
  end

  defp refresh_queried(socket) do
    socket
    |> then(&if(&1.assigns.lane == :query, do: read_slice(&1, @figures), else: &1))
    |> load_people()
    |> assign_figure_rows()
    |> load_burndown()
    |> load_composition()
    |> load_purpose()
    |> refresh_history()
  end

  # The Spend tile's previous period and the spend-over-time bins, read
  # after the page is connected and outside the LiveView process, so the
  # fold lane's mount still costs no ledger query. The previous period is
  # the window of the same length before this one (`Slice.previous_summary/2`,
  # the Overview's comparison) — or, for a whole calendar month, the
  # calendar month before it, so a month reads month over month.
  defp load_history(socket) do
    if connected?(socket) and not socket.assigns.history_loading? do
      filter = socket.assigns.filter
      key = socket.assigns.history_key

      socket
      |> assign(:history_at, DateTime.utc_now())
      |> assign(:history_loading?, true)
      |> start_async(:history, fn ->
        {key, previous_summary(filter), SpendShare.totals(filter, @history_telemetry)}
      end)
    else
      socket
    end
  end

  defp refresh_history(%{assigns: %{history_at: %DateTime{} = at}} = socket) do
    if DateTime.diff(DateTime.utc_now(), at) >= @history_ttl_s,
      do: load_history(socket),
      else: socket
  end

  defp refresh_history(socket), do: socket

  defp previous_summary(filter) do
    case Filters.calendar_month(filter.time_range, DateTime.utc_now()) do
      {first, _last} ->
        before = first |> Date.add(-1) |> Date.beginning_of_month()

        range = %{
          window: nil,
          from: DateTime.new!(before, ~T[00:00:00]),
          to: DateTime.new!(first, ~T[00:00:00])
        }

        Slice.read(%{filter | time_range: range}, [figures: [:summary]] ++ @history_telemetry).summary

      nil ->
        Slice.previous_summary(filter, @history_telemetry)
    end
  end

  @impl true
  def handle_async(:history, {:ok, {key, previous, trend}}, socket) do
    socket = assign(socket, :history_loading?, false)

    if key == socket.assigns.history_key do
      {:noreply,
       socket
       |> assign(:previous, previous)
       |> assign(:spend_delta, spend_delta(socket.assigns.summary, previous))
       |> assign(:trend, trend_view(trend))
       |> assign(:trend_state, :ready)}
    else
      # Read for an address the page has left: read the current one.
      {:noreply, load_history(socket)}
    end
  end

  # A failed read is no comparison and no chart: the tile reads as a bare
  # figure and the panel says the trend could not be read.
  def handle_async(:history, {:exit, _reason}, socket) do
    {:noreply,
     assign(socket,
       history_loading?: false,
       previous: nil,
       spend_delta: nil,
       trend: nil,
       trend_state: :failed
     )}
  end

  # The Spend tile's change against the previous period, the Overview's
  # rule: money compares only when both periods are wholly priced, so a
  # partial or wholly unpriced total — on either side — draws no delta, and
  # an unbounded window (no previous) draws none either.
  defp spend_delta(_summary, nil), do: nil

  defp spend_delta(summary, previous) do
    if Map.get(summary, :unpriced) == 0 and Map.get(previous, :unpriced) == 0,
      do: summary.cost_usd |> Org.delta(previous.cost_usd) |> PeriodDelta.tile(:down)
  end

  # What the spend-over-time panel draws, built once per read: one stacked
  # series (a bin with nothing priced draws no bar), the bins for its table,
  # and whether there is anything to chart at all.
  defp trend_view(%{axis: axis, buckets: buckets, grain: grain, step_days: step_days}) do
    %{
      x: Enum.map(axis, &DateTime.to_iso8601/1),
      series: [
        %{
          key: Terms.measure(:spend),
          points: Enum.map(buckets, &{DateTime.to_iso8601(&1.at), &1.cost_usd})
        }
      ],
      buckets: buckets,
      grain: grain,
      step_days: step_days,
      requests?: Enum.any?(buckets, &(&1.requests > 0)),
      priced?: Enum.any?(buckets, &(&1.requests > &1.unpriced))
    }
  end

  # The roster, not the ledger: identities and memberships are a few hundred
  # rows at most and the fold-not-query guard in `SpendLiveTest` counts
  # `gateway_requests` reads only. Loaded once per throttle tick so a claim
  # made in Settings shows up here without a per-render query.
  defp load_people(socket), do: assign(socket, :org_mapping, Org.global_mapping())

  # What the panels draw from the figures, built where the figures are read
  # and never in `render/1`: each breakdown's rows, the colours its parts wear
  # (assigned once, so a part keeps its hue between the Cost and Tokens
  # views), the key drill, and which measure leads the KPI row.
  defp assign_figure_rows(socket) do
    %{summary: summary, models: models, keys: keys, filter: filter, reader: reader} =
      socket.assigns

    people =
      if socket.assigns.people?,
        do: SpendTables.people_rows(socket.assigns.identities, socket.assigns.org_mapping),
        else: []

    person_rows = people_breakdown_rows(people, filter, reader)
    lead = lead_unit(summary.requests, unpriced: summary.unpriced)

    socket
    |> assign(:lead, lead)
    |> assign(:spend_delta, spend_delta(summary, socket.assigns.previous))
    |> assign(:spend_label, spend_label(lead))
    |> assign(:spend_hint, spend_hint(lead, summary))
    |> assign(:model_rows, model_breakdown_rows(models, filter, reader))
    |> assign(:model_colors, Breakdown.colors(Enum.map(models, &{model_key(&1), &1.cost_usd})))
    |> assign(:key_drill, key_drill(filter, reader))
    |> assign(:key_rows, key_breakdown_rows(keys, filter, reader))
    |> assign(:key_colors, Breakdown.colors(Enum.map(keys, &{key_key(&1), &1.cost_usd})))
    |> assign(:people_rows, people)
    |> assign(:person_rows, person_rows)
    |> assign(:person_colors, Breakdown.colors(Enum.map(person_rows, &{&1.key, &1.value})))
  end

  # The Spend tile leads while at least half the requests in scope are
  # priced; below that the token tile leads and Spend is a subtotal that
  # states its coverage (`lead_unit/2`).
  defp spend_label(:spend), do: Terms.measure(:spend)
  defp spend_label(:tokens), do: Terms.measure(:spend) <> " subtotal"

  defp spend_hint(:spend, _summary), do: nil

  defp spend_hint(:tokens, %{requests: requests, unpriced: unpriced})
       when is_integer(requests) and is_integer(unpriced) and unpriced < requests,
       do: "#{percent_of(requests - unpriced, requests)} of requests priced"

  defp spend_hint(:tokens, summary), do: unpriced_hint(summary)

  defp load_burndown(socket) do
    socket
    |> assign(:burndown, Spend.burndown(DateTime.utc_now(), socket.assigns.org_mapping))
    |> assign(:burndown_at, DateTime.utc_now())
  end

  # Nothing in scope yet: the shape the connected render replaces, so the
  # disconnected pass has something to not draw.
  @no_composition %{
    total_usd: nil,
    priced_tokens: 0,
    unpriced_tokens: 0,
    unpriced_requests: 0,
    buckets: []
  }

  # Queried rather than folded, same reasoning as the burn-down: attribution
  # rows are derivation output, so they do not exist at settlement and cannot
  # ride the ingest tail.
  #
  # Connected renders only. This is the page's most expensive read by a wide
  # margin — a grouped scan over every live attribution in the window, joined
  # to content blocks and the tool-call names, plus the price provenance of
  # every request behind it — and the disconnected mount's HTML is discarded
  # one round trip later. What remains, and is worth watching as traffic
  # grows: the read is bounded by nothing but the window, and folds per
  # request in the LiveView process. The throttle keeps it from compounding;
  # it does not make it cheap. Pushing the money into SQL would, at the cost
  # of moving `Decimal` arithmetic onto Postgres `numeric` — a change to
  # billing numbers, so it belongs in its own commit with its own evidence.
  defp load_composition(socket) do
    spend =
      if connected?(socket),
        do: Composition.spend(filter: socket.assigns.filter),
        else: @no_composition

    socket
    |> assign(:composition_spend, spend)
    |> assign(:composition_spend_at, DateTime.utc_now())
  end

  # What the spend was *for*, beside what it was made of. Deterministic — it
  # reads the turn labels the extraction tier already wrote, and no labeler
  # runs to render this page (ADR-0030's L2, ADR-0034's org rollup). Scoped
  # by the page's filter on both lanes, so the purpose rows partition the
  # same spend the headline states.
  defp load_purpose(socket) do
    filter = socket.assigns.filter

    purpose = Insights.purpose_spend(filter: filter, group: :activity_domain)
    rows = purpose_rows(purpose, filter, socket.assigns.reader)

    socket
    |> assign(:purpose_rows, rows)
    |> assign(:purpose_colors, Breakdown.colors(Enum.map(rows, &{&1.key, &1.value})))
    |> assign(:product_kind_spend, Insights.product_kind_spend(filter: filter))
    |> load_work_context()
  end

  defp load_work_context(socket) do
    rows =
      if connected?(socket) and socket.assigns.content?,
        do:
          WorkContextScope.breakdown(
            socket.assigns.filter,
            :work_repository
          ),
        else: []

    filter = socket.assigns.filter
    breakdown = repository_rows(rows, filter)

    socket
    |> assign(:work_context_spend, rows)
    |> assign(:repository_rows, breakdown)
    |> assign(:repository_colors, Breakdown.colors(Enum.map(breakdown, &{&1.key, &1.value})))
  end

  # The ledger narrowed to what this page shows, and to whatever the tile
  # or row counted (ADR-0064): the row's leaves replace the page's clause
  # on the same field.
  # The sessions list over what `/sessions` can read of this filter
  # (`Filters.carry/3`), opened most expensive first.
  defp sessions_by_cost_href(filter, reader) do
    filter
    |> Filters.carry(SessionsIndex.filter_spec(), @filter_opts)
    |> then(&Drill.to({:sessions, &1}, %{via: :spend, sort: {:cost_usd, :desc}, reader: reader}))
  end

  defp requests_href(leaves, filter, reader) do
    narrowed =
      Enum.reduce(leaves, filter, fn {field, _op, _value} = leaf, acc ->
        acc |> Filter.drop(field) |> Filter.put(leaf)
      end)

    Drill.to({:requests, narrowed}, %{via: :spend, reader: reader})
  end

  # A key slice is named by the key's name — the `key` dimension — and the
  # slice for requests that carried none by the absence of one.
  # Built here, not in `render/1`, where a capture closes over every assign.
  defp key_drill(filter, reader), do: &key_href(&1, filter, reader)

  defp key_href(%{value: nil}, filter, reader),
    do: requests_href([{:key, :exists, false}], filter, reader)

  defp key_href(%{label: name}, filter, reader),
    do: requests_href([{:key, :eq, name}], filter, reader)

  @people_chart_rows 10

  # The ten biggest people (the owner's order is by spend) and the
  # unattributed remainder, labelled with their unit only where one person
  # appears under several. What they leave of the total is the panel's
  # "other". Each part is keyed by person and unit, the key its colour has.
  defp people_breakdown_rows(people, filter, reader) do
    {unattributed, attributed} = Enum.split_with(people, &is_nil(&1.value))
    repeated = for {value, [_, _ | _]} <- Enum.group_by(attributed, & &1.value), do: value

    for row <- Enum.take(attributed, @people_chart_rows) ++ unattributed do
      label =
        if row.value in repeated and row.unit, do: "#{row.label} · #{row.unit}", else: row.label

      %{
        key: {row.value, row.unit},
        label: label,
        value: row.cost_usd,
        tokens: Charts.input_output_total(row[:total_input_tokens], row.output_tokens),
        unpriced: is_nil(row.cost_usd),
        drill: person_href(row, filter, reader)
      }
    end
  end

  # One part per key slice, in dollars and in tokens.
  defp key_breakdown_rows(keys, filter, reader) do
    for slice <- keys do
      %{
        key: key_key(slice),
        label: slice.label,
        value: slice.cost_usd,
        tokens: Charts.input_output_total(slice[:total_input_tokens], slice.output_tokens),
        unpriced: is_nil(slice.cost_usd),
        drill: key_href(slice, filter, reader)
      }
    end
  end

  defp key_key(%{value: nil}), do: :unkeyed
  defp key_key(%{value: value}), do: value

  defp model_key(row), do: {row.model, row.backend_id}

  # One part per repository; the unknown bucket is a part like any other.
  # A repository narrows this page to its requests, in place.
  defp repository_rows(rows, filter) do
    for row <- rows do
      %{
        key: row.value,
        label: row.value || Terms.missing(:repository),
        value: row.cost_usd,
        requests: row.requests,
        unpriced: is_nil(row.cost_usd),
        unpriced_count: row.unpriced,
        drill: work_context_href(filter, :work_repository, row.value)
      }
    end
  end

  # One part per purpose: the activity, and the domain it was in.
  defp purpose_rows(purposes, filter, reader) do
    for row <- purposes do
      %{
        key: {row.activity, row.domain},
        label: purpose_text(row),
        value: row.cost_usd,
        requests: row.requests,
        unpriced: is_nil(row.cost_usd),
        unpriced_count: row.unpriced,
        drill: purpose_href(row, filter, reader)
      }
    end
  end

  defp purpose_text(%{activity: activity, domain: nil}), do: Terms.label(:activity, activity)

  defp purpose_text(%{activity: activity, domain: domain}),
    do: Terms.label(:activity, activity) <> " · " <> Terms.label(:domain, domain)

  # A purpose row names an activity and a domain; the two residual rows
  # (overhead, unplaced) name why a request could not be placed, and are
  # not a slice of turns. A reader `/turns` refuses gets no link
  # (`IxwayWeb.Drill`'s `reader`).
  defp purpose_href(%{domain: nil}, _filter, _reader), do: nil

  defp purpose_href(%{activity: activity, domain: domain}, filter, reader) do
    Drill.to(
      {:turns,
       filter
       |> turns_scope()
       |> Filter.put({:activity, :eq, activity})
       |> Filter.put({:domain, :eq, domain})},
      %{via: :spend, reader: reader}
    )
  end

  defp kind_href(%{kind: kind}, filter, reader),
    do:
      Drill.to(
        {:turns, filter |> turns_scope() |> Filter.put({:kind, :eq, kind})},
        %{via: :spend, reader: reader}
      )

  # The page's scope carried onto `/turns`: its window and the clauses the
  # turns index can apply; a class clause has no turn-side field and would
  # land as an ignored chip, so it stays behind.
  defp turns_scope(filter) do
    %Filter{Filter.drop(filter, :request_class) | entity: :turns}
  end

  # One part per (model, backend), in dollars and in tokens: Input plus
  # output, nil when Input is unknown. A row with no price at all is
  # unpriced, not $0.
  defp model_breakdown_rows(models, filter, reader) do
    for row <- models do
      %{
        key: model_key(row),
        label: model_label(row),
        value: row.cost_usd,
        tokens: Charts.input_output_total(row[:total_input_tokens], row.output_tokens),
        unpriced: is_nil(row.cost_usd),
        drill: row.model && composition_href(row, filter, reader)
      }
    end
  end

  defp model_label(%{model: nil}), do: Terms.missing(:model)
  defp model_label(%{model: model, backend_id: nil}), do: model
  defp model_label(%{model: model, backend_id: backend}), do: "#{model} · #{backend}"

  defp ask_context(filter), do: %{page: "Spend", window: Filters.window_short(filter)}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:spend}
      filter={@filter}
    >
      <div class="flex flex-wrap items-center justify-between gap-3">
        <%!--
          On the fold lane the pulse says the totals are live rather than
          leaving it to be inferred from a figure that happens to move, and
          the count beside it is what has been folded in since the last
          reconcile — the honest answer to "how much of this spend has not
          been checked against Postgres yet". On the query lane there is no
          pulse: a filtered figure is a query, and the stamp says how old.
        --%>
        <.page_heading
          :if={@lane == :fold}
          title="Spend"
          live
          id="spend-live"
          scope={ScopeLine.live({@summary.requests, "request"}, @updated_at)}
          ask={ask_context(@filter)}
          current_scope={@current_scope}
          views={@saved_views}
        >
          <:aside>
            <span
              :if={@live_rows > 0}
              id="spend-live-rows"
              class="badge badge-ghost badge-sm tabular-nums"
            >
              {delimit(@live_rows)} new
            </span>
          </:aside>
          <:info label="About spend">
            Computed by this deployment's own cost engine. A request it could not price is counted
            beside every total, never costed as zero.
          </:info>
        </.page_heading>

        <.page_heading
          :if={@lane == :query}
          title="Spend"
          scope={ScopeLine.read(@filter, {@summary.requests, "request"}, @read_at, filtered: true)}
          ask={ask_context(@filter)}
          current_scope={@current_scope}
          views={@saved_views}
        >
          <:aside>
            <span
              id="spend-filtered"
              class="badge badge-ghost badge-sm tabular-nums"
              title={lanes_title(@lanes)}
            >
              filtered
            </span>
          </:aside>
          <:info label="About spend">
            Computed by this deployment's own cost engine, narrowed to the filter. A request it
            could not price is counted beside every total, never costed as zero.
          </:info>
        </.page_heading>

        <button
          :if={@lane == :query}
          id="spend-refresh"
          phx-click="refresh"
          class="btn btn-sm btn-ghost"
          title="Re-read now"
        >
          <.icon name="hero-arrow-path" class="size-4" />
        </button>
      </div>
      <Layouts.page_tabs active={:spend} filter={@filter} />

      <.filter_bar
        primary={[:model, :backend, :principal, :org_unit]}
        id="spend-filters"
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
        clear={~p"/spend"}
        options={@options}
      />

      <%!--
        A spend total that was quietly corrected is worse than one that was
        wrong out loud: the reader has no way to tell the arithmetic was ever
        in doubt. Same canary as the overview's, shown here because these are
        the same folded figures.
      --%>
      <div :if={@drift} id="spend-drift" class="alert alert-warning alert-soft text-sm">
        <.icon name="hero-exclamation-triangle" class="size-4 shrink-0" />
        <span>
          Live figures drifted from the ledger by {delimit(@drift.requests)} request(s) and have been
          corrected. The totals below are the ledger's.
        </span>
      </div>

      <div class="ix-stats">
        <%!--
          The lead-unit rule: while at least half the requests in scope are
          priced, Spend is the hero; below that the token tile leads and
          Spend is a labelled subtotal that states its coverage.
        --%>
        <.token_tile
          :if={@lead == :tokens}
          id="spend-tokens"
          icon="hero-cpu-chip"
          tone={:hero}
          input={@summary[:total_input_tokens]}
          output={@summary[:output_tokens]}
          cache_read={@summary[:cache_read_tokens]}
        >
          <:info label="About tokens">{Terms.measure_definition(:input)}</:info>
        </.token_tile>
        <%!--
          The total opens the sessions behind it, most expensive first: the
          few that drove a spike are the first rows. When no request could
          be priced there is no figure and nothing to rank, and a dash beside
          "partial" would hide that one Settings panel is all that stands
          between the reader and a number: the tile says so, links there,
          and does not drill. The requests it leaves out are the `+N` on the
          figure, and the note opens them.
        --%>
        <.stat
          id="spend-total"
          label={@spend_label}
          icon="hero-banknotes"
          tone={if @lead == :spend, do: :hero, else: :neutral}
          hint={@spend_hint}
          delta={@spend_delta}
          href={
            if(not nothing_priced?(@summary),
              do: sessions_by_cost_href(@filter, @reader)
            )
          }
        >
          <span
            :if={nothing_priced?(@summary)}
            id="spend-nothing-priced"
            class="text-lg text-base-content/70"
          >
            Nothing priced yet
          </span>
          <.money
            :if={!nothing_priced?(@summary)}
            compact
            amount={@summary.cost_usd}
            unpriced_count={@summary.unpriced}
          />
          <:note :if={!nothing_priced?(@summary) and cost_parts_text(@summary)}>
            <.cost_parts id="spend-total-parts" counters={@summary} />
          </:note>
          <:note :if={nothing_priced?(@summary)}>
            <.link
              :if={Drill.opens?(pricing_settings_path(), @reader)}
              id="spend-total-pricing"
              navigate={pricing_settings_path()}
              class="link link-primary"
            >
              Add prices in Pricing
            </.link>
            <span :if={!Drill.opens?(pricing_settings_path(), @reader)} id="spend-total-pricing">
              Prices are added in Configure › Pricing
            </span>
          </:note>
          <:note :if={is_integer(@summary.unpriced) and @summary.unpriced > 0}>
            <.link
              id="spend-unpriced"
              navigate={requests_href([{:unpriced, :eq, true}], @filter, @reader)}
              class="link link-primary"
            >
              Unpriced requests
            </.link>
          </:note>
        </.stat>
        <%!--
          `saving_tone/1`, not a hardcoded `:positive`: routing can cost more
          than the baseline, and a negative saving must not be painted green.
        --%>
        <%!-- drill: none — a money total; the savings page is its own statement --%>
        <.stat
          id="spend-saved"
          label="Saved vs baseline, all traffic"
          icon="hero-arrow-trending-down"
          tone={saving_tone(@summary.saving_usd)}
          hint={baseline_hint(@summary, @baseline_declared?)}
        >
          <.money compact amount={@summary.saving_usd} />
          <:note :if={not @baseline_declared?}>
            <.link
              :if={Drill.opens?(baseline_settings_path(), @reader)}
              id="spend-saved-baseline"
              navigate={baseline_settings_path()}
              class="link link-primary"
            >
              Declare a baseline in Settings
            </.link>
            <span :if={!Drill.opens?(baseline_settings_path(), @reader)} id="spend-saved-baseline">
              No baseline is declared in Settings
            </span>
          </:note>
          <:info label="About this figure">
            Counts every request in scope, including Ixway's own extraction and
            classification calls. The Savings statement covers customer traffic only.
          </:info>
          <:note :if={@baseline_declared?}>
            <.link id="spend-saved-statement" navigate={~p"/savings"} class="link link-primary">
              Customer statement in Savings
            </.link>
          </:note>
        </.stat>
        <%!-- A count is a question; the ledger narrowed to the window is its answer. --%>
        <.stat
          id="spend-requests"
          label="Requests"
          icon="hero-arrow-right-circle"
          href={requests_href([], @filter, @reader)}
        >
          <.metric_number value={@summary.requests} />
        </.stat>
      </div>

      <PricingNote.note id="spend-pricing-note" />

      <.trend_panel state={@trend_state} trend={@trend} filter={@filter} />

      <.people_panel
        :if={@people?}
        people={@people_rows}
        chart_rows={@person_rows}
        colors={@person_colors}
        total={@summary.cost_usd}
        paging={@paging["people"]}
        sort={@sorts["people"]}
        filter={@filter}
        reader={@reader}
        export_href={
          if(Ixway.Access.allowed?(@current_scope, :export_aggregate),
            do: export_href(@filter, "people")
          )
        }
      />

      <Breakdown.breakdown
        id="spend-models"
        title="Spend by model"
        subtitle={"By model and backend · #{Filters.window_short(@filter)}"}
        token_label="Input plus output by model"
        token_caption="input + output"
        rows={@model_rows}
        colors={@model_colors}
        unit={:usd}
        caption="spend"
      >
        <:info label="About this table">
          A model links to its composition. <strong>{Terms.measure(:input)}</strong>: {Terms.measure_definition(
            :input
          )} The token chart adds Input and Output.
        </:info>
        <:actions>
          <.explore_link id="spend-models-explore" filter={@filter} spec={models_spec(@filter)} />
          <a
            :if={Ixway.Access.allowed?(@current_scope, :export_aggregate)}
            id="spend-models-export"
            href={export_href(@filter, "models")}
            class="link link-hover text-xs"
            download
          >
            Export CSV
          </a>
        </:actions>
        <:empty>
          <.empty_state reason={empty_reason(@filter)} title={empty_title(@filter, "requests")} />
        </:empty>
        <:table>
          <%!-- A model links to its composition; an unresolved model has none. --%>
          <.models_table models={@models} filter={@filter} reader={@reader} />
        </:table>
      </Breakdown.breakdown>

      <div class="grid gap-4 xl:grid-cols-2">
        <Breakdown.breakdown
          id="spend-keys"
          title="Spend by key"
          subtitle="Including unkeyed requests"
          token_label="Input plus output by key"
          token_caption="input + output"
          rows={@key_rows}
          colors={@key_colors}
          unit={:usd}
          caption="spend"
          max_bars={25}
          empty_reason={empty_reason(@filter)}
          empty_title={empty_title(@filter, "requests")}
        >
          <:actions>
            <.explore_link id="spend-keys-explore" filter={@filter} spec={keys_spec(@filter)} />
            <a
              :if={Ixway.Access.allowed?(@current_scope, :export_aggregate)}
              id="spend-keys-export"
              href={export_href(@filter, "keys")}
              class="link link-hover text-xs"
              download
            >
              Export CSV
            </a>
          </:actions>
          <:table>
            <.slice_table
              id="spend-keys"
              heading="Key"
              slices={@keys}
              href={@key_drill}
              filter={@filter}
            />
          </:table>
        </Breakdown.breakdown>

        <.panel
          viz={if @burndown != [], do: "spend-burndown-viz"}
          title="Budgets"
          subtitle={["Read ", TimeText.display(@burndown_at, :clock_minute)]}
        >
          <:info label="About budgets">
            Recorded spend against declared budgets. A key with no budget is unlimited and unwatched.
            A budget is soft: the gateway refuses a request from its approximate estimate against
            counters that settle asynchronously, so it is not a hard dollar ceiling.
          </:info>
          <div :if={@burndown == []}>
            <.empty_state reason={:none_yet} title="No budgets set">
              <.link
                :if={Drill.opens?(Configure.tab_path("access", "credentials"), @reader)}
                id="spend-burndown-set"
                navigate={Configure.tab_path("access", "credentials")}
                class="link link-primary"
              >
                Set a budget
              </.link>
            </.empty_state>
          </div>
          <.viz :if={@burndown != []} panel_toggle id="spend-burndown-viz" title="Budget used">
            <:chart>
              <%!--
                One row per budgeted key, fullest first, each led by its
                person. Not grouped under the person: grouping would break
                the fullest-first order, and the key that is about to run
                out is the row a reader came for.
              --%>
              <ul id="spend-burndown-meters" class="divide-y divide-base-300 px-4 py-1">
                <li :for={row <- @burndown} id={"burndown-row-#{row.key_id}"} class="py-2">
                  <div class="flex flex-wrap items-baseline gap-x-2 text-sm">
                    <.link
                      :if={(@people? and row.owner) && burndown_person_href(row, @reader)}
                      id={"burndown-#{row.key_id}-person"}
                      navigate={burndown_person_href(row, @reader)}
                      class="font-medium link link-hover"
                    >
                      {row.owner.name}
                    </.link>
                    <span
                      :if={(@people? and row.owner) && !burndown_person_href(row, @reader)}
                      id={"burndown-#{row.key_id}-person"}
                      class="font-medium"
                    >
                      {row.owner.name}
                    </span>
                    <span class={
                      if(@people? and row.owner,
                        do: "text-xs text-base-content/60",
                        else: "font-medium"
                      )
                    }>
                      {row.name}
                    </span>
                    <span
                      :if={@people? and is_nil(row.owner)}
                      id={"burndown-#{row.key_id}-no-owner"}
                      class="badge badge-ghost badge-sm"
                    >
                      {Terms.missing(:owner)}
                    </span>
                    <span
                      id={"burndown-#{row.key_id}-window"}
                      class="ml-auto text-xs text-base-content/60"
                    >
                      {row.window}
                    </span>
                  </div>
                  <Charts.meter
                    id={"burndown-meter-#{row.key_id}"}
                    value={row.spent_usd}
                    limit={row.budget_usd}
                    unit={:usd}
                    soft
                    drill={burndown_href(row, @reader)}
                  />
                </li>
              </ul>
            </:chart>
            <:table>
              <%!--
                Fullest first, as the meters read. The key leads and opens its
                spend in its budget window: the ledger from the window's start.
                The person is a link of its own.
              --%>
              <.burndown_table rows={@burndown} people?={@people?} reader={@reader} />
            </:table>
          </.viz>
        </.panel>
      </div>

      <%!-- A repository narrows this page to its requests, in place. --%>
      <Breakdown.breakdown
        :if={@content?}
        id="spend-work-context"
        title="Spend by repository"
        subtitle={Filters.window_short(@filter)}
        rows={@repository_rows}
        colors={@repository_colors}
        unit={:usd}
        caption="spend"
        heading="Repository"
        measure={Terms.measure(:spend)}
        columns={[%{label: "Requests", field: :requests, unit: :count}]}
        empty_reason={empty_reason(@filter)}
        empty_title="No requests in this scope"
      >
        <:info label="About repositories">
          Each request is counted once; multiple repositories stay together. {Terms.missing(
            :repository
          )} holds the requests without repository evidence.
        </:info>
        <:table>
          <.work_context_table rows={@work_context_spend} filter={@filter} />
        </:table>
      </Breakdown.breakdown>

      <%!--
        Where the dollars went by *what the work was for*. Deterministic: it
        reads the turn labels the extraction tier already wrote, and no
        labeler runs to render this page.
      --%>
      <Breakdown.breakdown
        id="spend-purpose"
        panel_id="spend-purpose-summary"
        title="Spend by purpose"
        subtitle={"By activity · #{Filters.window_short(@filter)}"}
        rows={@purpose_rows}
        colors={@purpose_colors}
        unit={:usd}
        caption="spend"
        heading="Purpose"
        measure={Terms.measure(:spend)}
        columns={[%{label: "Requests", field: :requests, unit: :count}]}
        empty_reason={:none_yet}
        empty_title="Nothing labeled in this window"
      >
        <:info label="About purpose">
          Rows sum to the window's spend. <span class="font-medium">overhead</span>
          is harness and labeler traffic; <span class="font-medium">unplaced</span>
          carried no turn boundary.
        </:info>
        <:actions>
          <.link
            :if={Drill.to({:insights, @filter}, %{via: :spend, reader: @reader})}
            id="spend-purpose-summary-drill"
            navigate={Drill.to({:insights, @filter}, %{via: :spend, reader: @reader})}
            class="link link-primary text-xs"
          >
            Open in Purpose →
          </.link>
        </:actions>
      </Breakdown.breakdown>

      <.summary_panel
        id="spend-kind-summary"
        row_id={&"spend-kind-#{&1.kind}"}
        detail={&"#{delimit(&1.turns)} turns · #{delimit(&1.products)} products"}
        title="Spend by output kind"
        scope={"Slices overlap · #{Filters.window_short(@filter)}"}
        summary={summarize(@product_kind_spend.kinds, & &1.cost_usd, additive?: false)}
        empty="No work products detected in this window"
        href={Drill.to({:outputs, @filter}, %{via: :spend, reader: @reader})}
        drill_label="Outputs"
      >
        <:info :if={@product_kind_spend.kinds != []} label="About overlap">
          Slices <span class="font-medium">overlap</span>
          — a turn counts under each kind it produced, so rows do not sum. Turns that produced anything were billed
          <.money
            amount={@product_kind_spend.distinct_cost_usd}
            unpriced={
              @product_kind_spend.distinct_requests > 0 and
                @product_kind_spend.distinct_priced_requests == 0
            }
          /> between them.
          <span :if={@product_kind_spend.distinct_unpriced > 0}>
            {delimit(@product_kind_spend.distinct_unpriced)} contributing requests unpriced.
          </span>
        </:info>
        <:row :let={row}>
          <.link
            :if={kind_href(row, @filter, @reader)}
            id={"spend-kind-#{row.kind}-turns"}
            navigate={kind_href(row, @filter, @reader)}
            class="link link-hover"
          >
            <.term axis={:work_product_kind} value={row.kind} />
          </.link>
          <.term
            :if={is_nil(kind_href(row, @filter, @reader))}
            axis={:work_product_kind}
            value={row.kind}
          />
        </:row>
      </.summary_panel>

      <%!--
        Where the dollars went by *what the tokens were* (ADR-0027). Dollars
        here are attributed tokens at a blended input rate: a diagnostic that
        never sums into a bill (ADR-0009), so every figure says estimated.
      --%>
      <.summary_panel
        :if={@composition_spend.buckets != []}
        id="spend-composition-summary"
        row_id={&"spend-composition-#{&1.key}"}
        detail={&"#{delimit(&1.tokens)} attributed tokens"}
        title="Spend by composition"
        scope={["Estimated · read ", TimeText.display(@composition_spend_at, :clock_minute)]}
        summary={summarize(@composition_spend.buckets, & &1.usd)}
        estimated
        total={@composition_spend.total_usd}
        href={Drill.to({:composition, @filter}, %{via: :spend, reader: @reader})}
        drill_label="Composition"
      >
        <:info label="About composition spend">
          What the tokens were — prompt, tools, results, thinking. Estimates; never a bill.
        </:info>
        <:note :if={@composition_spend.unpriced_tokens > 0}>
          <span id="spend-composition-unpriced">
            {delimit(@composition_spend.unpriced_tokens)} attributed tokens on {delimit(
              @composition_spend.unpriced_requests
            )} request(s) carry no price provenance — their
            dollars are unknown, not zero, and are absent from every figure here.
          </span>
        </:note>
        <:row :let={row}>{row.label}</:row>
      </.summary_panel>
    </Layouts.app>
    """
  end

  @summary_rows 5

  # The top of an owner's list and what is left. `additive?: false` for
  # overlapping slices, whose remainder has no sum. Always sorted by dollars,
  # biggest first, before it is cut: the rows shown are the top of the list,
  # never just the first the owner happened to return.
  defp summarize(rows, amount, opts \\ []) do
    rows = Enum.sort(rows, &(usd_order(amount.(&1), amount.(&2)) != :lt))

    {top, rest} = Enum.split(rows, @summary_rows)

    additive? = Keyword.get(opts, :additive?, true)
    rest_usd = if additive?, do: sum_priced(rest, amount)
    unpriced = if additive?, do: Enum.count(rest, &is_nil(amount.(&1))), else: 0

    %{rows: top, rest: length(rest), rest_usd: rest_usd, rest_unpriced: unpriced}
  end

  defp sum_priced(rows, amount) do
    case for(row <- rows, %Decimal{} = usd <- [amount.(row)], do: usd) do
      [] -> nil
      values -> Enum.reduce(values, &Decimal.add/2)
    end
  end

  # Descending by dollars, an unpriced row last. `Enum.sort_by/2` on a
  # `Decimal` compares the struct's fields, not its value.
  defp usd_order(nil, nil), do: :eq
  defp usd_order(nil, _priced), do: :lt
  defp usd_order(_priced, nil), do: :gt
  defp usd_order(a, b), do: Decimal.compare(a, b)

  # The CSV of one table, over exactly this page's URL.
  defp export_href(filter, table),
    do: ~p"/spend/export.csv?#{Map.put(Filters.encode(filter, @filter_opts), "table", table)}"

  # The page's tables as Data Explorer questions, over the page's window and
  # chips. The planner adds the unpriced count beside the summed cost.
  @slice_measures [
    %{"sum" => "cost_usd"},
    %{"count" => true},
    %{"sum" => "total_input_tokens"},
    %{"sum" => "output_tokens"}
  ]
  @by_spend %{"order_by" => [%{"sum_cost_usd" => "desc"}]}

  defp models_spec(filter),
    do: ExploreLink.spec(filter, ["model", "backend"], @slice_measures, @by_spend)

  defp keys_spec(filter), do: ExploreLink.spec(filter, ["key"], @slice_measures, @by_spend)

  # The coverage hints and the saving tone live in `IxwayWeb.OverviewShared`,
  # imported: the overview states the same coverage, and the two wordings had
  # already drifted apart.
  @impl true
  def handle_event(event, params, socket) do
    IxwayWeb.AccessPolicy.event(__MODULE__, event, params, socket, fn params, socket ->
      authorized_handle_event(event, params, socket)
    end)
  end
end
