defmodule IxwayWeb.OverviewShared do
  @moduledoc """
  What the two dashboard pages backed by `Ixway.Observe.Overview` share.

  `OverviewLive` and `SpendLive` are both renderers over the same aggregator:
  one subscription per window, snapshots applied to assigns, the two-lane
  rule that decides when a filter takes the page off the fold (ADR-0064),
  and coverage hints that must never state a `nil` count as a fact. Two copies of that
  plumbing had already drifted — different hint wordings for the same state,
  and a hardcoded saving tone on one page where the other handled a negative
  saving — which is exactly the failure a second copy invites.

  A plain helper module rather than a LiveComponent: nothing here owns state
  or renders; the pages call in and keep their own templates.
  """

  use IxwayWeb, :verified_routes

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [connected?: 1, put_flash: 3]

  # The dimensions whose values a reader scans by count.
  @facets [:key, :model, :backend, :request_class]

  alias Ixway.Access
  alias Ixway.Gateway.Registry
  alias Ixway.Observe.Extract.WorkContext.Scope, as: WorkContextScope
  alias Ixway.Observe.{Ledger, Overview, Slice}
  alias Ixway.Org
  alias Ixway.Org.UnitSeries
  alias Ixway.Query.Filter
  alias Phoenix.LiveView.Socket

  ## A unit-scoped reader (ADR-0215)

  # An id no unit has, so a grant with nothing live reads an empty page
  # rather than the whole org.
  @no_unit "00000000-0000-0000-0000-000000000000"

  @doc """
  Assigns `:grant` (a unit-scoped reader's granted units and their
  descendants, nil for everyone else) and `:grant_roots` (where each branch
  starts). Not a request-ledger read.
  """
  @spec assign_grant(socket :: Socket.t()) :: Socket.t()
  def assign_grant(socket) do
    case Access.read_population(socket.assigns.current_scope) do
      {:units, ids} ->
        roots = Org.global_mapping() |> UnitSeries.granted_roots(ids) |> Enum.map(& &1.id)
        socket |> assign(:grant, ids) |> assign(:grant_roots, roots)

      _everyone_else ->
        socket |> assign(:grant, nil) |> assign(:grant_roots, [])
    end
  end

  @doc """
  Narrows the filter bar's Unit and Person options to the reader's grant, so
  a unit-scoped reader is never offered another unit's name or a person
  placed outside it (ADR-0215). Call after `assign_grant/1`; readers without
  a grant keep the options they had. Traffic-derived choices are withheld
  until `grant_read_options/1` can read them inside the granted population.
  """
  @spec grant_options(socket :: Socket.t()) :: Socket.t()
  def grant_options(%{assigns: %{grant: ids, options: options}} = socket) when is_list(ids) do
    mapping = Org.global_mapping()
    now = DateTime.utc_now()

    in_grant? = fn principal_id ->
      case Org.unit_at(mapping, principal_id, now) do
        nil -> false
        unit -> unit.id in ids
      end
    end

    options =
      options
      |> narrow(:org_unit, fn {id, _label} -> id in ids end)
      |> narrow(:principal, fn {id, _label} -> in_grant?.(id) end)
      |> Map.reject(fn {field, _values} -> field in @facets or field == :work_repository end)

    socket |> assign(:options, options) |> assign(:counts, %{})
  end

  def grant_options(socket), do: socket

  @doc """
  Supplies traffic choices and counts from the granted population only.

  Window selection is retained, while presentation filters cannot widen the
  grant. In particular a shared key's count includes only its in-grant requests.
  Repository choices use those same requests' labeled serving turns.
  """
  @spec grant_read_options(Socket.t()) :: Socket.t()
  def grant_read_options(%{assigns: %{grant: ids, filter: filter}} = socket) when is_list(ids) do
    population =
      pin(%{filter | where: nil, invalid: []}, if(ids == [], do: [@no_unit], else: ids))

    fields = Enum.filter(@facets, &(&1 in socket.assigns.dims))
    counts = Ledger.scoped_facet_counts(population, fields)

    options =
      Enum.reduce(counts, socket.assigns.options, fn {field, values}, options ->
        Map.put(options, field, values |> Map.keys() |> Enum.sort())
      end)

    options =
      if :work_repository in socket.assigns.dims do
        repositories =
          population
          |> WorkContextScope.breakdown(:work_repository)
          |> Enum.map(fn
            %{value: nil} -> {"__ixway_unknown_context__", IxwayWeb.Terms.missing(:repository)}
            %{value: repository} -> repository
          end)

        Map.put(options, :work_repository, repositories)
      else
        options
      end

    socket |> assign(:counts, counts) |> assign(:options, options)
  end

  def grant_read_options(socket), do: socket

  defp narrow(options, field, keep?) do
    case Map.fetch(options, field) do
      {:ok, list} -> Map.put(options, field, Enum.filter(list, keep?))
      :error -> options
    end
  end

  @doc """
  Pins the filter to the reader's grant. A URL naming a unit outside it is
  refused with a flash and the grant is shown instead; one naming a unit
  inside it (a drill to a sub-unit) is kept. Readers without a grant pass
  through untouched.
  """
  @spec pin_grant(filter :: Filter.t(), socket :: Socket.t()) :: {Filter.t(), Socket.t()}
  def pin_grant(filter, %{assigns: %{grant: nil}} = socket), do: {filter, socket}

  def pin_grant(filter, %{assigns: %{grant: []}} = socket) do
    {Filter.put(Filter.drop(filter, :org_unit), {:org_unit, :eq, @no_unit}),
     put_flash(socket, :error, "No unit is granted to this account right now.")}
  end

  def pin_grant(filter, %{assigns: %{grant: ids, grant_roots: roots}} = socket) do
    requested = requested_units(filter)

    cond do
      requested == [] ->
        {pin(filter, roots), socket}

      Enum.all?(requested, &(&1 in ids)) ->
        {filter, socket}

      true ->
        {pin(Filter.drop(filter, :org_unit), roots),
         put_flash(socket, :error, "That unit is outside your granted units.")}
    end
  end

  @doc """
  A unit-scoped reader may open a person only while that person is placed
  inside the grant: a page for anyone else would total spend outside it. The
  unattributed remainder is outside every unit. A refused person is dropped
  from the filter, the grant is shown instead, and a flash says so.
  """
  @spec refuse_foreign_principal(filter :: Filter.t(), socket :: Socket.t()) ::
          {Filter.t(), Socket.t()}
  def refuse_foreign_principal(%Filter{} = filter, %{assigns: %{grant: ids}} = socket)
      when is_list(ids) do
    scope = Org.scope_of(filter)

    if person_scope?(scope) and not principal_in_grant?(scope, ids) do
      {filter |> Filter.drop(:principal) |> pin_grant(socket) |> elem(0),
       put_flash(socket, :error, "That person is outside your granted units.")}
    else
      {filter, socket}
    end
  end

  def refuse_foreign_principal(filter, socket), do: {filter, socket}

  defp person_scope?(:unattributed), do: true
  defp person_scope?({:principal, _id}), do: true
  defp person_scope?(_unit_or_org), do: false

  defp principal_in_grant?(:unattributed, _ids), do: false

  defp principal_in_grant?({:principal, id}, ids) do
    case Org.unit_at(Org.global_mapping(), id, DateTime.utc_now()) do
      nil -> false
      unit -> unit.id in ids
    end
  end

  defp pin(filter, [root]), do: Filter.put(filter, {:org_unit, :eq, root})
  defp pin(filter, roots), do: Filter.put(filter, {:org_unit, :in, roots})

  @doc "The unit ids a filter names with `eq` or `in`."
  @spec requested_units(filter :: Filter.t()) :: [Ecto.UUID.t()]
  def requested_units(filter) do
    Enum.flat_map(Filter.clauses(filter), fn
      {:org_unit, :eq, id} -> [id]
      {:org_unit, :in, ids} -> ids
      _other -> []
    end)
  end

  @doc """
  Subscribes the page to one fold window's broadcasts, leaving whichever
  it listened to before.

  Resubscribed rather than filtered: a view showing one window has no use
  for another window's broadcasts, and every node publishes every window
  it maintains. The query lane subscribes too — not for the figures, which
  it reads itself, but for the signal that requests are settling, which is
  what drives its throttled refresh (`Ixway.Observe.Slice`).
  """
  @spec subscribe_window(socket :: Socket.t(), window :: Overview.window()) :: Socket.t()
  def subscribe_window(socket, window) do
    current = socket.assigns[:subscribed_window]

    if connected?(socket) and current != window do
      if current, do: Phoenix.PubSub.unsubscribe(Ixway.PubSub, Overview.topic(current))
      Phoenix.PubSub.subscribe(Ixway.PubSub, Overview.topic(window))
    end

    assign(socket, :subscribed_window, window)
  end

  @doc """
  Applies a broadcast snapshot, unless it is late.

  A late broadcast from the window the reader just left must not overwrite
  the one they just switched to.
  """
  @spec handle_overview(socket :: Socket.t(), window :: atom(), snapshot :: map()) :: Socket.t()
  def handle_overview(socket, window, snapshot) do
    if socket.assigns.lane == :fold and window == socket.assigns.window,
      do: apply_snapshot(socket, snapshot),
      else: socket
  end

  @doc """
  Which lane a filter puts the page on (ADR-0064): the fold when it names
  nothing but a window the fold maintains, the query lane for any clause
  set, an absolute range, or a window nobody folds.
  """
  @spec lane(filter :: Filter.t()) :: {:fold, Overview.window()} | :query
  def lane(%Filter{} = filter) do
    case {Filter.clauses(filter), filter.time_range} do
      {[], %{window: window}} when window in [:hour, :day, :week, :month] -> {:fold, window}
      _filtered -> :query
    end
  end

  @doc "Whether the query lane's last read is older than the throttle."
  @spec stale?(socket :: Socket.t(), throttle_s :: pos_integer()) :: boolean()
  def stale?(socket, throttle_s) do
    case socket.assigns[:read_at] do
      nil -> true
      at -> DateTime.diff(DateTime.utc_now(), at, :second) >= throttle_s
    end
  end

  @doc """
  Copies a snapshot's figures into assigns.

  Assigns every field a snapshot carries. The spend page does not draw
  `hourly`, but a snapshot always has it, and one assign nobody reads is
  cheaper than two apply functions someone has to keep aligned.
  """
  @spec apply_snapshot(socket :: Socket.t(), snapshot :: map()) :: Socket.t()
  def apply_snapshot(socket, snapshot) do
    socket
    |> assign(:summary, snapshot.summary)
    |> assign(:hourly, snapshot.hourly)
    |> assign(:models, snapshot.models)
    |> assign(:keys, snapshot.keys)
    |> assign(:identities, snapshot.identities)
    |> assign(:live_rows, snapshot.live_rows)
    |> assign(:drift, snapshot.drift)
  end

  @doc """
  Reads the query lane's snapshot for the page's filter and applies it,
  stamped. `figures` names what the page draws; `Ixway.Observe.Slice`
  decides per figure whether a rollup or the raw ledger answers, and
  `lanes` is kept so the heading can say which.
  """
  @spec read_slice(socket :: Socket.t(), figures :: [Slice.figure()]) :: Socket.t()
  def read_slice(socket, figures) do
    filter = socket.assigns.filter
    snapshot = Slice.read(filter, figures: figures)

    socket
    |> apply_snapshot(snapshot)
    |> assign(:read_at, snapshot.read_at)
    |> assign(:lanes, snapshot.lanes)
    # The bar's facet counts, window-scoped: read here, on the
    # query lane only, because the fold lane's mount must cost no ledger scan.
    |> assign_facet_counts(filter)
  end

  defp assign_facet_counts(%{assigns: %{grant: ids}} = socket, _filter) when is_list(ids),
    do: grant_read_options(socket)

  defp assign_facet_counts(socket, filter),
    do: assign(socket, :counts, Ledger.facet_counts(filter, @facets))

  @doc "What the stamp's tooltip says about where the query lane's figures came from."
  @spec lanes_title(lanes :: %{Slice.figure() => Slice.lane()}) :: String.t() | nil
  def lanes_title(lanes) when map_size(lanes) == 0, do: nil

  def lanes_title(lanes) do
    if Slice.rollup_served?(lanes) do
      "Every figure answered from the hour rollups"
    else
      raw = for {figure, :raw} <- lanes, do: Atom.to_string(figure)
      "Read from the raw ledger: " <> Enum.join(Enum.sort(raw), ", ")
    end
  end

  # A nil count is "not loaded yet", not "none" — the aggregator's figures are
  # absent until its first reconcile, and a hint that reads "nil not ok" is
  # worse than no hint (unknown is not zero, applied to the page's own state).
  #
  # A count equal to the request total is its own state, not "partial": a
  # fresh or local-only install has priced nothing, and calling a wholly
  # unknown figure partial hides the fact that one Settings panel is all
  # that stands between the reader and a number.

  @doc "The spend stat's coverage hint: how much of the total could be priced."
  @spec unpriced_hint(summary :: map()) :: String.t() | nil
  def unpriced_hint(%{unpriced: nil}), do: nil
  def unpriced_hint(%{requests: 0}), do: nil
  def unpriced_hint(%{unpriced: 0}), do: "all requests priced"

  def unpriced_hint(%{unpriced: count, requests: count}),
    do: "no price matched any of the #{count} requests"

  def unpriced_hint(%{unpriced: count}),
    do: IxwayWeb.DashboardMetrics.unpriced_text(count)

  @doc """
  Whether a summary has requests and not one of them could be priced — the
  state a spend tile names outright ("Nothing priced yet") rather than
  drawing a dash.
  """
  @spec nothing_priced?(summary :: map()) :: boolean()
  def nothing_priced?(%{requests: count, unpriced: count}) when is_integer(count) and count > 0,
    do: true

  def nothing_priced?(_summary), do: false

  @doc """
  The saving stat's coverage hint.

  The savings figure has its own coverage, and it is not the one beside it: a
  nil saving comes from an unpriced actual *or* an unpriced baseline, and
  either way the row drops out of the sum without saying so. With no
  baseline declared at all there is nothing to price against, and the hint
  says that rather than a count.
  """
  @spec baseline_hint(summary :: map(), declared? :: boolean()) :: String.t() | nil
  def baseline_hint(summary, declared? \\ baseline_declared?())
  def baseline_hint(%{baseline_unpriced: nil}, _declared?), do: nil
  def baseline_hint(%{requests: 0}, _declared?), do: nil

  # Undeclared, and nothing in the window carries a saving from an earlier
  # declaration: the absence is the configuration, not the pricing.
  def baseline_hint(%{baseline_unpriced: count, requests: count}, false),
    do: "No baseline declared, and no request's own model is priced"

  def baseline_hint(%{baseline_unpriced: 0}, _declared?),
    do: "Counterfactual against each request's baseline"

  def baseline_hint(%{baseline_unpriced: count, requests: count}, true),
    do: "none of the #{count} requests has a priced baseline"

  def baseline_hint(%{baseline_unpriced: count}, _declared?),
    do: "#{count} without a priced baseline — this total is partial"

  @doc """
  Whether this deployment declares a counterfactual baseline. Read from the
  registry's boot-warm snapshot, never Postgres.
  """
  @spec baseline_declared?() :: boolean()
  def baseline_declared?, do: not is_nil(Registry.baseline())

  @doc "Where a reader adds or overrides prices: Settings' pricing panel."
  @spec pricing_settings_path() :: String.t()
  def pricing_settings_path, do: IxwayWeb.PricingNote.overrides_path()

  @doc """
  Where a reader with nothing priced loads prices: the Refresh provider
  pricing operation, which seeds the table from the provider catalogue.
  """
  @spec pricing_refresh_path() :: String.t()
  def pricing_refresh_path,
    do: IxwayWeb.Configure.tab_path("instance", "operations") <> "#operation-card-pricing_seed"

  @doc "Where a reader declares the savings baseline: Settings' baseline panel."
  @spec baseline_settings_path() :: String.t()
  def baseline_settings_path,
    do: IxwayWeb.Configure.tab_path("pricing", "baseline") <> "#pricing-baseline"

  @doc """
  How the saving figure is coloured.

  Not hardcoded positive: routing can cost more than the baseline, and a
  negative saving painted green is the dashboard lying in the flattering
  direction.
  """
  @spec saving_tone(saving :: Decimal.t() | nil) :: :neutral | :warning | :positive
  def saving_tone(nil), do: :neutral

  def saving_tone(%Decimal{} = saving) do
    if Decimal.negative?(saving), do: :warning, else: :positive
  end
end
