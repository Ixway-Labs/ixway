defmodule IxwayWeb.SessionLive.Browser do
  @moduledoc """
  The sessions index, for both pages that draw it: `IxwayWeb.SessionLive.Index`
  (`/sessions`, the organisation's) and `IxwayWeb.Me.SessionsLive`
  (`/me/sessions`, Personal). Those two own their route, heading and admission;
  everything between the heading and the pager is here, so the two cannot drift
  into different tables.

  The scope is `:org` or `:mine` and it is the only difference in behaviour.

  ## Mine is a forced clause, not a URL

  A `:mine` page reads the same `Sessions.overview/1` through the same filter,
  with one more clause: `{:key_id, :in, key_ids}` over the viewer's personal keys
  (`Ixway.MyUsage.key_ids/1`, read at mount). It is added to a *second* filter,
  `:query_filter`, after the URL is parsed, and that is the one every read and
  every broadcast row is matched against. `:filter` stays what the URL said,
  because the bar, the chips and every link built from it encode `:filter` and
  the key list must never appear in an address. `key_id` is in no page's dims, so
  `IxwayWeb.Filters.parse/3` reads a `key_id` param as an ignored dimension and
  the URL can neither set nor remove the clause. An empty list matches nothing,
  in SQL and in memory.

  Because the filter narrows the *requests* a session is grouped over, a
  session's counts, tokens and spend are the viewer's own. Two columns are
  session-wide and not per request: `attributed` and the work-project badges
  read every turn of the session. A `:mine` row shows them only when
  `Ixway.MyUsage.wholly_mine/2` says no other key sent a request in the session.

  The dimensions a `:mine` bar offers are the ones whose values cannot name
  anyone else: no person, unit, key name, or label computed from other members'
  turns. Its model picker lists the models served on the viewer's keys.

  ## The User column is the organisation's, and is gated

  An `:org` row names the accounts whose *personal* keys sent its requests
  (`Sessions.overview/1`'s `:users`) — key custody the gateway verified, never
  the user id a client asserted. Service, legacy and keyless traffic has no
  user and renders a muted `—`. Admission to the page already requires
  `people_read`; on top of that the individual-level gate
  (`Ixway.Org.Gate.person_refusal/1`) is read at mount, and when it withholds
  people the emails are never loaded: the column says *withheld* and why,
  rather than disappearing. A `:mine` page has no User column — every row
  there is the viewer's own keys.

  The organisation's Person column resolves current identity claims, including
  service-key traffic, independently of User custody. The same individual-level
  gate controls names; purpose and work-context prose beside attributed people
  additionally require `Gate.prose/2`. Personal has neither identity column.

  Staying current (the fold, the reconcile) is described on
  `IxwayWeb.SessionLive.Index`.
  """

  use IxwayWeb, :html

  import IxwayWeb.FilterComponents
  import Phoenix.LiveView, only: [connected?: 1, push_patch: 2]

  alias Ixway.MyUsage
  alias Ixway.Observe.{Derive, Sessions, TailDigest}
  alias Ixway.Observe.Extract.Eligibility
  alias Ixway.Org.Gate
  alias Ixway.Query.Filter

  alias IxwayWeb.{
    AccessPolicy,
    Drill,
    Filters,
    ListState,
    PersonProse,
    ScopeLine,
    Terms,
    TimeText
  }

  alias IxwayWeb.Me.Shared

  @type scope :: :org | :mine

  @sessions_limit 200

  @org_dims [
              :window,
              :key,
              :model,
              :backend,
              :request_class,
              :housekeeping_only,
              :archetype,
              :outcome,
              :user,
              :org_unit,
              :principal,
              :activity,
              :domain,
              :keyword,
              :tool,
              :kind,
              :cluster,
              :recurrence,
              :harness
            ] ++ [:work_repository]

  @mine_dims [
    :window,
    :model,
    :backend,
    :request_class,
    :housekeeping_only,
    :archetype,
    :outcome,
    :harness,
    :work_repository
  ]

  # Option lists a `:mine` bar reads from the viewer's own traffic: the
  # organisation's lists would name other people's models and repositories.
  @own_options [:model, :work_repository]

  # Newest activity first, which is the question this page opens on.
  @default_sort {:last_at, :desc}

  # One re-query per window per viewer, however fast requests settle. The
  # query is a 7-day GROUP BY; the fold already shows a new conversation
  # at once, so this only restores what arithmetic cannot.
  @reconcile_ms 10_000

  @doc "The allowlist a page of this scope reads its URL by."
  @spec dims(scope :: scope()) :: Filters.dims()
  def dims(:org), do: @org_dims
  def dims(:mine), do: @mine_dims

  # The default chips hide ixway's own traffic and sessions of housekeeping
  # alone; a function rather than an attribute because the class list
  # is the classifier's, read at runtime.
  @doc "The codec options, the same on both pages."
  @spec filter_opts() :: Filters.opts()
  def filter_opts do
    [
      entity: :sessions,
      default_window: :week,
      defaults: [
        {:request_class, :nin, Eligibility.self_traffic_classes()},
        {:housekeeping_only, :eq, false}
      ]
    ]
  end

  @doc "The page's own path, which every patch and every chip is relative to."
  @spec path(scope :: scope()) :: String.t()
  def path(:org), do: ~p"/sessions"
  def path(:mine), do: ~p"/me/sessions"

  ## State

  @doc "Subscribes, and sets the assigns the page starts from."
  @spec init(socket :: Phoenix.LiveView.Socket.t(), scope :: scope()) ::
          Phoenix.LiveView.Socket.t()
  def init(socket, scope) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Ixway.PubSub, TailDigest.topic())
      Phoenix.PubSub.subscribe(Ixway.PubSub, Derive.topic())
    end

    socket
    |> assign(:viewing, scope)
    |> assign(:sessions_limit, @sessions_limit)
    |> assign(:reconcile_pending, false)
    |> assign(:read_at, nil)
    |> assign(:sort, @default_sort)
    |> assign(:paging, Pagination.new())
    |> assign_dims(scope)
    |> assign(:filter_opts, filter_opts())
    |> assign(:presets, Filters.list_presets())
    |> assign_custody()
    |> assign_link_admission()
    |> assign_people()
    |> assign(:can_change_narratives, PersonProse.can_change?(socket.assigns[:current_scope]))
    |> assign_options()
  end

  # `:shown`, `{:withheld, refusal}` (the individual-level gate), or `:none`
  # for a page with no User column at all.
  defp assign_people(%{assigns: %{viewing: :org}} = socket) do
    people =
      case Gate.person_refusal(Gate.settings()) do
        nil -> :shown
        refusal -> {:withheld, refusal}
      end

    assign(socket, :people, people)
  end

  defp assign_people(socket), do: assign(socket, :people, :none)

  defp assign_custody(%{assigns: %{viewing: :mine, current_scope: caller}} = socket),
    do: assign(socket, :key_ids, MyUsage.key_ids(caller))

  defp assign_custody(socket), do: assign(socket, :key_ids, nil)

  # A row links only where its reader is admitted: a session's page by the
  # page's own custody decision (`:admitted`, read in `load/1`), any other page
  # by its own gate (`IxwayWeb.Drill`'s `reader`), and Connect by the gate its
  # navigation uses. Personal's ledger is the reader's own and always open.
  defp assign_link_admission(%{assigns: %{viewing: :mine, current_scope: caller}} = socket),
    do: assign(socket, reader: AccessPolicy.link_admission(caller), connect_open?: false)

  defp assign_link_admission(%{assigns: %{current_scope: caller}} = socket) do
    assign(socket,
      reader: AccessPolicy.link_admission(caller),
      connect_open?: AccessPolicy.discoverable?(IxwayWeb.HarnessLive, caller)
    )
  end

  # An organisation reader's allowlist is narrowed to their disclosure: the
  # repository is work context and needs content access
  # (`Filters.reader_dims/3`). `Filters.assign_reader_dims/3` builds the
  # options with it; `load/1` adds the repository's, when it is offered.
  defp assign_dims(socket, :org),
    do: Filters.assign_reader_dims(socket, dims(:org), :sessions)

  defp assign_dims(socket, :mine), do: assign(socket, :dims, dims(:mine))

  defp assign_options(%{assigns: %{viewing: :org}} = socket), do: socket

  # `Filters.options/1` lists the models the whole organisation used; the
  # viewer's picker lists theirs.
  defp assign_options(%{assigns: %{viewing: :mine, dims: dims, key_ids: key_ids}} = socket) do
    since = DateTime.add(DateTime.utc_now(), -30, :day)

    options =
      (dims -- @own_options)
      |> Filters.options_for(:sessions)
      |> Map.put(:model, MyUsage.models(key_ids, since))

    assign(socket, :options, options)
  end

  @doc """
  Reads the URL into the filter, the sort and the page, and loads the sessions
  the filter selects.

  Sort and page are in the URL (`IxwayWeb.ListState`) so that Back, a reload
  or an origin link returns the reader to the rows they left. Sorting happens
  at render, so a patch that changes only those re-reads nothing unless it
  brings the reader back to the newest-first first page (`catch_up/1`).
  """
  @spec params(socket :: Phoenix.LiveView.Socket.t(), params :: map()) ::
          Phoenix.LiveView.Socket.t()
  def params(socket, params) do
    base = ListState.base(params)

    {sort, paging} =
      ListState.parse(params, sort_fields(socket.assigns), @default_sort, Pagination.new())

    dims = socket.assigns.dims
    socket = socket |> assign(sort: sort, paging: paging) |> refresh_dims()

    if socket.assigns[:url_params] == base and socket.assigns.dims == dims do
      catch_up(socket)
    else
      filter = Filters.parse(params, socket.assigns.dims, filter_opts())

      socket
      |> assign(:url_params, base)
      |> assign(:filter, filter)
      |> assign(:query_filter, query_filter(socket, filter))
      |> assign(:via, via(socket.assigns.viewing, params))
      |> load()
    end
  end

  # Re-read at every address, so a withdrawn grant closes the dimension at the
  # next patch. Free when the disclosure has not changed.
  defp refresh_dims(%{assigns: %{viewing: :org}} = socket), do: assign_dims(socket, :org)
  defp refresh_dims(socket), do: socket

  defp sort_fields(assigns),
    do: Enum.map(session_columns(assigns), fn {_label, field, _align, _hint} -> field end)

  # The page's own address with the list state replaced; the filter, `via`
  # and any param the codec ignored ride along as the URL had them.
  defp patch_list(socket, sort, paging) do
    params =
      Map.merge(
        socket.assigns.url_params,
        ListState.encode(sort, paging, {@default_sort, Pagination.new()})
      )

    push_patch(socket, to: ListState.path(path(socket.assigns.viewing), params))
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

  defp load(socket) do
    sessions = load_sessions(socket)
    refs = for %{derived?: true, id: id} <- sessions, do: {:session, id}

    socket
    |> assign_repository_options()
    |> assign(:sessions, sessions)
    |> assign(:read_at, DateTime.utc_now())
    |> assign(:admitted, AccessPolicy.admitted_details(socket.assigns.current_scope, refs))
  end

  # Only where the repository is offered: an organisation reader without
  # content access neither lists nor filters by it.
  defp assign_repository_options(%{assigns: %{dims: dims}} = socket) do
    if :work_repository in dims do
      repositories =
        Filters.session_work_context_options(:work_repository, socket.assigns.query_filter)

      assign(socket, :options, Map.put(socket.assigns.options, :work_repository, repositories))
    else
      socket
    end
  end

  # `Sessions.overview/1` normalises its token columns to integers, so the fold
  # below can add to them directly.
  defp load_sessions(%{assigns: %{query_filter: filter, viewing: viewing} = assigns}) do
    gate = Gate.settings()
    people? = viewing == :org and Gate.persons_allowed?(gate)

    rows =
      Sessions.overview(
        limit: @sessions_limit,
        filter: filter,
        users: assigns.people == :shown,
        people: people?
      )

    rows = Enum.map(rows, &gate_person_prose(&1, gate))
    rows = if :work_repository in assigns.dims, do: rows, else: withhold_work_context(rows)
    if viewing == :mine, do: session_wide_only_when_mine(rows, assigns.key_ids), else: rows
  end

  # The work-context badges name each repository the session touched.
  defp withhold_work_context(rows), do: Enum.map(rows, &Map.put(&1, :work_context, nil))

  defp gate_person_prose(%{people: [_ | _]} = row, gate) do
    row
    |> Map.put(:purpose_withheld?, Gate.prose_withheld?(gate, row.purpose))
    |> Map.update!(:purpose, &Gate.prose(gate, &1))
    |> Map.update!(:work_context, fn context -> if gate.narratives, do: context end)
  end

  defp gate_person_prose(row, _gate), do: row

  # `attributed` and the work-project badges describe the whole session. Where
  # another member sent a request in it they are not the viewer's to read.
  defp session_wide_only_when_mine(rows, key_ids) do
    ids = for %{derived?: true, id: id} <- rows, do: id
    wholly_mine = MyUsage.wholly_mine(key_ids, ids)

    Enum.map(rows, fn row ->
      if row.derived? and MapSet.member?(wholly_mine, row.id),
        do: row,
        else: row |> Map.put(:attributed, nil) |> Map.put(:work_context, nil)
    end)
  end

  ## Messages

  @doc "A digest folds its settled rows in and arms a reconcile for the rest."
  @spec digest(socket :: Phoenix.LiveView.Socket.t(), digest :: map()) ::
          Phoenix.LiveView.Socket.t()
  def digest(socket, digest) do
    rows = Enum.map(digest.rows, &with_housekeeping(&1, socket.assigns.sessions))

    socket
    |> fold_rows(showable(rows, socket.assigns.query_filter))
    |> heal_dropped(digest.dropped)
  end

  @doc "A derivation arms the same re-query on its own throttle."
  @spec derived(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def derived(socket), do: schedule(socket)

  @doc "The throttled re-query, with the filter still in assigns."
  @spec reconcile(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def reconcile(socket), do: socket |> assign(:reconcile_pending, false) |> load()

  ## Events

  @doc "The page's read events."
  @spec event(event :: String.t(), params :: map(), socket :: Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  # A new filter keeps the reader's order and page size; it starts them on
  # page one, because a narrower filter has fewer pages than they may be on.
  def event("filter", params, socket) do
    to =
      params
      |> Filters.to_params(socket.assigns.dims, filter_opts())
      |> Map.merge(
        ListState.encode(
          socket.assigns.sort,
          Pagination.to_page(socket.assigns.paging, 1),
          {@default_sort, Pagination.new()}
        )
      )

    {:noreply, push_patch(socket, to: ListState.path(path(socket.assigns.viewing), to))}
  end

  def event("clear", _params, socket),
    do: {:noreply, push_patch(socket, to: path(socket.assigns.viewing))}

  def event("sort", %{"field" => field}, socket) do
    field = socket.assigns |> sort_fields() |> Enum.find(:last_at, &(Atom.to_string(&1) == field))

    # Page 4 of "by cost" is not page 4 of "by last activity": the rows a
    # reader just asked to see first are on page 1 of the order they chose.
    {:noreply,
     patch_list(
       socket,
       next_sort(socket.assigns.sort, field, natural(field)),
       Pagination.to_page(socket.assigns.paging, 1)
     )}
  end

  def event("paginate", %{"page" => page}, socket) do
    {:noreply,
     patch_list(socket, socket.assigns.sort, Pagination.to_page(socket.assigns.paging, page))}
  end

  def event("page_size", %{"per_page" => per_page}, socket) do
    {:noreply,
     patch_list(socket, socket.assigns.sort, Pagination.resize(socket.assigns.paging, per_page))}
  end

  # Names read ascending; everything else is a "which is biggest / most recent"
  # question and opens descending.
  defp natural(:asserted_key), do: :asc
  defp natural(:users), do: :asc
  defp natural(:people), do: :asc
  defp natural(_field), do: :desc

  # The comparable behind a column. Sorting happens at render rather than in
  # the query, so the fold keeps the row *set* current and the reader decides
  # the order — a settling request must not jump to the top of a table sorted
  # by cost.
  defp session_key(row, :asserted_key), do: row.asserted_key
  defp session_key(row, :last_at), do: row.last_at && DateTime.to_unix(row.last_at, :microsecond)
  defp session_key(row, :cost_usd), do: row.cost_usd && Decimal.to_float(row.cost_usd)

  # By the first email, and a session with no user (or a withheld one) sorts
  # last whichever way the column runs — absence is not a name.
  defp session_key(%{users: [%{email: email} | _]}, :users), do: email
  defp session_key(_row, :users), do: nil
  defp session_key(%{people: [%{display_name: name} | _]}, :people), do: name
  defp session_key(_row, :people), do: nil
  defp session_key(row, field), do: Map.get(row, field)

  # Trailing-edge throttle: the first event after a reconcile arms a timer and
  # every event inside that window folds into it.
  defp schedule(socket) do
    cond do
      socket.assigns.reconcile_pending ->
        socket

      # Off the newest-first first page a new conversation changes nothing on
      # screen, so it is not worth the GROUP BY; `catch_up/1` reads when the
      # reader comes back.
      not newest_first_page?(socket) ->
        socket

      true ->
        Process.send_after(self(), :reconcile, @reconcile_ms)
        assign(socket, :reconcile_pending, true)
    end
  end

  defp newest_first_page?(%{assigns: %{sort: sort, paging: %{page: page}}}),
    do: sort == @default_sort and page == 1

  # Returning to the view that follows new sessions: whatever was skipped
  # while away is read now.
  defp catch_up(socket) do
    if newest_first_page?(socket), do: load(socket), else: socket
  end

  # The fold must exclude what the query excludes, or the two disagree and the
  # reader watches the difference (see `IxwayWeb.SessionLive.Index`). On a
  # `:mine` page the filter carries the key clause, and a broadcast row with no
  # `virtual_key_id` cannot satisfy it.
  defp showable(rows, filter), do: Enum.filter(rows, &Filter.matches?(filter, &1))

  # `housekeeping_only` is the session's, and a broadcast row carries only
  # its own class, so the row is given its session's answer before matching,
  # as `/requests` puts `outcome` on a row: anything but housekeeping makes
  # the session more than that, and a housekeeping request takes the answer
  # of the row it would fold into. Housekeeping for a session not on the page
  # reads as housekeeping alone, so the default chip keeps a stray title call
  # or probe from opening a row the reconcile would then delete. A peer on an
  # older build sends no class; that reads as more than housekeeping, as it
  # reads as "not extraction" for the extraction chip.
  defp with_housekeeping(row, sessions) do
    housekeeping? = Sessions.housekeeping_class?(Map.get(row, :request_class))
    Map.put(row, :housekeeping_only, housekeeping? and listed_housekeeping?(sessions, row))
  end

  defp listed_housekeeping?(sessions, %{session_id: key}) when is_binary(key) do
    case Enum.find(sessions, &(&1.asserted_key == key)) do
      nil -> true
      session -> session.housekeeping_only == true
    end
  end

  defp listed_housekeeping?(_sessions, _row), do: true

  # A digest with no settled rows (in-flight churn only) folds nothing and
  # must not arm a re-query either — that would re-couple the query rate to
  # traffic that cannot change this table.
  defp fold_rows(socket, []), do: socket

  defp fold_rows(socket, rows) do
    socket
    |> assign(:sessions, Enum.reduce(rows, socket.assigns.sessions, &fold(&2, &1)))
    |> schedule()
  end

  # Rows the digest elided under overload never reach the fold, so their
  # arithmetic is missing from the table. The reconcile re-groups the ledger,
  # which has every one of them — arming it converts "silently short" into
  # "a couple of seconds behind".
  defp heal_dropped(socket, 0), do: socket
  defp heal_dropped(socket, _dropped), do: schedule(socket)

  # A request that asserted no session id cannot be matched to a row: most
  # requests broadcast `nil`, and a conversation whose own key is `nil` would
  # otherwise claim every one of them. Those rows advance on the reconcile.
  defp fold(sessions, %{session_id: nil}), do: sessions

  defp fold(sessions, row) do
    {matching, others} = Enum.split_with(sessions, &(&1.asserted_key == row.session_id))

    folded =
      case matching do
        [session] -> merge(session, row)
        [] -> opened(row)
      end

    # Most recently active first, capped where the query caps: a session that
    # just took a request is by definition the newest, and the row falling off
    # the end is the one the re-grouped query would also have dropped.
    Enum.take([folded | others], @sessions_limit)
  end

  # `models`, `agents`, `attributed` and `users` are intentionally absent: see the
  # moduledoc of `IxwayWeb.SessionLive.Index`. They are restored by the
  # throttled reconcile, not guessed at.
  defp merge(session, row) do
    %{
      session
      | requests: session.requests + 1,
        housekeeping_only: session.housekeeping_only == true and row.housekeeping_only == true,
        last_at: latest(session.last_at, row.requested_at),
        cost_usd: add_cost(session.cost_usd, row.cost_usd),
        unpriced: session.unpriced + if(row.unpriced, do: 1, else: 0),
        input_tokens: add(session.input_tokens, input_of(row)),
        output_tokens: add(session.output_tokens, row.output_tokens)
    }
  end

  # A conversation nobody has derived yet, which is what every conversation is
  # for the first few seconds of its life.
  defp opened(row) do
    %{
      id: nil,
      asserted_key: row.session_id,
      derived?: false,
      housekeeping_only: row.housekeeping_only,
      attributed: nil,
      users: nil,
      people: nil,
      requests: 1,
      agents: 0,
      models: if(row.resolved_model, do: 1, else: 0),
      last_at: row.requested_at,
      cost_usd: add_cost(nil, row.cost_usd),
      unpriced: if(row.unpriced, do: 1, else: 0),
      input_tokens: input_of(row),
      output_tokens: row.output_tokens
    }
  end

  # Input is total input — cache reads and writes included — which is what
  # `Sessions.overview/1` sums. A tail row states that as `total_input_tokens`
  # when it carries it; its `input_tokens` is the provider's raw meter, which
  # under Anthropic's accounting is only the uncached remainder. A row without
  # the total folds the raw meter, and the reconcile this fold arms replaces
  # the figure with the query's.
  defp input_of(%{total_input_tokens: total}) when is_integer(total), do: total
  defp input_of(row), do: row.input_tokens

  defp latest(nil, at), do: at
  defp latest(at, nil), do: at
  defp latest(a, b), do: if(DateTime.compare(b, a) == :gt, do: b, else: a)

  # Absence is not zero — a session with nothing reported keeps
  # rendering as unknown rather than acquiring a confident total.
  defp add(nil, nil), do: nil
  defp add(nil, b), do: b
  defp add(a, nil), do: a
  defp add(a, b), do: a + b

  # The tail carries the cost as a string so the broadcast holds no Decimal;
  # the column is summed as one.
  defp add_cost(total, nil), do: total
  defp add_cost(nil, amount), do: Decimal.new(amount)
  defp add_cost(total, amount), do: Decimal.add(total, Decimal.new(amount))

  ## Rendering

  # The cap is stated: a total that is really a limit reads as "every
  # conversation there has been".
  @doc "The heading's scope line."
  @spec scope_line(
          scope :: scope(),
          filter :: Filter.t(),
          sessions :: [map()],
          limit :: pos_integer(),
          read_at :: DateTime.t() | nil
        ) :: Phoenix.HTML.safe()
  def scope_line(scope, filter, sessions, limit, read_at \\ nil) do
    count = length(sessions)

    population =
      if count >= limit, do: "latest #{IxwayWeb.Metric.delimit(limit)}", else: {count, "session"}

    ScopeLine.read(filter, population, read_at,
      extra: [scope == :mine && "mine"],
      filtered: Filters.filtered?(filter, filter_opts())
    )
  end

  # The hint is the column's meaning, on hover: "Agents" and "Attributed"
  # are the product's own concepts, not words a reader brings with them.
  # User is the organisation page's alone; on Personal it would be the viewer
  # on every row.
  defp session_columns(%{viewing: :org}) do
    [hd(session_columns(%{})), user_column(), person_column() | tl(session_columns(%{}))]
  end

  defp session_columns(_assigns) do
    [
      {"Session", :asserted_key, "left", "The session id the client sent"},
      {"Requests", :requests, "right", "Requests recorded in this session"},
      {"Agents", :agents, "right", "The main agent plus every subagent it started"},
      {"Models", :models, "right", "Distinct models the session's requests used"},
      {"Input → Output", :input_tokens, "right",
       "Input tokens, including cache reads and writes, and output tokens, over every request"},
      {"Attributed", :attributed, "right",
       "Tokens of unique content, each piece counted once however often it was re-sent"},
      {Terms.measure(:cost), :cost_usd, "right",
       "What the session's priced requests cost, summed"},
      {Terms.measure(:last_activity), :last_at, "left", "When the session last sent a request"}
    ]
  end

  defp user_column,
    do:
      {"User", :users, "left",
       "Who owns the personal key the session's requests were sent with — not the user id a client asserts"}

  defp person_column,
    do:
      {"Person", :people, "left",
       "Who the session's identity claims attribute it to, through personal or service keys"}

  # Derived rows key on the session UUID, pending ones on the asserted key —
  # the two namespaces cannot collide, and a stable id per row is what lets a
  # test assert one row rather than a count.
  defp row_id(%{derived?: true, id: id}), do: "session-#{id}"
  defp row_id(%{asserted_key: key}), do: "pending-#{key}"

  defp drill_label(%{derived?: false}, _links), do: "Requests for this key"

  defp drill_label(row, links),
    do: if(opens_session?(row, links), do: "Open session", else: "Your requests in this session")

  # A session the reader may not open whole has no link on the organisation's
  # page; on Personal it lists the reader's own requests in it instead.
  defp row_href(:org, %{derived?: true, id: id}, links),
    do: Drill.to({:session, id}, %{via: :sessions, admitted: links.admitted})

  defp row_href(:mine, %{derived?: true, id: id}, links),
    do: Shared.session_href(id, links.admitted, :my_sessions)

  defp row_href(scope, %{asserted_key: key}, links),
    do: requests_href(scope, {:asserted_session_id, :eq, key}, false, links)

  defp opens_session?(%{derived?: true} = row, links),
    do: not is_nil(row_href(:org, row, links))

  defp opens_session?(_pending, _links), do: false

  # The unpriced requests of the conversation, by whichever identity it has.
  defp unpriced_href(scope, %{derived?: true, id: id}, links),
    do: requests_href(scope, {:session, :eq, id}, true, links)

  defp unpriced_href(scope, %{asserted_key: key}, links),
    do: requests_href(scope, {:asserted_session_id, :eq, key}, true, links)

  defp requests_href(:org, identity, unpriced?, links) do
    filter = identity_filter(identity, unpriced?)
    ctx = if unpriced?, do: %{window: :all, via: :sessions}, else: %{}
    Drill.to({:requests, filter}, Map.put(ctx, :reader, links.reader))
  end

  # Stays in Personal: the ledger there is the viewer's own.
  defp requests_href(:mine, identity, unpriced?, _links) do
    filter = identity_filter(identity, unpriced?)

    filter =
      if unpriced?, do: %{filter | time_range: %{window: :all, from: nil, to: nil}}, else: filter

    Filters.link(~p"/me/requests", filter, default_window: :week, via: :my_sessions)
  end

  # Every request of mine in the session, whatever this page's window.
  defp identity_filter(identity, unpriced?) do
    filter = Filter.new(:requests) |> Filter.put(identity)
    if unpriced?, do: Filter.put(filter, {:unpriced, :eq, true}), else: filter
  end

  attr :scope, :atom, required: true, values: [:org, :mine]
  attr :filter, Filter, required: true
  attr :dims, :list, required: true
  attr :filter_opts, :list, required: true
  attr :options, :map, required: true
  attr :presets, :list, required: true
  attr :via, :atom, default: nil
  attr :sessions, :list, required: true
  attr :paging, :map, required: true
  attr :sort, :any, required: true
  attr :people, :any, default: :none, doc: "`:shown`, `{:withheld, refusal}` or `:none`"

  attr :admitted, :any,
    required: true,
    doc: "the sessions whose page the reader may open (`AccessPolicy.admitted_details/2`)"

  attr :reader, :map, required: true, doc: "`AccessPolicy.link_admission/1`"
  attr :connect_open?, :boolean, required: true, doc: "whether Connect a harness opens"

  attr :can_change_narratives, :boolean,
    default: false,
    doc: "whether the viewer may turn on the narratives switch a withheld purpose names"

  @doc "The filter bar, the chips, the table and the pager."
  @spec body(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def body(assigns) do
    {visible, page} =
      Pagination.page(assigns.sessions, assigns.sort, &session_key/2, assigns.paging)

    assigns =
      assign(assigns,
        visible: visible,
        page: page,
        links: %{admitted: assigns.admitted, reader: assigns.reader},
        purpose_withheld?: Enum.any?(visible, &Map.get(&1, :purpose_withheld?, false))
      )

    ~H"""
    <.filter_bar
      primary={[:archetype, :outcome, :work_repository, :principal, :org_unit]}
      id="session-filters"
      dims={@dims}
      filter={@filter}
      opts={@filter_opts}
      options={@options}
      presets={Filters.presets_with(@presets, @filter)}
    />

    <%!--
      Extraction sessions are real and reachable, just not the default:
      the chip that hides them is visible and removable — a list that
      quietly drops rows is worse than one that says which it is showing.
    --%>
    <.scope_banner
      filter={@filter}
      opts={@filter_opts}
      via={@via}
      clear={path(@scope)}
      options={@options}
    />

    <.panel>
      <%!--
        Two different empties. A narrowed page that matched nothing must not
        read as a gateway nobody has used — the onboarding copy there sent a
        reader who had mistyped a filter off to reconfigure their client.
      --%>
      <div :if={@sessions == [] and Filters.narrowed?(@filter, @filter_opts)} id="sessions-no-match">
        <.empty_state reason={:filtered} title="No sessions match these filters">
          <:action>
            <.link id="sessions-no-match-clear" patch={path(@scope)} class="link link-primary">
              Clear filters
            </.link>
          </:action>
        </.empty_state>
      </div>
      <div
        :if={@sessions == [] and not Filters.narrowed?(@filter, @filter_opts)}
        id="sessions-empty"
      >
        <.empty_state
          :if={@scope == :org}
          reason={:none_yet}
          title={empty_title(@filter)}
        >
          A session appears once a client sends a conversation; no header is needed.
          <.link
            :if={@connect_open?}
            id="sessions-empty-connect"
            navigate={~p"/connect"}
            class="link"
          >Connect a client</.link>
        </.empty_state>
        <.empty_state
          :if={@scope == :mine}
          reason={:none_yet}
          title={empty_title(@filter)}
        >
          <.link navigate={~p"/me/keys"} class="link">Your keys</.link>
        </.empty_state>
      </div>

      <PersonProse.notice
        :if={@purpose_withheld?}
        id="sessions-purpose-withheld"
        what="Session purposes"
        can_change={@can_change_narratives}
        class="px-4 pt-3"
      />
      <div :if={@sessions != []} class="overflow-x-auto">
        <table id="sessions-table" data-pagination="server" class="table table-sm">
          <thead>
            <tr>
              <.sort_header
                :for={{label, field, align, hint} <- session_columns(%{viewing: @scope})}
                label={label}
                field={field}
                align={align}
                hint={hint}
                table="sessions"
                sort={@sort}
              />
              <th scope="col"><span class="sr-only">Details</span></th>
            </tr>
          </thead>
          <tbody>
            <%!--
              The row opens the conversation; the key chip is the anchor
              and the arrow says where. A pending row has no page, so its
              chip and arrow lead to the ledger narrowed to its key — a
              different offer, said by where it lands (ADR-0064).
            --%>
            <tr :for={row <- @visible} id={row_id(row)} class="hover">
              <td>
                <span class="flex items-center gap-2">
                  <.short_id
                    value={row.asserted_key}
                    length={12}
                    href={row_href(@scope, row, @links)}
                  />
                  <%!--
                    A row is one of two things and the badge is the only
                    honest way to say which: a pending row has no tree, no
                    timeline and nowhere to open.
                  --%>
                  <span
                    :if={!row.derived?}
                    class="badge badge-ghost badge-xs"
                    title="Recorded, but not analysed yet — no tree or timeline until it is, usually within seconds"
                  >
                    pending
                  </span>
                </span>

                <%!--
                  What the session was for, where the session tier has
                  written it (ADR-0034). Truncated to keep the row one line
                  and titled in full on hover — a list of opaque ids is
                  unscannable, and this is the only thing on the row that
                  says which session is which. Marked inferred, like
                  everywhere else the labeler speaks.
                --%>
                <div
                  :if={match?(%{"contexts" => [_ | _]}, row[:work_context])}
                  role="group"
                  class="mt-1 flex flex-wrap gap-1"
                  aria-label="Work projects"
                >
                  <span
                    :for={context <- Enum.take(row.work_context["contexts"], 3)}
                    class="badge badge-outline badge-xs"
                    title={
                      Enum.join(
                        Enum.reject(
                          [
                            context["repository"] ||
                              "Repository unknown; choose Unknown in Work repository",
                            context["workspace"],
                            context["source"]
                          ],
                          &is_nil/1
                        ),
                        " · "
                      )
                    }
                  >
                    {context["name"]}
                    <span :if={is_nil(context["repository"])} class="text-muted">· repo unknown</span>
                  </span>
                  <span
                    :if={length(row.work_context["contexts"]) > 3}
                    class="badge badge-ghost badge-xs"
                    title={
                      Enum.map_join(Enum.drop(row.work_context["contexts"], 3), ", ", & &1["name"])
                    }
                  >
                    +{length(row.work_context["contexts"]) - 3}
                  </span>
                </div>

                <span
                  :if={row[:purpose]}
                  id={"#{row_id(row)}-purpose"}
                  title={row[:purpose]}
                  class="mt-0.5 block max-w-md truncate text-xs text-base-content/60"
                >
                  <span class="text-base-content/30">✦</span> {row[:purpose]}
                </span>
                <span :if={row[:purpose_withheld?]} class="mt-0.5 block">
                  <PersonProse.mark id={"#{row_id(row)}-purpose-withheld"} what="purpose" />
                </span>
              </td>
              <td :if={@scope == :org} id={"#{row_id(row)}-users"}>
                <.session_users users={row.users} people={@people} />
              </td>
              <td :if={@scope == :org} id={"#{row_id(row)}-people"}>
                <.session_people people={row.people} />
              </td>
              <td
                id={"#{row_id(row)}-requests"}
                phx-hook="ValuePulse"
                class="text-right tabular-nums"
              >
                {delimit(row.requests)}
              </td>
              <td
                id={"#{row_id(row)}-agents"}
                class="text-right tabular-nums"
                title="The main agent plus every subagent it started"
              >
                {delimit(row.agents)}
              </td>
              <td id={"#{row_id(row)}-models"} phx-hook="ValuePulse" class="text-right tabular-nums">
                {delimit(row.models)}
              </td>
              <td
                id={"#{row_id(row)}-tokens"}
                phx-hook="ValuePulse"
                class="whitespace-nowrap text-right"
              >
                <.token_count count={row.input_tokens} />
                <span class="text-base-content/30">→</span>
                <.token_count count={row.output_tokens} />
              </td>
              <td id={"#{row_id(row)}-attributed"} phx-hook="ValuePulse" class="text-right">
                <.token_count count={row.attributed} />
              </td>
              <td id={"#{row_id(row)}-cost"} phx-hook="ValuePulse" class="text-right">
                <.money
                  amount={row.cost_usd}
                  unpriced_count={row.unpriced}
                  unpriced_href={unpriced_href(@scope, row, @links)}
                  unpriced_id={"#{row_id(row)}-unpriced"}
                />
              </td>
              <td
                id={"#{row_id(row)}-last-at"}
                phx-hook="ValuePulse"
                class="whitespace-nowrap font-mono text-xs text-base-content/60"
              >
                {TimeText.display(row.last_at, :short)}
              </td>
              <td class="text-right">
                <.drill
                  id={"#{row_id(row)}-drill"}
                  href={row_href(@scope, row, @links)}
                  kind={if opens_session?(row, @links), do: :detail, else: :scope}
                  label={drill_label(row, @links)}
                />
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <.pager :if={@sessions != []} meta={@page} table="sessions" />
    </.panel>
    """
  end

  attr :people, :any, required: true

  defp session_people(%{people: [_ | _]} = assigns) do
    ~H"""
    <span class="flex max-w-48 flex-wrap gap-x-1">
      <.link
        :for={person <- @people}
        navigate={Drill.to({:principal, person.id}, %{via: :sessions})}
        class="link truncate"
        title={person.display_name}
      >
        {person.display_name}
      </.link>
    </span>
    """
  end

  defp session_people(assigns) do
    ~H"""
    <span class="text-base-content/30">—</span>
    """
  end

  attr :users, :any, required: true
  attr :people, :any, required: true

  # One name on the line, the rest counted with their emails on hover, so the
  # row stays one line on a narrow screen. `nil` is a row nobody has read the
  # users of yet — a conversation the fold opened — and renders like none.
  defp session_users(%{people: {:withheld, refusal}} = assigns) do
    assigns = assign(assigns, :reason, withheld_reason(refusal))

    ~H"""
    <span class="text-base-content/30" title={@reason}>withheld</span>
    """
  end

  defp session_users(%{users: [_ | _]} = assigns) do
    ~H"""
    <span class="flex max-w-48 items-center gap-1">
      <span class="min-w-0 truncate" title={hd(@users).email}>{hd(@users).email}</span>
      <span
        :if={length(@users) > 1}
        class="badge badge-ghost badge-xs shrink-0"
        title={Enum.map_join(tl(@users), ", ", & &1.email)}
      >
        +{length(@users) - 1}
      </span>
    </span>
    """
  end

  defp session_users(assigns) do
    ~H"""
    <span
      class="text-base-content/30"
      title="No personal key: service, legacy or unauthenticated traffic, or not read yet"
    >
      —
    </span>
    """
  end

  defp withheld_reason(:individual_level_off),
    do: "People are not shown: individual level is off (insights.individual_level)"

  defp withheld_reason({:floor, floor}),
    do: "People are not shown under the aggregation floor of #{floor} (insights.min_group_size)"

  defp empty_title(filter), do: String.trim("No sessions #{Filters.window_label(filter)}")
end
