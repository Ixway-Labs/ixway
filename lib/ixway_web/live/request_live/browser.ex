defmodule IxwayWeb.RequestLive.Browser do
  @moduledoc """
  The requests index, for both pages that draw it: `IxwayWeb.RequestLive.Index`
  (`/requests`, the organisation's) and `IxwayWeb.Me.RequestsLive`
  (`/me/requests`, Personal). Those two own their route, heading and admission;
  the state, the live fold, Live mode's wiring and the body under the heading
  are here, so the two cannot drift into different tables.

  The scope is `:org` or `:mine`. History and Live behave as
  `IxwayWeb.RequestLive.Index` describes; this module adds only what `:mine`
  needs.

  ## Mine is a forced clause, not a URL

  A `:mine` page reads the ledger through the same filter with one more clause,
  `{:key_id, :in, key_ids}`, over the viewer's personal keys
  (`Ixway.MyUsage.key_ids/1`, read at mount). It goes onto a second filter,
  `:query_filter`, after the URL is parsed, and that is what every ledger read,
  every broadcast row and every in-flight entry is matched against.
  `:filter` stays what the URL said: the bar, the chips and every link encode
  it, so the key list never appears in an address. `key_id` is in no page's
  dims, so `IxwayWeb.Filters.parse/3` reports a `key_id` param as ignored and
  the URL can neither set nor remove the clause. An empty list matches nothing,
  in SQL and in memory, and an in-flight entry that names no key does not match.

  Live mode keeps its own copy of the clause as `:custody`
  (`IxwayWeb.RequestLive.LiveMode`): it has no filter bar, only the viewer's
  keys.

  The dimensions a `:mine` bar offers are the ones whose values cannot name
  anyone else: no person, unit, key name, ledger chain or label computed from
  other members' turns. Its model picker lists the models served on the viewer's
  keys, and a backend that only another member's traffic revealed is not added
  to the picker.
  """

  use IxwayWeb, :html

  import IxwayWeb.FilterComponents
  import IxwayWeb.RequestComponents

  import Phoenix.LiveView,
    only: [
      connected?: 1,
      push_patch: 2,
      stream: 4,
      stream_insert: 4,
      stream_delete_by_dom_id: 3
    ]

  alias Ixway.Gateway.InFlight
  alias Ixway.MyUsage
  alias Ixway.Observe.Ledger
  alias Ixway.Observe.RequestOutcome
  alias Ixway.Observe.TailDigest
  alias Ixway.Query.Filter
  alias IxwayWeb.{DashboardComponents, Filters, ListState, Metric, RequestComponents, ScopeLine}
  alias IxwayWeb.RequestLive.LiveMode

  @type scope :: :org | :mine

  @org_dims [
              :window,
              :outcome,
              :gateway_failure,
              :status,
              :backend,
              :key,
              :model,
              :request_class,
              :unpriced,
              :cost_usd,
              :replay_overpay_usd,
              :user,
              :asserted_session_id,
              :session,
              :agent,
              :dialect,
              :cache_miss_class,
              :interrupted,
              :org_unit,
              :principal,
              :chain,
              :prefix_parent,
              # The savings statement's rows (ADR-0064 §2.8 drill targets): a
              # saving on both sides, its apparent mechanism, a shaping family; and
              # the requested model beside the resolved one for the fleet's aliases.
              :requested_model,
              :policy_source,
              :saving_usd,
              :mechanism,
              :shape_family
            ] ++ [:work_repository]

  @mine_dims [
    :window,
    :outcome,
    :status,
    :backend,
    :model,
    :request_class,
    :unpriced,
    :cost_usd,
    :asserted_session_id,
    :session,
    :dialect,
    :cache_miss_class,
    :interrupted,
    :requested_model
  ]

  @filter_opts [entity: :requests, default_window: :week]

  # What an in-flight request can already answer: it has a backend, a
  # session id, a model and the key it came in on, and nothing else yet.
  @pending_answerable [:backend, :asserted_session_id, :model, :requested_model, :key_id]

  # Page sizes this table can honour. No "All": the corpus is the whole ledger,
  # `Ledger.recent/1` caps a single read at 500 rows, and an option that
  # silently means "the first five hundred of forty thousand" is worse than not
  # offering it.
  @page_sizes [25, 50, 100, 200]

  # Newest first is the only order live arrivals can fold into. Any other sort
  # is a read of the ledger at an offset, the way a deeper page is.
  @default_sort {:requested_at, :desc}
  @sortable ~w(requested_at requested_model status ttft_ms duration_ms input_tokens cost_usd session_id)
  @sortable_fields Enum.map(@sortable, &String.to_atom/1)

  @doc "The allowlist a page of this scope reads its URL by."
  @spec dims(scope :: scope()) :: Filters.dims()
  def dims(:org), do: @org_dims
  def dims(:mine), do: @mine_dims

  @doc "The codec options, the same on both pages."
  @spec filter_opts() :: Filters.opts()
  def filter_opts, do: @filter_opts

  @doc "The page's own path, which every patch and every chip is relative to."
  @spec path(scope :: scope()) :: String.t()
  def path(:org), do: ~p"/requests"
  def path(:mine), do: ~p"/me/requests"

  ## State

  @doc "Subscribes, and sets the assigns the page starts from."
  @spec init(socket :: Phoenix.LiveView.Socket.t(), scope :: scope()) ::
          Phoenix.LiveView.Socket.t()
  def init(socket, scope) do
    # Subscribed in `mount` rather than in `handle_params`: filters change on
    # every keystroke, and unsubscribing/resubscribing per patch would drop
    # whatever settled in the gap.
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Ixway.PubSub, TailDigest.topic())
    end

    socket
    |> assign(:viewing, scope)
    |> assign(:paging, Pagination.new(25, @page_sizes))
    |> assign(:history_order, [])
    |> assign(mode: nil, page_title: "Requests")
    # What either mode leaves unassigned until it is entered: History sets
    # `page` and `empty?`, Live sets the rest (`LiveMode.enter/1`).
    |> assign(
      page: nil,
      read_at: nil,
      empty?: true,
      count: 0,
      elided: 0,
      missed: 0,
      paused: false
    )
    |> assign(:setup_complete?, true)
    |> assign(:connect_open?, false)
    |> assign(:sort, @default_sort)
    |> assign_dims(scope)
    |> assign(:filter_opts, @filter_opts)
    |> assign_custody()
    |> assign_options()
  end

  defp assign_custody(%{assigns: %{viewing: :mine, current_scope: caller}} = socket) do
    key_ids = MyUsage.key_ids(caller)

    socket
    |> assign(:key_ids, key_ids)
    |> assign(:custody, Filter.put(Filter.new(:requests), {:key_id, :in, key_ids}))
  end

  defp assign_custody(socket), do: socket |> assign(:key_ids, nil) |> assign(:custody, nil)

  # An organisation reader's allowlist is narrowed to their disclosure: the
  # repository is work context and needs content access
  # (`Filters.reader_dims/3`). `Filters.assign_reader_dims/3` builds the
  # options with it, so `:org` has none to add here.
  defp assign_dims(socket, :org),
    do: Filters.assign_reader_dims(socket, dims(:org), :requests)

  defp assign_dims(socket, :mine), do: assign(socket, :dims, dims(:mine))

  defp assign_options(%{assigns: %{viewing: :org}} = socket), do: socket

  # `Filters.options/1` lists the models the whole organisation used; the
  # viewer's picker lists theirs.
  defp assign_options(%{assigns: %{viewing: :mine, dims: dims, key_ids: key_ids}} = socket) do
    since = DateTime.add(DateTime.utc_now(), -30, :day)

    options =
      (dims -- [:model])
      |> Filters.options_for(:requests)
      |> Map.put(:model, MyUsage.models(key_ids, since))

    assign(socket, :options, options)
  end

  @doc """
  Reads the URL — filter, sort and page (`IxwayWeb.ListState`) — then enters
  the mode it names. Sort and page are in the address so that Back, a reload
  or an origin link returns the reader to the same rows of the ledger.
  """
  @spec params(socket :: Phoenix.LiveView.Socket.t(), params :: map()) ::
          Phoenix.LiveView.Socket.t()
  def params(socket, params) do
    mode = if params["mode"] == "live", do: :live, else: :history

    {sort, paging} =
      ListState.parse(params, @sortable_fields, @default_sort, Pagination.new(25, @page_sizes))

    socket
    |> assign(sort: sort, paging: paging, url_params: ListState.base(params))
    |> assign_filter(params)
    |> enter_mode(mode)
  end

  # The page's own address with the list state replaced; the filter, the mode,
  # `via` and any param the codec ignored ride along as the URL had them.
  defp patch_list(socket, sort, paging) do
    params =
      Map.merge(
        socket.assigns.url_params,
        ListState.encode(sort, paging, {@default_sort, Pagination.new(25, @page_sizes)})
      )

    push_patch(socket, to: ListState.path(path(socket.assigns.viewing), params))
  end

  # Live mode reads no ledger: entering it resets the stream to the in-flight
  # set, and a patch within it (there is no filter to change) keeps the table.
  defp enter_mode(%{assigns: %{mode: :live}} = socket, :live), do: socket

  defp enter_mode(socket, :live),
    do: socket |> assign(:mode, :live) |> LiveMode.enter()

  defp enter_mode(socket, :history) do
    socket
    |> assign(:mode, :history)
    |> assign(:history_order, [])
    # The page is the URL's: a filter change patches without one, so a
    # narrower search starts on page one, and `Pagination.meta/2` clamps an
    # address past the end onto the last page that exists.
    |> load_page()
  end

  # Re-read at every address, so a withdrawn grant closes the dimension at the
  # next patch. Free when the disclosure has not changed.
  defp refresh_dims(%{assigns: %{viewing: :org}} = socket), do: assign_dims(socket, :org)
  defp refresh_dims(socket), do: socket

  defp assign_filter(socket, params) do
    # Parsed once per patch rather than once per arriving event: the bounds
    # are Decimals and the window is resolved from a preset, and re-deriving
    # either on every settled request would put that work on the fan-out path.
    socket = refresh_dims(socket)
    filter = Filters.parse(params, socket.assigns.dims, @filter_opts)

    socket
    |> assign(:filter, filter)
    |> assign(:query_filter, query_filter(socket, filter))
    |> assign(:via, via(socket.assigns.viewing, params))
  end

  # An origin link on a `:mine` page would lead back to an organisation page.
  defp via(:org, params), do: Filters.via(params)
  defp via(:mine, _params), do: nil

  # The one place custody is put onto a filter. Everything that reads or
  # matches goes through the result, never through `:filter`. Only `:org`
  # reads unrestricted; a `:mine` page without its key list crashes rather
  # than reading everything.
  defp query_filter(%{assigns: %{viewing: :mine, key_ids: key_ids}}, filter)
       when is_list(key_ids),
       do: Filter.put(filter, {:key_id, :in, key_ids})

  defp query_filter(%{assigns: %{viewing: :org}}, filter), do: filter

  # One page of the ledger, and the count that says how much of it this is.
  #
  # Two queries rather than a window function: the count is over the same
  # `scope/1` the rows come from, so the two cannot disagree about what
  # matches, and Postgres answers both from the `requested_at` index.
  #
  # In-flight rows are prepended without being counted. They are not ledger
  # rows — that is precisely why they render with no cost and no Inspect link —
  # so "of 473" stays a claim about what has settled.
  defp load_page(socket) do
    opts = [filter: socket.assigns.query_filter]
    order = socket.assigns.sort
    meta = opts |> Ledger.count() |> Pagination.meta(socket.assigns.paging) |> cap_total()

    rows =
      opts
      |> Keyword.merge(limit: meta.per_page, offset: Pagination.offset(meta), order: order)
      |> Ledger.recent()
      |> Enum.map(&record_row/1)

    pending =
      if meta.page == 1 and order == @default_sort,
        do: pending_rows(socket.assigns.query_filter),
        else: []

    visible = Enum.take(Enum.sort_by(pending, &history_key/1, :desc) ++ rows, meta.per_page)

    socket
    |> assign(:page, meta)
    |> assign(:read_at, DateTime.utc_now())
    |> assign(
      :history_order,
      if(meta.page == 1 and order == @default_sort,
        do: Enum.map(visible, &history_key/1),
        else: []
      )
    )
    |> stream(:requests, visible, reset: true)
    |> assign(:empty?, rows == [] and pending == [])
  end

  # `Ledger.count/1` stops counting at its cap, so a total of `cap + 1` means
  # "at least this many", never an exact figure — and "1–25 of 10,001" would
  # present the sentinel as a count. The pager prints whatever `total` holds,
  # so the label is swapped in here while the page arithmetic (`pages`,
  # `from`/`to`) keeps the capped integer it was built from: those describe
  # the rows the pager can actually reach, which is exactly what was counted.
  defp cap_total(meta) do
    if meta.total > Ledger.count_cap() do
      %{meta | total: Metric.delimit(Ledger.count_cap()) <> "+"}
    else
      meta
    end
  end

  # In-flight requests this node is proxying right now, painted before any of
  # them has a ledger row. Node-local: the node relaying a request is the one
  # that knows, and one that started elsewhere appears when it settles.
  defp pending_rows(filter) do
    if answerable?(filter) do
      InFlight.list() |> Enum.filter(&pending_matches?(filter, &1)) |> Enum.map(&pending_row/1)
    else
      []
    end
  end

  # A pending request cannot answer a filter about its outcome — it has no
  # status, no tokens and no cost yet — so rather than guess, it stays out of
  # a narrowed table entirely. Showing it would make the filter quietly stop
  # narrowing, which `Filter.matches?/2` exists to prevent for settled rows.
  # An absolute range is unanswerable too: a request in flight *now* may
  # well have started after `to`.
  defp answerable?(filter) do
    Enum.all?(Filter.fields(filter), &(&1 in @pending_answerable)) and
      match?(%{window: window} when not is_nil(window), filter.time_range || %{window: :all})
  end

  defp pending_matches?(filter, entry) do
    Filter.matches?(%{filter | time_range: nil}, %{
      backend_id: entry.backend_id,
      session_id: entry.session_id,
      resolved_model: entry.resolved_model,
      requested_model: entry.requested_model,
      virtual_key_id: Map.get(entry, :virtual_key_id)
    })
  end

  ## Messages

  @doc """
  A whole interval's traffic in one pass and one render, in the per-kind
  order that cannot misorder a request's lifecycle (see the moduledoc of
  `IxwayWeb.RequestLive.Index`).
  """
  @spec digest(socket :: Phoenix.LiveView.Socket.t(), digest :: map()) ::
          Phoenix.LiveView.Socket.t()
  def digest(%{assigns: %{mode: :live}} = socket, digest),
    do: LiveMode.apply_digest(socket, digest)

  def digest(socket, digest) do
    socket
    |> apply_started(digest.started)
    |> apply_rows(digest.rows)
    |> apply_closed(digest.closed)
  end

  defp apply_started(socket, entries) do
    Enum.reduce(entries, socket, fn entry, socket ->
      filter = socket.assigns.query_filter
      matches? = pending_matches?(filter, entry)

      socket =
        if first_page?(socket) and answerable?(filter) and matches? do
          insert_history(socket, pending_row(entry))
        else
          socket
        end

      remember_backend(socket, entry.backend_id, learnable?(socket, entry))
    end)
  end

  defp apply_rows(socket, payloads) do
    Enum.reduce(payloads, socket, fn payload, socket ->
      # Normalised only where it can render: deeper pages fold nothing in, so
      # they get the bookkeeping below (raw fields suffice for it) without
      # paying for a row they will never insert.
      socket =
        if first_page?(socket), do: insert_matching(socket, payload), else: socket

      remember_backend(socket, payload.backend_id, learnable?(socket, payload))
    end)
  end

  # Matched against the broadcast payload itself — it carries the key name,
  # user, class and requested-at the filter may ask about, which the row
  # shape the table renders does not — and only then normalised for display.
  defp insert_matching(socket, payload) do
    if Filter.matches?(socket.assigns.query_filter, with_outcome(payload)) do
      insert_history(socket, broadcast_row(payload))
    else
      drop_pending(socket, payload.id)
    end
  end

  # Only sort keys for the visible page stay on the socket. The stream holds
  # the rendered rows. A delayed settlement uses its request time just like
  # the database, and a UUID breaks ties at the page boundary.
  defp history_key(row),
    do:
      {if(row[:pending], do: 1, else: 0), DateTime.to_unix(row.requested_at, :microsecond),
       row.id}

  defp insert_history(socket, row) do
    key = history_key(row)
    previous = List.keyfind(socket.assigns.history_order, row.id, 2)

    if previous == key or (row[:pending] == true and match?({0, _, _}, previous)) do
      socket
    else
      place_history(socket, row, key, previous)
    end
  end

  defp place_history(socket, row, key, previous) do
    order = List.keydelete(socket.assigns.history_order, row.id, 2)
    {ahead, behind} = Enum.split_while(order, &(&1 > key))
    position = length(ahead)
    limit = socket.assigns.page.per_page

    socket =
      if previous,
        do: stream_delete_by_dom_id(socket, :requests, "requests-#{row.id}"),
        else: socket

    if position < limit do
      socket
      |> assign(:history_order, Enum.take(ahead ++ [key | behind], limit))
      |> stream_insert(:requests, row, at: position, limit: limit)
      |> assign(:empty?, false)
    else
      assign(socket, :history_order, order)
    end
  end

  # The one field the page filters by that the broadcast does not carry as a
  # column: derived from the status and error it does carry, by the function
  # the SQL side is held to.
  defp with_outcome(payload) do
    payload
    |> Map.put(:outcome, RequestOutcome.of(payload.status, Map.get(payload, :error)))
    |> Map.put(
      :gateway_failure,
      RequestOutcome.gateway_failure?(payload.status, Map.get(payload, :http_status))
    )
  end

  # A lease released without a settled row means the request never reached one
  # — a relay process that died taking the envelope with it. The pending row
  # would otherwise sit there forever claiming something is still running.
  # The announcement carries the full lease entry; the bare-binary clause
  # keeps a not-yet-upgraded peer node's broadcasts working mid-deploy.
  defp apply_closed(socket, closed) do
    Enum.reduce(closed, socket, fn close, socket ->
      request_id = closed_request_id(close)

      drop_pending(socket, request_id)
    end)
  end

  defp drop_pending(socket, id) do
    if match?({1, _, _}, List.keyfind(socket.assigns.history_order, id, 2)) do
      order = List.keydelete(socket.assigns.history_order, id, 2)

      socket
      |> stream_delete_by_dom_id(:requests, "requests-#{id}")
      |> assign(:history_order, order)
      |> assign(:empty?, order == [])
    else
      socket
    end
  end

  defp closed_request_id(%{request_id: request_id}), do: request_id
  defp closed_request_id(request_id) when is_binary(request_id), do: request_id

  # Arrivals fold into page 1 only. Every other page is a window at a fixed
  # offset into a newest-first ordering, so prepending there does not add a row
  # — it slides every row down one and pushes one off the bottom into a page
  # already read. Later pages pick up what they missed when the reader moves,
  # because moving re-queries.
  defp first_page?(socket),
    do: socket.assigns.page.page == 1 and socket.assigns.sort == @default_sort

  # Whether an arrival is the viewer's to learn from. An organisation page
  # learns from all traffic; a `:mine` page only from its own.
  defp learnable?(%{assigns: %{custody: nil}}, _item), do: true
  defp learnable?(%{assigns: %{custody: custody}}, item), do: Filter.matches?(custody, item)

  # `known_backends/0` is the registry's declared topology, read at mount. A
  # backend outside it that serves traffic while the page is open — just added
  # to config, or still settling rows after removal — would otherwise have no
  # chip, which reads as the filter being unable to express it. Noted for
  # every arrival, matching or not — the chip list is "backends this page can
  # name", not "backends currently shown".
  defp remember_backend(socket, nil, _allowed?), do: socket
  defp remember_backend(socket, _backend_id, false), do: socket

  defp remember_backend(socket, backend_id, true) do
    if backend_id in Map.get(socket.assigns.options, :backend, []) do
      socket
    else
      update(
        socket,
        :options,
        &Map.update(&1, :backend, [backend_id], fn ids -> Enum.sort([backend_id | ids]) end)
      )
    end
  end

  ## Events

  @doc "The page's read events."
  @spec event(event :: String.t(), params :: map(), socket :: Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def event("filter", params, socket) do
    # The whole form posts at once and the codec reads it as a URL would,
    # so the filter survives the patch and a page reload. The order and page
    # size stay; the page goes back to one.
    to =
      params
      |> Filters.to_params(socket.assigns.dims, @filter_opts)
      |> Map.merge(
        ListState.encode(
          socket.assigns.sort,
          Pagination.to_page(socket.assigns.paging, 1),
          {@default_sort, Pagination.new(25, @page_sizes)}
        )
      )

    {:noreply, push_patch(socket, to: ListState.path(path(socket.assigns.viewing), to))}
  end

  def event("clear", _params, socket),
    do: {:noreply, push_patch(socket, to: path(socket.assigns.viewing))}

  # One toggle, like Traffic's: `pause` is already a read event, so Live mode
  # needs no new entry in the access policy.
  def event("pause", _params, %{assigns: %{mode: :live, paused: true}} = socket),
    do: {:noreply, LiveMode.resume(socket)}

  def event("pause", _params, %{assigns: %{mode: :live}} = socket),
    do: {:noreply, LiveMode.pause(socket)}

  # Moving pages patches the URL, and the patch re-reads the ledger at the new
  # offset — which is also how a later page catches up on everything that
  # settled while it was being read.
  def event("paginate", %{"page" => page}, socket) do
    {:noreply,
     patch_list(socket, socket.assigns.sort, Pagination.to_page(socket.assigns.paging, page))}
  end

  # The server sorts: the page holds 25 of the ledger's rows, and ordering
  # those 25 in memory would be a sort of nothing in particular.
  def event("sort", %{"field" => field}, socket) when field in @sortable do
    field = String.to_existing_atom(field)

    sort =
      DashboardComponents.next_sort(
        socket.assigns.sort,
        field,
        RequestComponents.natural(field)
      )

    {:noreply, patch_list(socket, sort, Pagination.to_page(socket.assigns.paging, 1))}
  end

  def event("page_size", %{"per_page" => per_page}, socket) do
    {:noreply,
     patch_list(socket, socket.assigns.sort, Pagination.resize(socket.assigns.paging, per_page))}
  end

  ## Row normalisation
  #
  # Two sources feed one table: ledger records from Postgres on load — which
  # normalise through `RequestComponents.record_row/1`, the same shape the
  # session page renders — and plain-map tail broadcasts as requests settle,
  # which normalise here. The broadcast carries derived durations where the
  # ledger keeps timestamps, and holds `cost_usd` as a string where the ledger
  # has a Decimal.
  #
  # The filter is evaluated against the payload *before* this normalisation
  # (see `insert_matching/2`): `Filter.matches?/2` compares a cost through
  # `Decimal` whichever side it came from, so the two shapes cannot drift.

  defp broadcast_row(broadcast) do
    %{
      id: broadcast.id,
      requested_at: broadcast.requested_at,
      requested_model: broadcast.requested_model,
      resolved_model: broadcast.resolved_model,
      backend_id: broadcast.backend_id,
      status: broadcast.status,
      http_status: broadcast.http_status,
      # Read by the status badge, as `record_row/1`'s is: without it a
      # refusal that arrived live would badge as a gateway fault until the
      # next re-query.
      error: Map.get(broadcast, :error),
      interrupted: broadcast.interrupted,
      ttft_ms: broadcast.ttft_ms,
      duration_ms: broadcast.duration_ms,
      # Total input, as `record_row/1` carries it; the broadcast's
      # `input_tokens` is the provider's raw meter.
      input_tokens: Map.get(broadcast, :total_input_tokens),
      uncached_input_tokens: Map.get(broadcast, :uncached_input_tokens),
      output_tokens: broadcast.output_tokens,
      cost_usd: parse_decimal(broadcast.cost_usd),
      unpriced: broadcast.unpriced,
      session_id: broadcast.session_id,
      # Settlement precedes derivation, so a broadcast row has no derived
      # session yet; the chip lands on the asserted key until a re-query.
      derived_session_id: nil,
      trace_id: Map.get(broadcast, :trace_id)
    }
  end

  # Anything unparseable is simply not a cost.
  defp parse_decimal(nil), do: nil

  defp parse_decimal(value) do
    case Decimal.parse(value) do
      {decimal, ""} -> decimal
      _partial -> nil
    end
  end

  ## Rendering

  @doc "The heading's scope line, from the page's `:mode`, `:scope`, `:filter`, `:page`, `:count`, `:paused` and `:read_at`."
  @spec scope_line(state :: map()) :: Phoenix.HTML.safe()
  def scope_line(%{mode: :live, count: count, paused: paused, scope: scope}) do
    ScopeLine.live({count, "request"}, nil,
      extra: [scope == :mine && "mine"],
      state: if(paused, do: "paused", else: "live")
    )
  end

  def scope_line(%{filter: filter, page: page, scope: scope} = state) do
    ScopeLine.read(filter, {page.total, "request"}, state[:read_at],
      extra: [scope == :mine && "mine"],
      filtered: Filters.filtered?(filter, @filter_opts)
    )
  end

  @doc "The window the Ask drawer is told the page is showing."
  @spec ask_window(mode :: :history | :live, filter :: Filter.t()) :: String.t()
  def ask_window(:live, _filter), do: "live"
  def ask_window(_mode, filter), do: Filters.window_short(filter)

  attr :scope, :atom, required: true, values: [:org, :mine]
  attr :mode, :atom, required: true
  attr :elided, :integer, default: 0
  attr :missed, :integer, default: 0
  attr :count, :integer, default: 0
  attr :paused, :boolean, default: false

  @doc "The heading's aside: the History and Live switch and Live's tallies."
  @spec aside(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def aside(assigns) do
    ~H"""
    <div id="requests-mode" class="join" role="group" aria-label="Mode">
      <.link
        id="requests-mode-history"
        patch={path(@scope)}
        class={["btn btn-xs join-item", @mode != :live && "btn-primary"]}
        aria-current={to_string(@mode != :live)}
      >History</.link>
      <.link
        id="requests-mode-live"
        patch={path(@scope) <> "?mode=live"}
        class={["btn btn-xs join-item", @mode == :live && "btn-primary"]}
        aria-current={to_string(@mode == :live)}
      >Live</.link>
    </div>
    <%!--
      Dropped by the digest's buffer cap under sustained overload. A
      tail missing rows must say so; a complete-looking partial list is
      the rows version of rendering UNPRICED as $0.
    --%>
    <span
      :if={@mode == :live and @elided > 0}
      id="live-elided"
      class="badge badge-warning badge-sm tabular-nums"
      title="Traffic outran the live feed's buffer; this many events were skipped rather than shown late. History has every settled row."
    >
      {@elided} elided
    </span>
    <span
      :if={@mode == :live and @missed > 0}
      id="live-missed"
      class="badge badge-warning badge-sm tabular-nums"
      title="Events that arrived while the table was paused. They are not replayed; History has every settled row."
    >
      {@missed} missed while paused
    </span>
    <span :if={@mode == :live} id="live-count" class="badge badge-neutral badge-sm tabular-nums">
      {@count}
    </span>
    <button
      :if={@mode == :live}
      id="live-pause"
      class="btn btn-xs btn-ghost"
      phx-click="pause"
      aria-pressed={to_string(@paused)}
    >
      <.icon name={if @paused, do: "hero-play", else: "hero-pause"} class="size-3.5" />
      {if @paused, do: "Resume", else: "Pause"}
    </button>
    """
  end

  attr :scope, :atom, required: true, values: [:org, :mine]
  attr :mode, :atom, required: true
  attr :streams, :any, required: true
  attr :filter, Filter, required: true
  attr :dims, :list, required: true
  attr :filter_opts, :list, required: true
  attr :options, :map, required: true
  attr :via, :atom, default: nil
  attr :page, :any, default: nil
  attr :sort, :any, required: true
  attr :empty?, :boolean, default: false
  attr :count, :integer, default: 0
  attr :setup_complete?, :boolean, default: true
  attr :connect_open?, :boolean, default: false

  @doc "Live mode's table, or History's filter bar, chips, table and pager."
  @spec body(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def body(%{mode: :live} = assigns) do
    ~H"""
    <LiveMode.live_table
      requests={@streams.requests}
      count={@count}
      setup_complete?={@setup_complete?}
      connect_open?={@connect_open?}
      scope={@scope}
    />
    """
  end

  def body(assigns) do
    ~H"""
    <%!-- The lists' shared presets; a link carrying `window=all` keeps its window, checked. --%>
    <.filter_bar
      primary={[:model, :backend, :status, :outcome, :principal, :org_unit]}
      id="request-filters"
      dims={@dims}
      filter={@filter}
      opts={@filter_opts}
      options={@options}
      presets={Filters.list_presets()}
    />

    <.scope_banner
      filter={@filter}
      opts={@filter_opts}
      via={@via}
      clear={path(@scope)}
      options={@options}
    />

    <.panel>
      <.request_rows
        rows={@streams.requests}
        stream
        empty={@empty?}
        sort={@sort}
        table="requests"
        scope={@scope}
      />
      <.pager meta={@page} table="requests" />
    </.panel>
    """
  end
end
