defmodule IxwayWeb.Drill do
  @moduledoc """
  The only place a cross-view URL is built (ADR-0064).

  A drill turns *what the reader clicked* into a path: either an entity's
  own page or a dashboard narrowed to a slice. Every `~p` for a link from
  one view to another lives here, so the address of a turn, a run or a
  filtered ledger is decided once — a view that spelled one inline would be
  a second place for the address to go stale, which is how the ledger's
  `?view=path` anchor broke for turns past page one.

  ## Targets

  Entities, each an existing page or an in-page anchor on one:

      {:session, id}                         /sessions/:id
      {:session, id, turn: t}                /sessions/:id?view=timeline&turn=t#turn-insight-t
      {:session, id, call: c}                /sessions/:id?view=timeline&call=c#tool-call-c
      {:session, id, turn: t, call: c}       …&turn=t&call=c#tool-call-c
      {:session, id, view: "billed"}         /sessions/:id?view=billed
      {:request, id}                         /requests/:id
      {:application, app_id, project}        /applications/:app/runs?project=
      {:run, app_id, trace_hex, project}     /applications/:app/runs/:trace?project=
      {:backend, id}                         /fleet#backend-<id>
      {:tool, name}                          /agents/composition?tool=<name>
      {:tool, name, session: s}              …&session=s (and/or bucket=b)
      {:tool, name, %Ixway.Query.Filter{}}    …&skill=… (and other origin filters)
      {:org_unit, id}                        /workforce?org_unit=<id>
      {:principal, id}                       /workforce?principal=<id>
      {:output, id}                          /outputs/:id
      {:issue, id}                           /efficiency?issue=<id>
      {:finding, id}                         /efficiency/:id
      {:shaping_family, name}                /savings#shaping-family-<name>

  Scopes — a dashboard and a filter, encoded by `IxwayWeb.Filters`:

      {:requests, %Ixway.Query.Filter{}}     /requests?…
      {:sessions, %Ixway.Query.Filter{}}     /sessions?…
      {:turns, %Ixway.Query.Filter{}}        /turns?…
      {:outputs, %Ixway.Query.Filter{}}      /outputs?…
      {:composition, %Ixway.Query.Filter{}}  /agents/composition?…
      {:composition, %Ixway.Query.Filter{}, :activations}  …#composition-activations
      {:routing | :waste | :savings | :debt, %Ixway.Query.Filter{}}
      {:repetition, %Ixway.Query.Filter{}}   /inference-debt?method=repeats&…

  The view is a nav id from `IxwayWeb.Layouts.nav_pages/0`; the filter
  is spelled by the codec, so the target parses exactly what the origin
  wrote.

  ## Entity pages belong to no space

  A session, request, output, application run or finding is one page
  whichever space the reader found it in (ADR-0216). It opens in the space
  of the page the reader drilled from, with that page's entry lit and its
  banner leading back there, so every drill to an entity names its origin
  as `via:`. An entity page passes its own origin on to the entities it
  links, so a chain of them stays in the space it started in. `origin/3`
  is how a page decides what its origin is.

  ## Context

  A drill carries two things and nothing else: the origin's **window**,
  merged in when the target reads one and the filter names none, and the
  **origin** as `via=`, a closed enum of nav ids the target's
  `<.scope_banner>` renders as one `← Origin` link. A drill into the
  sessions or requests list may also name the order it opens in
  (`sort: {:cost_usd, :desc}`), when that order is the question it asks. Sort, page and
  expansion state are the origin's, never the target's. Where the origin
  keeps them in its own address (`IxwayWeb.ListState`), the browser points
  that link at the address the reader left (`assets/js/return_links.js`).

  ## Who is reading

  A page whose reader may not open every target it links passes the reader's
  link admission as **reader** (`IxwayWeb.AccessPolicy.link_admission/1`,
  resolved once on mount). The drill then asks the page it built the path to
  for its own decision (`IxwayWeb.AccessPolicy.opens?/2`, read from the
  router, so a target added here is judged by its page without another
  table) and returns `nil` where that page would refuse the reader. A reader
  is never offered a page that then turns them away.

  A session, output or request page admits row by row, by custody. A list
  whose reader may not open every one it shows passes the ones they may as
  **admitted** (`IxwayWeb.AccessPolicy.admitted_details/2`, the detail pages'
  own custody decision). Any other session or output then has no link
  (`nil`). With a `reader`, a session, output or request outside `admitted`
  has no link either unless the reader is org-wide.

  ## Total

  `to/2` never raises. An entity whose anchor is missing — a work product
  whose turn was nilified by reingest, a request not yet derived into a
  session — returns `nil`, and `IxwayWeb.DashboardComponents`' `short_id`,
  `stat` and `drill` render a non-link for `nil` by contract. A view that
  is not a nav id is `nil` too.
  """

  use IxwayWeb, :verified_routes

  alias Ixway.Query.Filter
  alias IxwayWeb.{AccessPolicy, Filters, Layouts}
  alias Plug.Conn.Query

  @type id :: String.t() | nil

  @type entity ::
          {:session, id()}
          | {:session, id(), [view: String.t(), turn: id(), call: id()]}
          | {:request, id()}
          | {:application, app_id :: id(), project :: id()}
          | {:run, app_id :: id(), trace_hex :: id(), project :: id()}
          | {:backend, id()}
          | {:batch, id()}
          | {:batch, id(), map()}
          | {:batch_collection, id()}
          | {:batch_collection, id(), map()}
          | {:workload_project, id()}
          | {:tool, id()}
          | {:tool, id(), [session: id(), bucket: String.t()]}
          | {:tool, id(), Filter.t()}
          | {:org_unit, id()}
          | {:principal, id()}
          | {:output, id()}
          | {:issue, id()}
          | {:finding, id()}
          | {:shaping_family, id()}

  @type scope :: {view :: atom(), Filter.t()} | {:composition, Filter.t(), :activations}

  @type ctx :: %{
          optional(:window) =>
            Filter.window() | Filter.time_range() | %{from: DateTime.t(), to: DateTime.t()} | nil,
          optional(:via) => atom() | nil,
          optional(:sort) => {atom(), :asc | :desc},
          optional(:admitted) => :all | MapSet.t(),
          optional(:reader) => map() | nil,
          # Set by `linker/1`: the `via` origin resolved once for a batch.
          optional(:via_param) => String.t() | nil
        }

  @doc "Builds links for a batch of targets with one navigation origin lookup."
  @spec linker(ctx :: ctx()) :: (entity() | scope() -> String.t() | nil)
  def linker(ctx) do
    ctx = Map.put(ctx, :via_param, via_param(ctx[:via]))
    &to(&1, ctx)
  end

  # The dashboards that read a time range from their URL today. A window is
  # merged into a drill only for these: a page that ignores `window=` would
  # show the whole population under a link that claims a slice.
  @windowed [
    :requests,
    :sessions,
    :turns,
    :composition,
    :routing,
    :waste,
    :savings,
    :debt,
    :workforce,
    :outputs
  ]

  @doc """
  The path for a target, or `nil` when the target has no anchor to land on or
  its page would refuse the `reader` (see "Who is reading").
  """
  @spec to(target :: entity() | scope(), ctx :: ctx()) :: String.t() | nil
  def to(target, ctx \\ %{}) do
    with true <- admitted?(target, ctx),
         path when is_binary(path) <- build(target, ctx),
         true <- opens?(target, path, ctx) do
      path
    else
      _refused_or_unanchored -> nil
    end
  end

  @doc """
  Whether a hand-built in-app `path` opens for the page's `reader`
  (`IxwayWeb.AccessPolicy.opens?/2`): the same decision `to/2` makes, for a
  link that is not a drill (a Configure step, a fixed page). `nil` is no
  reader, and every path opens.
  """
  @spec opens?(path :: String.t(), reader :: map() | nil) :: boolean()
  def opens?(_path, nil), do: true
  def opens?(path, reader), do: AccessPolicy.opens?(reader, path)

  defp opens?(target, path, %{reader: %{} = reader} = ctx),
    do: AccessPolicy.opens?(reader, path) or detail_admitted?(target, ctx[:admitted])

  defp opens?(_target, _path, _no_reader), do: true

  # A custody detail page admits by the row: the list's admitted set says so.
  defp detail_admitted?({:session, id, _opts}, admitted),
    do: detail_admitted?({:session, id}, admitted)

  defp detail_admitted?({kind, _id}, :all) when kind in [:session, :output, :request], do: true

  defp detail_admitted?({kind, _id} = ref, %MapSet{} = admitted)
       when kind in [:session, :output, :request],
       do: MapSet.member?(admitted, ref)

  defp detail_admitted?(_target, _admitted), do: false

  defp admitted?({:session, id, _opts}, ctx), do: admitted?({:session, id}, ctx)

  defp admitted?({kind, _id} = ref, %{admitted: %MapSet{} = admitted})
       when kind in [:session, :output],
       do: MapSet.member?(admitted, ref)

  defp admitted?(_target, _ctx), do: true

  defp build({:session, id}, ctx), do: build({:session, id, []}, ctx)

  defp build({:session, id, opts}, ctx) when is_binary(id) and is_list(opts) do
    cond do
      # A turn, a call, or both. Both is the composition drill: the reader
      # asked what one call was doing, so they land on the turn it sat in
      # with the call's own detail open, and the fragment names the call
      # because that is the row they asked for.
      opts[:turn] || opts[:call] ->
        entity(
          ~p"/sessions/#{id}",
          %{"view" => "timeline"}
          |> put_present("turn", opts[:turn])
          |> put_present("call", opts[:call]),
          if(opts[:call], do: "tool-call-#{opts[:call]}", else: "turn-insight-#{opts[:turn]}"),
          ctx
        )

      view = opts[:view] ->
        entity(~p"/sessions/#{id}", %{"view" => view}, nil, ctx)

      true ->
        entity(~p"/sessions/#{id}", %{}, nil, ctx)
    end
  end

  defp build({:request, id}, ctx) when is_binary(id),
    do: entity(~p"/requests/#{id}", %{}, nil, ctx)

  defp build({:batch, id}, ctx), do: build({:batch, id, %{}}, ctx)

  defp build({:batch, id, filters}, ctx) when is_binary(id) and is_map(filters),
    do:
      entity(
        queue_path(ctx),
        Map.put(Map.take(filters, ~w(q lane project)), "batch", id),
        "queue-submission",
        ctx
      )

  defp build({:batch_collection, key}, ctx), do: build({:batch_collection, key, %{}}, ctx)

  defp build({:batch_collection, key, filters}, ctx) when is_binary(key) and is_map(filters),
    do:
      entity(
        queue_path(ctx),
        Map.put(Map.take(filters, ~w(q lane project)), "group", key),
        "queue-submission",
        ctx
      )

  defp build({:workload_project, id}, ctx) when is_binary(id),
    do: entity(~p"/workload", %{"project" => id}, "workload-projects", ctx)

  defp build({:application, app_id, project}, ctx) when is_binary(app_id) and is_binary(project),
    do: entity(~p"/applications/#{app_id}/runs", %{"project" => project}, nil, ctx)

  defp build({:run, app_id, trace_hex, project}, ctx)
       when is_binary(app_id) and is_binary(trace_hex) and is_binary(project),
       do:
         entity(~p"/applications/#{app_id}/runs/#{trace_hex}", %{"project" => project}, nil, ctx)

  defp build({:backend, id}, ctx) when is_binary(id) do
    case backend_anchor(id) do
      nil -> build({:requests, Filter.put(Filter.new(:requests), {:backend, :eq, id})}, ctx)
      "#" <> anchor -> entity(~p"/fleet", %{}, anchor, ctx)
    end
  end

  # The tool focus panel is the tool's page, and composition reads a window.
  # `session:` and `bucket:` narrow it to the row the reader actually
  # clicked: a definition listed under one session costs what it costs *in
  # that session*, and landing on the unscoped population answers a question
  # nobody asked. `tool` is the page's own param, not a filter dimension, so
  # it rides the path and the codec spells the rest.
  defp build({:tool, name}, ctx) when is_binary(name), do: build({:tool, name, []}, ctx)

  defp build({:tool, name, opts}, ctx) when is_binary(name) and is_list(opts) do
    filter =
      :requests
      |> Filter.new()
      |> put_eq(:session, opts[:session])
      |> put_eq(:bucket, opts[:bucket])

    build({:tool, name, filter}, ctx)
  end

  defp build({:tool, name, %Filter{} = filter}, ctx) when is_binary(name) do
    filter = merge_window(filter, :composition, ctx)
    Filters.link(~p"/agents/composition?#{[tool: name]}", filter, via: ctx[:via])
  end

  # A unit or a person is a level of the Workforce page: the page narrowed to
  # that node of the tree, so the drill carries the window like any scope.
  # `principal` also takes `Ixway.Org.unattributed_value/0`.
  defp build({:org_unit, id}, ctx) when is_binary(id),
    do: build({:workforce, Filter.put(Filter.new(:requests), {:org_unit, :eq, id})}, ctx)

  defp build({:principal, id}, ctx) when is_binary(id),
    do: build({:workforce, Filter.put(Filter.new(:requests), {:principal, :eq, id})}, ctx)

  # A durable output's own page (ADR-0067).
  defp build({:output, id}, ctx) when is_binary(id), do: entity(~p"/outputs/#{id}", %{}, nil, ctx)

  # An efficiency issue (a finding grouped with its recommendation), opened
  # in place on the findings page.
  defp build({:issue, id}, ctx) when is_binary(id),
    do: entity(~p"/efficiency", %{"issue" => id}, nil, ctx)

  # One efficiency finding (a single large tool result) on its own page.
  defp build({:finding, id}, ctx) when is_binary(id),
    do: entity(~p"/efficiency/#{id}", %{}, nil, ctx)

  # A shaping family's row in the savings statement's shaping table — what
  # the family saved, by method. Savings reads a window, so it rides along.
  defp build({:shaping_family, name}, ctx) when is_binary(name),
    do: entity(~p"/savings", put_window(%{"family" => name}, ctx), "shaping-family-#{name}", ctx)

  defp build({:composition, %Filter{} = filter, :activations}, ctx) do
    case build({:composition, filter}, ctx) do
      nil -> nil
      path -> path <> "#composition-activations"
    end
  end

  defp build({view, %Filter{} = filter}, ctx) when is_atom(view) do
    case Filters.nav_entry(own_view(view, filter, ctx)) do
      nil ->
        nil

      %{path: path} ->
        path
        |> Filters.link(merge_window(filter, view, ctx), via: ctx[:via])
        |> put_sort(view, ctx[:sort])
    end
  end

  defp build(_target_without_an_anchor, _ctx), do: nil

  @doc "The Fleet card for a currently configured backend, when it exists."
  @spec backend_anchor(id :: String.t() | nil) :: String.t() | nil
  def backend_anchor(id) do
    case Ixway.Gateway.Registry.backend(id) do
      {:ok, _backend} -> "#backend-#{id}"
      :error -> nil
    end
  end

  # The Personal page that lists the same entities as an organisation or
  # gateway index, for a reader who may open only their own.
  @own %{
    sessions: :my_sessions,
    requests: :my_requests,
    outputs: :my_outputs,
    efficiency: :my_findings
  }

  @doc """
  The nav id an entity page treats as the reader's origin: the entry it
  lights, the space it opens in, and where its banner leads back to
  (ADR-0216).

  The `via` the reader arrived with, when they may open that page or it is
  a header tool (Explore, Dashboards, Ask); otherwise the entity's own
  `index`, when they may open it; otherwise that index's Personal
  counterpart; otherwise `nil`. A pasted link therefore opens an org
  reader's session under Organization and a member's under Personal.
  """
  @spec origin(via :: atom() | nil, index :: atom(), caller :: term()) :: atom() | nil
  def origin(via, index, caller) do
    admission = AccessPolicy.nav_admission_cached(caller)
    Enum.find([via, index, @own[index]], &(&1 && openable?(admission, &1)))
  end

  # A header tool is not in the sidebar, so it is admitted by its own mount;
  # a page lit by another entry (Turns under Sessions) is as open as that
  # entry is.
  defp openable?(admission, :cfg_routing), do: AccessPolicy.nav_entry?(admission, :cfg_routing)

  defp openable?(admission, id) do
    case Layouts.space_of(id) do
      nil -> Filters.nav_entry(id) != nil
      _space -> AccessPolicy.nav_entry?(admission, Layouts.entry_lighting(id))
    end
  end

  # A list drilled from a Personal origin stays in Personal when the reader's
  # own list can say the same thing: every clause is one of its dimensions.
  # Anything more (a key, a unit) is an organisation question and goes there.
  defp own_view(view, filter, ctx) when view in [:requests, :sessions] do
    with :me <- Layouts.space_of(ctx[:via]),
         true <- Enum.all?(Filter.clauses(filter), &(elem(&1, 0) in own_dims(view))) do
      @own[view]
    else
      _not_mine -> view
    end
  end

  defp own_view(view, _filter, _ctx), do: view

  # The order a list opens in, when the drill's question is "which of these
  # is biggest" — the sessions behind a spend total, most expensive first.
  # Only the lists that read their order from the URL (`IxwayWeb.ListState`)
  # take one, and only a column they sort by; anything else is dropped rather
  # than sent as a param the target would ignore.
  @sortable %{sessions: [:cost_usd, :last_at], requests: [:cost_usd, :requested_at]}

  defp put_sort(path, view, {field, dir}) when dir in [:asc, :desc] do
    if field in Map.get(@sortable, view, []) do
      separator = if String.contains?(path, "?"), do: "&", else: "?"
      path <> separator <> Query.encode(%{"sort" => field, "dir" => dir})
    else
      path
    end
  end

  defp put_sort(path, _view, _sort), do: path

  defp own_dims(:requests), do: IxwayWeb.RequestLive.Browser.dims(:mine)
  defp own_dims(:sessions), do: IxwayWeb.SessionLive.Browser.dims(:mine)

  defp queue_path(%{via: :my_jobs}), do: ~p"/me/jobs"
  defp queue_path(%{via: :workload}), do: ~p"/workload/jobs"
  defp queue_path(_), do: ~p"/gateway/queue"

  # An entity URL: the page, its own params, an optional fragment, and the
  # origin appended so the page's banner can offer the way back.
  defp entity(path, params, fragment, ctx) do
    query = put_via(params, ctx)

    path
    |> then(&if(query == %{}, do: &1, else: &1 <> "?" <> Query.encode(query)))
    |> then(&if(is_nil(fragment), do: &1, else: &1 <> "#" <> fragment))
  end

  defp put_present(params, _key, nil), do: params
  defp put_present(params, key, value), do: Map.put(params, key, value)

  defp put_eq(filter, _field, nil), do: filter
  defp put_eq(filter, field, value), do: Filter.put(filter, {field, :eq, value})

  defp put_via(params, %{via_param: nil}), do: params
  defp put_via(params, %{via_param: via}), do: Map.put(params, "via", via)
  defp put_via(params, ctx), do: put_via(params, %{via_param: via_param(ctx[:via])})

  defp via_param(via) do
    case Filters.nav_entry(via) do
      nil -> nil
      %{id: id} -> Atom.to_string(id)
    end
  end

  defp put_window(params, ctx) do
    case time_range(ctx[:window]) do
      %{window: window} when not is_nil(window) ->
        Map.put(params, "window", Atom.to_string(window))

      _absent_or_absolute ->
        params
    end
  end

  defp merge_window(%Filter{time_range: nil} = filter, view, ctx) when view in @windowed,
    do: %{filter | time_range: time_range(ctx[:window])}

  defp merge_window(filter, _view, _ctx), do: filter

  defp time_range(nil), do: nil
  defp time_range(%{window: _} = range), do: range
  defp time_range(%{from: _} = range), do: Map.put_new(range, :window, nil)

  defp time_range(window) when is_atom(window) do
    case Filter.cast_window(window) do
      {:ok, preset} -> %{window: preset, from: nil, to: nil}
      :error -> nil
    end
  end
end
