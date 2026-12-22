defmodule IxwayWeb.SessionLive.Show do
  @moduledoc """
  One session's accretion tree, as a flame graph.

  ## Server-rendered, and not out of asceticism

  The drawing lives in `IxwayWeb.FlameGraph` — nested `<svg>` frames, no d3, no
  charting library, and the endpoint's `default-src 'self'` CSP would block one
  anyway (we found that the hard way when it silently killed the theme toggle
  for the life of the repo).

  It is also the better design here. The tree lives in Postgres with a
  materialized `sort_key`, so re-rooting is a query and only the visible frames
  are sent. A client-side library would need the whole tree in the browser —
  precisely the payload the accretion tree exists to avoid.

  ## Three ways to the same number

  A frame is hoverable, but nothing is *only* hoverable. Every frame carries
  its name and, where it fits, its token count; the hover and keyboard-focus
  readout adds provenance; and the largest frames are listed as a table
  underneath. That is not belt-and-braces — the palette's fills sit under 3:1
  against the surface (they are tuned for label contrast instead), and a
  readable label or a table is the condition on drawing them that way.

  ## Live, and the two identities a session has

  The page subscribes to both settlement (`Ixway.Observe.tail_topic/0`) and
  derivation (`Ixway.Observe.Derive.topic/0`), because the staleness banner
  below is an assertion about *both*: traffic has landed, and the tree has not
  caught up. It was previously only true as of the last page load, which makes
  a warning about lag itself lag.

  The filter is where the trap is. A session is identified two ways and the
  two events do not agree on which:

  * the tail row's `session_id` is the **asserted key** — what the client sent
    in its header, `Session.asserted_key` here;
  * the derivation event's `session_id` is the reconstructed `Session` row's
    **UUID**, `Session.id` here.

  Comparing either against the wrong one silently matches nothing, which
  degrades to exactly the pre-subscription behaviour and would pass any test
  that only asserted "a matching event updates the page".

  A matching event **re-queries** rather than folding the payload in. That is
  the opposite of the list pages, and deliberately so: this is one session's
  joined and derived state, the events are scoped to that one session, and
  they arrive at conversation pace. Folding a tail row into a flame graph
  would mean reimplementing attribution in the view.

  ## Running requests are this node's

  The in-flight marker and the timeline's pending rows are read from
  `Ixway.Gateway.InFlight.list/0`, and the page follows
  `Ixway.Gateway.InFlight.topic/0` to know when to re-read it. Both are
  node-local, so on a cluster the page draws the running requests of the node
  its socket is connected to; a turn another node is proxying appears when it
  settles, because the settlement tail does cross the cluster. That was
  already what the page drew — the re-read was always node-local — but opens
  and closes used to arrive from every node and trigger a re-query that could
  find nothing new, costing each open session page about twice the whole
  cluster's request rate. They no longer cross nodes at all.

  ## The clock

  The timeline's axis and its request rows read two ways — `elapsed`
  (the default: "four minutes in" is what a reader of one session asks) and
  `local`, wall-clock time in the reader's own zone. `local` goes through
  `IxwayWeb.TimeText.display/2`, which the browser localises and which reads
  as labelled UTC where it cannot. Nothing on a request records the zone the
  client was in when it made it, so "the session's own hours" is not a reading
  this page can offer.

  The mode is assigns rather than the URL, like density and sort: it is how
  one reader is reading the axis, not what the page is showing.
  """

  use IxwayWeb, :live_view

  import IxwayWeb.SessionLive.Show.Links,
    only: [canonical_path: 2, filter_opts: 0, filtered_path: 2, turn_path: 2]

  alias Ixway.Gateway.InFlight
  alias Ixway.MyUsage
  alias Ixway.Observe

  alias Ixway.Observe.{
    Billed,
    Composition,
    Derive,
    Ledger,
    MCPUsage,
    NetworkSpecifics,
    NetworkUsage,
    Outputs,
    SessionAgents,
    SessionInvocations,
    Sessions,
    ToolCalls,
    Tree
  }

  alias Ixway.Observe.Extract.Insights
  alias Ixway.Observe.Extract.Topics
  alias Ixway.Observe.Extract.WorkContext
  alias Ixway.Query.Filter

  alias IxwayWeb.{
    AccessPolicy,
    Breakdown,
    Drill,
    Filters,
    FlameGraph,
    Labeling,
    RequestComponents,
    SessionReplay,
    Waterfall
  }

  @root_key "0000"

  @views ~w(tree timeline billed replay)

  # `?view=path` outlived its tab. The Path tab was folded into the
  # timeline, but `/insights` links every work-product row to `?view=path`
  # and bookmarks carry it, so it stays accepted as an alias that renders the
  # merged tab and patches to the canonical URL — a bookmark heals itself.
  @aliases %{"path" => "timeline"}

  # How many request rows the table below the graphs carries.
  @rows_limit 200

  # The request filter: `/requests`' own bar and URL codec (`IxwayWeb.Filters`),
  # over the dimensions one session's rows can answer. Three of that page's
  # are left out on purpose: the two session dimensions — this page *is* one
  # session, and a second session clause could only contradict it — and the
  # window, because a session is already its own span. A link carrying any
  # of them lands under an ignored chip rather than a silent slice. The
  # session itself is the `derived_session_id` scope `load/1` puts on the
  # query, never a clause, so it cannot be removed as one; a drill to
  # `/requests` adds it as the clause that page speaks.
  #
  # `id` is the path's own param and `call` the tool-call pin, so the codec
  # leaves both to the page; `view`, `turn` and `via` it already reserves.
  @dims [
    :status,
    :backend,
    :request_class,
    :unpriced,
    :cost_usd
  ]

  @doc """
  The page's allowlist and codec options, for Ask's page context
  (`IxwayWeb.AskContext`), which reads this page's URL the way the page does.
  """
  @spec filter_spec() :: {Filters.dims(), Filters.opts()}
  def filter_spec, do: {@dims, filter_opts()}

  # What an in-flight request can already answer: it has a backend and
  # nothing else yet — no status, no class, no cost.
  @pending_answerable [:backend]

  # A conversation derives a request every few tens of milliseconds under
  # fan-out, and recomputing a two-thousand-node tree per arrival would be the
  # O(n^2)-per-session shape the throttled rebuild existed to avoid. This is a
  # trailing-edge throttle on the *reader* instead: the first event arms it and
  # everything inside the window collapses into one recompute, so the page is
  # a few hundred milliseconds behind a live session rather than fifteen
  # seconds, and the work is bounded by the window rather than by the traffic.
  @refresh_ms 400

  # Page by phase so a stretch of work stays together.
  defp default_paging, do: %{"phases" => Pagination.new(5, [5, 10, 25, 50, 100, :all])}

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    scope = socket.assigns.current_scope

    # Missing and refused leave by the same road with the same flash. A session
    # is admitted whole or not at all: for anyone not org-wide, every request
    # in it must be theirs.
    with %{} = session <- Sessions.get(id),
         {:ok, %{content?: content?}} <- AccessPolicy.admit_detail(scope, {:session, session.id}) do
      mount_admitted(socket, session, content?)
    else
      _ ->
        {path, message} =
          AccessPolicy.detail_refusal(__MODULE__, scope, {~p"/sessions", "No such session."})

        {:ok, socket |> put_flash(:error, message) |> push_navigate(to: path)}
    end
  end

  # Without a content disclosure the page is the session's metadata: its
  # requests, count and cost. Nothing derived from what was said (labels,
  # summaries, tool calls, replay) is loaded, and no event reloads it.
  defp mount_admitted(socket, session, false) do
    {:ok,
     socket
     |> assign(:page_title, "Session #{String.slice(session.id, 0, 8)}")
     |> assign(:custody, {:session, session.id})
     |> assign(:content_disclosed?, false)
     |> assign(:via, nil)
     |> assign_session(session)
     |> assign(
       :metadata_rows,
       MyUsage.session_request_rows(socket.assigns.current_scope, session.id)
     )}
  end

  defp mount_admitted(socket, session, true) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Ixway.PubSub, Observe.tail_topic())
      Phoenix.PubSub.subscribe(Ixway.PubSub, Derive.topic())
      Phoenix.PubSub.subscribe(Ixway.PubSub, InFlight.topic())
    end

    {:ok,
     socket
     |> assign(:page_title, "Session #{String.slice(session.id, 0, 8)}")
     |> assign(:custody, {:session, session.id})
     |> assign(:content_disclosed?, true)
     # What this page's links may lead to: a custody reader may open this page
     # but not every page it links (`IxwayWeb.Drill`'s `reader`).
     |> assign(:reader, AccessPolicy.link_admission(socket.assigns.current_scope))
     |> assign_session(session)
     |> assign(:view, "tree")
     |> assign(:show_session_panels?, true)
     |> assign(:refresh_pending, false)
     |> assign(:paging, default_paging())
     |> assign(:collapsed, MapSet.new(["slowest", "largest"]))
     |> assign(:summary_folded?, false)
     |> assign(:repeated_only?, false)
     |> assign(:call_inputs, %{})
     # What each opened call asked for (`NetworkSpecifics`), read when its
     # detail first opens; nil once read and found empty.
     |> assign(:call_specifics, %{})
     # The Network and MCP panels' open row: one destination or server whose
     # calls the inspector beneath the table lists. Assigns, as sorting is.
     |> assign(:network_selected, nil)
     |> assign(:network_specifics, %{})
     |> assign(:mcp_selected, nil)
     |> assign(:tool_selected, nil)
     |> assign(:expanded_buckets, MapSet.new())
     |> assign(:expanded_groups, MapSet.new())
     |> assign(:open_disclosures, MapSet.new())
     |> assign(:density, "compact")
     # How the timeline reads its axis and its request rows: elapsed
     # offsets (the default — "four minutes in" is what a reader of one
     # session asks), or the wall clock in the viewer's own zone.
     |> assign(:clock, "elapsed")
     |> assign(:path_stale?, true)
     |> assign(:roster, [])
     # Check-ins (`Insights.check_in?/1`) are set aside until asked for:
     # assigns rather than the URL, like density, because it is how one
     # reader is reading the ledger. A link to a check-in turns it on.
     |> assign(:show_check_ins?, false)
     |> assign(:include_unplaced?, false)
     |> assign(:replay_digest, nil)
     |> assign(:moment, nil)
     |> assign(:timeline_tick_armed?, false)
     |> assign(:root_key, @root_key)
     |> assign(:rows_limit, @rows_limit)
     |> assign(:dims, @dims)
     |> assign(:filter_opts, filter_opts())
     # Resolved once, never per render: the backend chips are the
     # registry's declared topology (ETS), the status and class choices
     # closed lists.
     |> assign(:options, Filters.options_for(@dims, :requests))
     # A configuration fact, read once: every "not labeled" statement on
     # the page says the same thing about why (`IxwayWeb.Labeling`).
     |> assign(:labeling, Labeling.state())
     |> assign(:window, FlameGraph.full_window())}
  end

  # The view lives in the URL so a timeline is linkable and survives a reload,
  # and the range resets across a switch: the window is a percentage of two
  # different things — attributed tokens on one tab, wall clock on the other —
  # and carrying 38%-to-62% from one to the other would silently mean something
  # else.
  @impl true
  def handle_params(params, _uri, %{assigns: %{content_disclosed?: false}} = socket),
    do:
      {:noreply,
       assign(
         socket,
         :via,
         Drill.origin(Filters.via(params), :sessions, socket.assigns.current_scope)
       )}

  def handle_params(params, _uri, socket) do
    requested = params["view"]
    view = resolve_view(params, socket.assigns.session.id)

    # Parsed as `/requests` parses it, so the same params mean the same rows
    # on both pages and a drill between them carries them unchanged.
    filter = Filters.parse(params, @dims, filter_opts())

    socket =
      if view == socket.assigns[:view] do
        socket
      else
        socket
        |> assign(:view, view)
        |> assign(:show_session_panels?, view != "replay")
        |> assign(:root_key, @root_key)
        |> assign(:window, FlameGraph.full_window())
        |> assign(:replay_digest, nil)
      end

    socket =
      socket
      |> assign(:filter, filter)
      |> assign(:any_filter?, Filters.narrowed?(filter, filter_opts()))
      |> assign(:turn, params["turn"])
      |> assign(:call, params["call"])
      |> assign(:moment, moment(params))
      |> assign(:via, Drill.origin(Filters.via(params), :sessions, socket.assigns.current_scope))
      |> load()
      |> focus_turn()
      |> focus_call()

    # The alias rewrites itself once the socket can be patched — the dead
    # render serves the merged tab under the old URL rather than bouncing.
    if is_map_key(@aliases, requested) and connected?(socket) do
      {:noreply, push_patch(socket, to: canonical_path(socket, params))}
    else
      {:noreply, socket}
    end
  end

  defp resolve_view(%{"view" => requested} = params, session_id) do
    cond do
      requested in @views -> requested
      is_map_key(@aliases, requested) -> @aliases[requested]
      true -> unaddressed_view(params, session_id)
    end
  end

  defp resolve_view(params, session_id), do: unaddressed_view(params, session_id)

  # A link that names a turn or a call belongs on the tab that shows it; one
  # that names nothing opens on the default.
  defp unaddressed_view(%{"view" => _unknown}, _session_id), do: "tree"
  defp unaddressed_view(%{"turn" => _turn}, _session_id), do: "tree"
  defp unaddressed_view(%{"call" => _call}, _session_id), do: "tree"
  defp unaddressed_view(_params, session_id), do: default_view(session_id)

  # A session with a cast opens on its Replay: the agents are the story, and
  # the flame graph is one tab away. One agent keeps the flame graph, which is
  # what a single thread is best read as.
  defp default_view(session_id) do
    if length(SessionAgents.roster(session_id)) > 1, do: "replay", else: "tree"
  end

  # The moment a link carries (`?t=134&agent=<id>`): whole seconds into the
  # session and one of its agents. Anything that does not parse is no moment,
  # never an error: the URL is whatever someone typed or pasted.
  defp moment(params) do
    t =
      case Integer.parse(to_string(params["t"])) do
        {seconds, ""} when seconds >= 0 and seconds < 31_536_000 -> seconds
        _other -> nil
      end

    agent =
      case Ecto.UUID.cast(params["agent"]) do
        {:ok, id} -> id
        :error -> nil
      end

    if t || agent, do: %{t: t, agent: agent}
  end

  @impl true
  def handle_info({:gateway_request, %{session_id: asserted}}, socket) do
    {:noreply, refresh(socket, mine?(asserted, socket.assigns.session.asserted_key))}
  end

  # Turns and labels change on derivation and on nothing else this page
  # hears, so this is the one event that stales the session path. Marked
  # whatever tab is open: a derivation seen from the flame graph is read on
  # the next visit to the timeline, not lost.
  def handle_info({:derived, %{session_id: session_id}}, socket) do
    mine? = mine?(session_id, socket.assigns.session.id)

    {:noreply,
     socket
     |> assign(:path_stale?, socket.assigns.path_stale? or mine?)
     |> then(fn socket -> if mine?, do: assign(socket, :tree_data, nil), else: socket end)
     |> refresh(mine?)}
  end

  # An open or a close changes what is running, which is the only thing the
  # in-flight marker draws. Both ride the same debounce as everything else,
  # and both are this node's own (see "Running requests are this node's").
  def handle_info({:request_started, entry}, socket) do
    {:noreply, refresh(socket, mine?(entry.session_id, socket.assigns.session.asserted_key))}
  end

  # The close carries the whole lease entry, so it names its conversation the
  # same way the open does — and a close in somebody else's session no longer
  # reloads this page, which under node-wide traffic used to converge on a
  # full re-query every few hundred milliseconds per viewer.
  def handle_info({:request_closed, %{session_id: session_id}}, socket) do
    {:noreply, refresh(socket, mine?(session_id, socket.assigns.session.asserted_key))}
  end

  # A close this node cannot attribute — an older node's bare-id shape during
  # a rolling deploy. Unattributable means unmatched, not "reload for
  # everyone": the failure mode this filter exists to prevent.
  def handle_info({:request_closed, _unattributable}, socket) do
    {:noreply, socket}
  end

  def handle_info(:timeline_tick, socket) do
    socket = assign(socket, :timeline_tick_armed?, false)

    if socket.assigns.view == "timeline" do
      # Bars only — `timeline_assigns/1` re-arms the tick for as long as
      # anything is still running.
      {:noreply, timeline_assigns(socket)}
    else
      {:noreply, socket}
    end
  end

  def handle_info(:refresh, socket) do
    socket = assign(socket, :refresh_pending, false)

    case Sessions.get(socket.assigns.session.id) do
      # Re-read for `request_count`, which the header shows and which the
      # broadcast does not carry. `root_key` is left alone: yanking a reader
      # back to the whole session because traffic landed is worse than showing
      # their zoom one window behind.
      nil -> {:noreply, socket}
      session -> {:noreply, socket |> assign_session(session) |> load()}
    end
  end

  # The session and the header's session-wide totals, read together and only
  # where the session row is: at mount and on a live refresh. A tab switch, a
  # filter or a turn pin patches the URL and moves none of them, so none of
  # them re-counts the session or re-sums its cost. The count is also the
  # denominator of "41 of 314 match", which is why it lives here rather than
  # in `load/1`.
  defp assign_session(socket, session) do
    totals = Sessions.totals(session.id)

    socket
    |> assign(:session, session)
    |> assign(:loaded_filter, nil)
    |> assign(:timeline_data, nil)
    |> assign(:replay_facts, nil)
    |> assign(:totals, totals)
    |> assign(:total_requests, totals.requests)
  end

  # A nil on either side is *not* a match. A session that never carried an
  # asserted key would otherwise claim every request that never carried one —
  # which is most of them.
  defp mine?(nil, _ours), do: false
  defp mine?(_theirs, nil), do: false
  defp mine?(theirs, ours), do: theirs == ours

  defp refresh(socket, false), do: socket

  defp refresh(socket, true) do
    if socket.assigns.refresh_pending do
      socket
    else
      Process.send_after(self(), :refresh, @refresh_ms)
      assign(socket, :refresh_pending, true)
    end
  end

  # Re-rooting resets the window. The two zooms compose arithmetically but not
  # in anyone's head: landing inside a new subtree already showing 3% of it,
  # because that is where the handles happened to be, reads as a bug.
  defp authorized_handle_event("zoom", %{"key" => key}, socket) do
    {:noreply,
     socket |> assign(:root_key, key) |> assign(:window, FlameGraph.full_window()) |> load()}
  end

  defp authorized_handle_event("include_unplaced", _params, %{assigns: %{view: "tree"}} = socket) do
    {:noreply,
     socket
     |> update(:include_unplaced?, &not/1)
     |> assign(:window, FlameGraph.full_window())
     |> load()}
  end

  defp authorized_handle_event("include_unplaced", _params, socket), do: {:noreply, socket}

  defp authorized_handle_event("window", %{"from" => from, "to" => to}, socket) do
    {:noreply, socket |> assign(:window, FlameGraph.normalize_window({from, to})) |> load()}
  end

  # Composition buckets open and close per bucket, independent of the panel's
  # own collapse.
  defp authorized_handle_event("composition_bucket", %{"bucket" => key}, socket) do
    {:noreply, update(socket, :expanded_buckets, &toggle(&1, key))}
  end

  # An MCP server's tools open under it, one level below the bucket — the
  # same idiom, so the reader learns one interaction and not two.
  defp authorized_handle_event("composition_group", %{"key" => key}, socket) do
    {:noreply, update(socket, :expanded_groups, &toggle(&1, key))}
  end

  # The waterfall's bars are clickable and nothing handled the event, so every
  # click crashed the LiveView and the page reconnected — which reads as a
  # reset rather than as an error. A request is a thing with its own page, so
  # that is where a click goes.
  defp authorized_handle_event("inspect_request", %{"id" => id}, socket) do
    {:noreply, push_navigate(socket, to: Drill.to({:request, id}, %{via: socket.assigns.via}))}
  end

  # The ledger's disclosures — a turn's serving requests, the two grouped
  # rows — open and close per key, like composition buckets. For turns the
  # set holds *exceptions* to the density: in compact every turn is closed
  # unless opened, in detailed every turn is open unless closed.
  defp authorized_handle_event("toggle_disclosure", %{"key" => key}, socket) do
    {:noreply, update(socket, :open_disclosures, &toggle(&1, key))}
  end

  # Compact is what a reader scanning for a turn wants; detailed is Path plus
  # the timing, one click away and remembered for the LiveView's life like
  # `collapsed`. Switching clears the per-turn exceptions — "open everything"
  # means everything.
  defp authorized_handle_event("density", %{"density" => density}, socket)
       when density in ~w(compact detailed) do
    {:noreply, socket |> assign(:density, density) |> assign(:open_disclosures, MapSet.new())}
  end

  # Check-ins in or out of the ledger and the band. Nothing is re-read: the
  # path is already in assigns, and only the rows drawn from it change.
  defp authorized_handle_event("check_ins", _params, socket) do
    socket =
      socket
      |> update(:show_check_ins?, &(not &1))
      |> ledger_assigns()

    {:noreply, if(socket.assigns.view == "timeline", do: timeline_assigns(socket), else: socket)}
  end

  # Assigns rather than the URL, like density and sort: it is how one reader
  # is reading the axis, not what the page is showing.
  defp authorized_handle_event("clock", %{"clock" => clock}, socket)
       when clock in ~w(elapsed local) do
    {:noreply, assign(socket, :clock, clock)}
  end

  # A band cell is a turn, and a turn's detail is its ledger row: the click
  # lands there through the URL, so the row is linkable too, and scrolls to
  # it once the patch has paged the ledger there.
  defp authorized_handle_event("focus_turn", %{"turn" => turn_id}, socket) do
    {:noreply,
     socket
     |> push_event("scroll_to", %{id: "turn-insight-#{turn_id}"})
     |> push_patch(to: turn_path(socket, turn_id))}
  end

  # Filters live in the URL, like the view does, so a narrowed session is a
  # link rather than a thing you had to click your way back to. The whole
  # form posts at once and the codec reads it as a URL would — the same
  # round trip `/requests` makes.
  defp authorized_handle_event("filter", params, socket) do
    {:noreply,
     push_patch(socket,
       to: filtered_path(socket, Filters.to_params(params, @dims, filter_opts()))
     )}
  end

  defp authorized_handle_event("clear", _params, socket) do
    {:noreply, push_patch(socket, to: filtered_path(socket, %{}))}
  end

  defp authorized_handle_event(event, params, socket) when event in ~w(paginate page_size) do
    {:noreply, update(socket, :paging, &Pagination.apply_event(&1, params))}
  end

  # Which panels a reader has folded away. Assigns rather than the URL, for the
  # same reason sorting is: it is how one person is reading the page, not what
  # the page is showing.
  defp authorized_handle_event("toggle_panel", %{"panel" => "summary"}, socket),
    do: {:noreply, update(socket, :summary_folded?, &not/1)}

  defp authorized_handle_event("toggle_panel", %{"panel" => panel}, socket) do
    collapsed = socket.assigns.collapsed

    next =
      if MapSet.member?(collapsed, panel),
        do: MapSet.delete(collapsed, panel),
        else: MapSet.put(collapsed, panel)

    {:noreply, assign(socket, :collapsed, next)}
  end

  # A call's arguments load on demand and only on a content-disclosed page
  # (the mount gate and `handle_event/3` refuse everything else). The block is
  # resolved from this session's own call row, never from the client.
  defp authorized_handle_event("toggle_call_input", %{"id" => id}, socket) when is_binary(id) do
    inputs = socket.assigns.call_inputs

    inputs =
      if Map.has_key?(inputs, id) do
        Map.delete(inputs, id)
      else
        case ToolCalls.input_excerpt(socket.assigns.session.id, id) do
          nil -> Map.put(inputs, id, :unavailable)
          excerpt -> Map.put(inputs, id, excerpt)
        end
      end

    {:noreply, assign(socket, :call_inputs, inputs)}
  end

  # A Network or MCP row opens its calls in a drawer; the open row
  # closes them. The key is matched against the session's own rows on
  # render, so a key from the client names nothing it could not already see.
  defp authorized_handle_event("select_network", %{"key" => key}, socket) when is_binary(key) do
    {:noreply,
     socket
     |> assign(tool_selected: nil, mcp_selected: nil)
     |> update(:network_selected, &if(&1 == key, do: nil, else: key))
     |> assign_network_specifics()}
  end

  defp authorized_handle_event("select_mcp", %{"key" => key}, socket) when is_binary(key),
    do:
      {:noreply,
       socket
       |> assign(tool_selected: nil, network_selected: nil, network_specifics: %{})
       |> update(:mcp_selected, &if(&1 == key, do: nil, else: key))}

  defp authorized_handle_event("select_call", %{"id" => id}, socket) when is_binary(id),
    do: {:noreply, select_call(socket, id)}

  defp authorized_handle_event("close_call", _params, socket),
    do: {:noreply, assign(socket, :tool_selected, nil)}

  defp authorized_handle_event("repeated_only", _params, socket),
    do: {:noreply, update(socket, :repeated_only?, &not/1)}

  defp authorized_handle_event("fit", _params, socket) do
    {:noreply, socket |> assign(:window, FlameGraph.full_window()) |> load()}
  end

  defp update_paging(socket, table, fun) do
    update(socket, :paging, &Map.update!(&1, table, fun))
  end

  # `?turn=`: page the ledger to the phase holding the turn and, when the
  # turn is under the grouped "not timed" row, open that row. The fragment
  # the link also carries does the scrolling; this is what makes the row it
  # names exist on the page.
  defp focus_turn(%{assigns: %{view: "timeline", turn: turn}} = socket) when is_binary(turn) do
    socket = reveal_check_in(socket, turn)
    holds? = fn phase -> Enum.any?(phase.turns, &(turn in &1.turn_ids)) end

    socket
    |> update_paging("phases", &Pagination.page_of(socket.assigns.phases, &1, holds?))
    |> open_untimed(Enum.any?(socket.assigns.untimed, &(&1.turn_id == turn)))
  end

  defp focus_turn(socket), do: socket

  # A link names a turn the reader is meant to see, so a check-in it names
  # brings the check-ins back rather than paging to a row that is not drawn.
  defp reveal_check_in(%{assigns: %{show_check_ins?: true}} = socket, _turn), do: socket

  defp reveal_check_in(socket, turn) do
    if Enum.any?(socket.assigns.path.turns, &(&1.turn_id == turn and Insights.check_in?(&1))) do
      socket |> assign(:show_check_ins?, true) |> ledger_assigns() |> timeline_assigns()
    else
      socket
    end
  end

  # Links from a turn or destination open the same inspector as a table row.
  defp focus_call(%{assigns: %{call: id, show_session_panels?: true}} = socket)
       when is_binary(id) do
    socket
    |> assign(:repeated_only?, false)
    |> update(:collapsed, &MapSet.delete(&1, "tools"))
    |> select_call(id)
  end

  defp focus_call(socket), do: assign(socket, :tool_selected, nil)

  defp select_call(socket, id) do
    if Enum.any?(socket.assigns.tool_calls, &(&1.id == id)) do
      socket
      |> assign(
        tool_selected: id,
        network_selected: nil,
        network_specifics: %{},
        mcp_selected: nil
      )
      |> load_call_specifics(id)
    else
      socket
    end
  end

  # Content is fetched only after admission and only for the selected call.
  defp load_call_specifics(%{assigns: %{session: %{id: session_id}}} = socket, id) do
    if Map.has_key?(socket.assigns.call_specifics, id) do
      socket
    else
      found = NetworkSpecifics.for_calls(session_id, [id])
      update(socket, :call_specifics, &Map.put(&1, id, found[id]))
    end
  end

  defp open_untimed(socket, false), do: socket

  defp open_untimed(socket, true),
    do: update(socket, :open_disclosures, &MapSet.put(&1, "untimed"))

  # A navigation changes the visualization or the filter. Session-wide facts
  # are re-read on a matching live refresh. Filtered rows and composition
  # are also re-read when the reader changes their selection.
  defp load(socket) do
    socket = if is_nil(socket.assigns.loaded_filter), do: shared(socket), else: socket
    socket |> filtered_data() |> load(socket.assigns.view)
  end

  defp filtered_data(%{assigns: %{loaded_filter: filter, filter: filter}} = socket), do: socket

  defp filtered_data(socket) do
    filter = socket.assigns.filter

    # One query serves all three. The table shows these rows, the timeline
    # places them, and the tree is recomputed from their attributions — so the
    # three cannot disagree about what the filter selected. The session is the
    # scope and the filter is composed onto it, exactly as `/requests`
    # composes the same filter onto the whole ledger.
    matching =
      Ledger.recent(
        derived_session_id: socket.assigns.session.id,
        filter: filter,
        limit: @rows_limit
      )

    entries = in_flight_entries(socket.assigns.session.asserted_key)

    socket
    |> assign(:in_flight, length(entries))
    |> assign(:pending, pending_rows(entries, filter))
    |> assign(:matching, matching)
    |> assign(:matching_ids, Enum.map(matching, & &1.id))
    |> assign(:loaded_filter, filter)
    |> assign(:tree_data, nil)
    |> assign(:billed, nil)
    |> assign(:billing, nil)
    |> assign_composition()
  end

  # The path is read before the bars: the band is laid from its turns on the
  # bars' axis, and the ledger beneath the waterfall is its turns in phases.
  defp load(socket, "timeline") do
    socket |> path_assigns() |> load_timeline() |> timeline_assigns()
  end

  # The HTTP render draws the replay shell. Only a connected hook can receive
  # the payload, so the initial GET leaves those reads to the socket mount.
  defp load(socket, "replay") do
    if connected?(socket),
      do: socket |> path_assigns() |> load_timeline() |> replay_assigns(),
      else: socket
  end

  # The billed view is read-time and synthetic (`Ixway.Observe.Billed`), so
  # it shares the graph machinery — layout, focus, zoom by sort key — with
  # none of the tree's cache concerns.
  defp load(socket, "billed") do
    request_ids = if socket.assigns.any_filter?, do: socket.assigns.matching_ids

    billed =
      socket.assigns.billed || Billed.tree(socket.assigns.session.id, request_ids: request_ids)

    billing =
      socket.assigns.billing ||
        Billed.summary(socket.assigns.session.id, request_ids: request_ids)

    nodes = Sessions.descendants(billed.nodes, socket.assigns.root_key)
    extent = FlameGraph.layout(nodes)
    {frames, hidden} = FlameGraph.focus(extent, socket.assigns.window)

    socket
    |> assign(:billed, billed)
    |> assign(:billing, billing)
    |> assign(:frames, frames)
    |> assign(:overview, FlameGraph.overview(extent))
    |> assign(:hidden_frames, hidden)
    |> assign(:trail, Sessions.trail(billed.nodes, socket.assigns.root_key))
    |> annotate_frames()
  end

  defp load(socket, _tree) do
    {data, request_ids} = tree_data(socket)
    all = if socket.assigns.include_unplaced?, do: data.nodes, else: Tree.conversation(data.nodes)

    root_name =
      if socket.assigns.include_unplaced?, do: "all attribution", else: "placed attribution"

    all =
      Enum.map(all, fn node ->
        if node.kind == "session", do: %{node | name: root_name}, else: node
      end)

    root_key = visible_root(all, socket.assigns.root_key)
    nodes = Sessions.descendants(all, root_key)

    # One tree walk feeds both: the selector needs the whole extent to draw a
    # thumbnail of, and the graph needs the slice of it the handles are on.
    extent = FlameGraph.layout(nodes)
    {frames, hidden} = FlameGraph.focus(extent, socket.assigns.window)

    socket
    |> assign(:frames, frames)
    |> assign(:overview, FlameGraph.overview(extent))
    # A frame thinner than its own border is noise rather than information, so
    # the layout drops it — and then says how many, because a graph that
    # quietly omits frames reads as a complete account of the session and is
    # not one. Narrowing the range is what brings them back.
    |> assign(:hidden_frames, hidden)
    |> assign(:largest, largest(nodes))
    |> assign(:trail, Sessions.trail(all, root_key))
    |> assign(:root_key, root_key)
    |> assign(:tree_data, {request_ids, data})
    |> assign(:tree_accounting, data)
    |> assign(:tree_display_total, hd(nodes).total_tokens)
    |> assign(
      :billing,
      socket.assigns.billing ||
        Billed.summary(socket.assigns.session.id, request_ids: request_ids)
    )
    |> annotate_frames()
  end

  # `session_path/1` is several joins per session — an expensive read on a
  # long session, nearly all of it `turn_spans/2`. Read it on the first
  # visit to Timeline or Replay, then after derivation in this session.
  # A settlement, an in-flight open or close, the
  # one-second tick, a range change, a filter: none of them move a turn.
  defp path_assigns(%{assigns: %{path_stale?: false}} = socket), do: socket

  defp path_assigns(socket) do
    path = Insights.session_path(socket.assigns.session.id)

    socket
    |> assign(:path, path)
    # The cast, read with the path because it moves on the same event: an
    # agent appears, or learns its parent, only when a request derives.
    |> assign(:roster, SessionAgents.roster(socket.assigns.session.id))
    |> assign(:path_stale?, false)
    |> ledger_assigns()
  end

  # The ledger's rows from the path in assigns: check-ins set aside unless the
  # reader asked for them, then phases over the turns a request placed in
  # time, each phase's repeats folded into one row. The untimed rest is one
  # grouped row at the ledger's foot rather than a trailing run of `— not
  # timed` phases. No query, so the check-in toggle re-runs only this.
  defp ledger_assigns(socket) do
    turns = socket.assigns.path.turns
    {check_ins, rest} = Enum.split_with(turns, &Insights.check_in?/1)
    visible = if socket.assigns.show_check_ins?, do: turns, else: rest
    {timed, untimed} = Enum.split_with(visible, & &1.requests)

    phases =
      timed
      |> Insights.phases()
      |> Enum.map(&Map.update!(&1, :turns, fn turns -> Insights.fold_repeats(turns) end))

    socket
    |> assign(:visible_turns, visible)
    |> assign(:check_in_count, length(check_ins))
    |> assign(:phases, phases)
    |> assign(:untimed, untimed)
  end

  # The replay's payload, pushed only when it changed: a live session refreshes
  # this tab several times a second, and an unchanged session should cost the
  # socket nothing. The digest is cleared whenever the tab is left, so a
  # remounted hook is always sent its data.
  defp replay_assigns(socket) do
    id = socket.assigns.session.id

    facts =
      socket.assigns.replay_facts ||
        %{
          routes: Sessions.routes(id),
          profiles: Sessions.output_profile(id),
          costs: Sessions.request_costs(id)
        }

    socket = assign(socket, :replay_facts, facts)

    payload =
      SessionReplay.payload(%{
        requests: socket |> timeline() |> merge_pending(socket) |> Map.fetch!(:requests),
        calls: socket.assigns.tool_calls,
        turns: socket.assigns.path.turns,
        roster: socket.assigns.roster,
        now: DateTime.utc_now(),
        routes: facts.routes,
        main_goal: main_goal(socket.assigns.summary),
        profiles: facts.profiles,
        call_labels: socket.assigns.insights.calls,
        costs: facts.costs,
        session_id: socket.assigns.session.id,
        via: socket.assigns.via
      })

    digest = :erlang.phash2(Map.delete(payload, :now_ms))

    if digest == socket.assigns.replay_digest do
      socket
    else
      # The moment rides the payload without being part of its digest: it
      # places the playhead once, when the hook mounts, and a live refresh
      # that carries the same session is not a reason to send it again.
      socket
      |> assign(:replay_digest, digest)
      |> push_event("replay_data", Map.put(payload, :moment, socket.assigns.moment))
    end
  end

  # The main agent was spawned by no call, so nothing states its brief; the
  # session's inferred purpose stands in, and the replay marks it inferred.
  defp main_goal(%{state: :labeled, insight: %{purpose: purpose}}), do: purpose
  defp main_goal(_summary), do: nil

  # Everything the timeline tab renders except the shared panels — split out
  # so the one-second tick grows in-flight bars from the last settlement
  # snapshot. New settlements and leases trigger their own refresh.
  defp timeline_assigns(socket) do
    now = DateTime.utc_now()
    timeline = socket |> timeline() |> merge_pending(socket)
    {extent, span_ms} = Waterfall.layout(timeline, now)
    {bars, hidden} = Waterfall.focus(extent, socket.assigns.window)

    bars = Enum.map(bars, &annotate_bar(&1, socket.assigns.insights.by_request))

    # The band costs no query: the path is already in assigns, and the tick
    # re-lays it against the same axis the bars moved on.
    band =
      socket.assigns.visible_turns
      |> Waterfall.turn_band(timeline, now)
      |> Waterfall.focus_band(socket.assigns.window)

    socket
    |> arm_timeline_tick(timeline)
    |> assign(:bars, bars)
    |> assign(:band, band)
    # Every placed bar by request id, window or no window: the ledger's
    # disclosures list a turn's serving requests from these, so a request
    # outside the range is still on its turn's row.
    |> assign(:bar_index, Map.new(extent, &{&1.id, &1}))
    |> assign(:outside, outside(extent, socket.assigns.path.turns))
    |> assign(:request_marks, request_marks(socket.assigns.matching))
    |> assign(:lanes, timeline.lanes)
    |> assign(:peak, timeline.peak)
    |> assign(:span_ms, span_ms)
    |> assign(:busy_ms, busy_ms(timeline.requests))
    |> assign(:overview, Waterfall.overview(extent))
    |> assign(:hidden_frames, hidden)
    |> assign(:ticks, Waterfall.ticks(span_ms, socket.assigns.window))
    # What the axis's offsets are measured from, so the clock toggle can
    # turn a tick back into a date without re-deriving the axis.
    |> assign(:axis_origin, Waterfall.origin(timeline))
    |> assign(:slowest, slowest(extent))
  end

  # Numeric flame-node caches do not retain the contributing residual rows.
  # Compute the explanation and nodes together, then reuse this snapshot for
  # display interactions. Derivation/refresh invalidates it; filters key it.
  defp tree_data(socket) do
    request_ids = if socket.assigns.any_filter?, do: socket.assigns.matching_ids

    case socket.assigns.tree_data do
      {^request_ids, data} ->
        {data, request_ids}

      _stale ->
        data = Tree.explain(socket.assigns.session.id, request_ids: request_ids)
        data = %{data | nodes: Enum.map(data.nodes, &struct(Ixway.Observe.FlameNode, &1))}
        {data, request_ids}
    end
  end

  defp visible_root(nodes, key) do
    nodes
    |> Sessions.trail(key)
    |> List.last()
    |> case do
      nil -> @root_key
      node -> node.sort_key
    end
  end

  # The timeline places the same rows the table lists, one lane per agent in
  # spawn-tree order and named for its task (`SessionAgents.arrange_lanes/2`).
  defp load_timeline(%{assigns: %{timeline_data: nil}} = socket) do
    timeline =
      socket.assigns.session.id
      |> Sessions.timeline()
      |> Map.update!(:lanes, &SessionAgents.arrange_lanes(&1, socket.assigns.roster))

    assign(socket, :timeline_data, timeline)
  end

  defp load_timeline(socket), do: socket

  defp timeline(socket) do
    restrict(
      socket.assigns.timeline_data,
      socket.assigns.any_filter?,
      socket.assigns.matching_ids
    )
  end

  defp restrict(timeline, false, _ids), do: timeline

  defp restrict(timeline, true, matching_ids) do
    ids = MapSet.new(matching_ids)
    %{timeline | requests: Enum.filter(timeline.requests, &MapSet.member?(ids, &1.id))}
  end

  # In-flight requests enter the timeline as growing bars.
  # Built from the same filter-gated rows the table shows, so a filter that
  # hides a pending row from one hides it from both.
  defp merge_pending(timeline, socket) do
    pending =
      Enum.map(socket.assigns.pending, fn row ->
        %{
          id: row.id,
          agent_id: nil,
          class: "in flight",
          status: nil,
          model: row.resolved_model || row.requested_model,
          requested_at: row.requested_at,
          first_byte_at: nil,
          completed_at: nil,
          input_tokens: nil,
          output_tokens: nil,
          inflight: nil,
          pending?: true
        }
      end)

    timeline
    |> Map.put(:requests, timeline.requests ++ pending)
    |> ensure_unattributed_lane(pending)
  end

  # An in-flight request has not derived, so it belongs to no agent — which is
  # the lane `Sessions.timeline/1` already keeps for exactly that case. But
  # that lane is built from *settled* rows, so a session whose only
  # agentless request is the one still running has no such lane, and
  # `Waterfall.place/5`'s `Map.get(rows, agent_id, 0)` drew every pending bar
  # on the first agent's row, on top of its settled work.
  defp ensure_unattributed_lane(timeline, []), do: timeline

  defp ensure_unattributed_lane(timeline, pending) do
    case Enum.find_index(timeline.lanes, &is_nil(&1.id)) do
      nil ->
        Map.put(
          timeline,
          :lanes,
          timeline.lanes ++ [%{id: nil, kind: "in flight", requests: length(pending)}]
        )

      index ->
        Map.update!(timeline, :lanes, fn lanes ->
          List.update_at(lanes, index, &%{&1 | requests: &1.requests + length(pending)})
        end)
    end
  end

  # One armed timer at a time, re-armed by the reload it causes for as long
  # as anything is still running. A tick that lands after the reader left
  # the tab reloads nothing and arms nothing.
  defp arm_timeline_tick(socket, timeline) do
    if connected?(socket) and not socket.assigns.timeline_tick_armed? and
         Enum.any?(timeline.requests, & &1[:pending?]) do
      Process.send_after(self(), :timeline_tick, 1_000)
      assign(socket, :timeline_tick_armed?, true)
    else
      socket
    end
  end

  defp shared(socket) do
    # Session-wide like the tool calls, and for the same reason: an insight
    # belongs to a turn of the thread, not to one request.
    insights = Insights.for_session(socket.assigns.session.id)
    summary = Insights.session_summary(socket.assigns.session)

    # Reuse the turn labels already read for the graphs. The independently
    # consented, debounced summary may be absent or predate a later turn's
    # context. Neither condition should hide the working environment we know.
    contexts =
      WorkContext.for_session(
        get_in(summary, [:insight, Access.key(:work_context)]),
        Enum.map(insights.turns, & &1.work_context)
      )

    # What the work was about, beside (never as) its project.
    topics =
      Topics.merge(
        [
          get_in(summary, [:insight, Access.key(:topics)])
          | Enum.map(insights.turns, &Map.get(&1, :topics))
        ],
        12
      )

    socket
    |> assign(:insights, insights)
    # A settlement can change the summary from :live to :pending while the
    # page is open. A navigation within the same session cannot.
    |> assign(:summary, summary)
    |> assign(:project_contexts, WorkContext.projects(contexts))
    |> assign(:topics, topics)
    |> assign(:reconciliation, Sessions.reconciliation(socket.assigns.session.id))
    # Session-wide on purpose, filters or not: a tool call belongs to the
    # thread, not to one request, and its result rides a different request
    # than its use — slicing it by the request filter would show half a call.
    |> assign(
      :tool_calls,
      socket.assigns.session.id
      |> ToolCalls.for_session()
      |> SessionInvocations.annotate(socket.assigns.session.id)
      |> MCPUsage.annotate(socket.assigns.session.harness)
    )
    |> assign(:invocations, SessionInvocations.summary(socket.assigns.session.id))
    |> assign(:mcp, MCPUsage.session(socket.assigns.session.id))
    |> assign(:network, socket.assigns.session.id |> NetworkUsage.session() |> keyed_network())
    |> assign_network_specifics()
    # A subagent has no page of its own, so "what this spawned agent did" is
    # the first turn of its own lane — the address a call's detail links to.
    |> assign(:first_turn_by_agent, Insights.first_turn_by_agent(socket.assigns.session.id))
    |> assign_spawning_calls()
    # Outputs (ADR-0067) are session-wide for the same reason as the tool
    # calls they hang off: a commit belongs to the thread, and the push that
    # attributes it rode a different request than the commit.
    |> assign_outputs()
  end

  defp assign_composition(socket) do
    breakdown =
      [
        session_id: socket.assigns.session.id,
        request_ids: if(socket.assigns.any_filter?, do: socket.assigns.matching_ids)
      ]
      |> Composition.breakdown()
      |> with_groups()

    socket
    |> assign(:composition, breakdown)
    |> assign(
      :composition_colors,
      Breakdown.colors(Enum.map(breakdown.buckets, &{&1.key, &1.tokens}))
    )
    |> assign(:composition_rows, composition_rows(breakdown))
  end

  # The breakdown panel's rows: one per bucket, in tokens. A bucket whose
  # content was not all measured exactly is drawn as an estimate.
  defp composition_rows(%{total: 0}), do: []

  defp composition_rows(%{buckets: buckets}) do
    for bucket <- buckets do
      %{
        key: bucket.key,
        label: bucket.label,
        value: bucket.tokens,
        estimated: is_integer(bucket.exact_tokens) and bucket.exact_tokens < bucket.tokens
      }
    end
  end

  defp annotate_frames(socket) do
    insights = socket.assigns.insights
    turn_summaries = Map.new(insights.turns, &{&1.turn_id, &1.summary})

    update(
      socket,
      :frames,
      &Enum.map(&1, fn frame -> annotate_frame(frame, turn_summaries, insights.call_blocks) end)
    )
  end

  defp annotate_frame(%{ref_kind: "turn", ref_id: turn_id} = frame, turn_summaries, _blocks),
    do: put_insight(frame, turn_summaries[turn_id])

  defp annotate_frame(%{ref_kind: "block", ref_id: hash} = frame, _turns, call_blocks),
    do: put_insight(frame, call_blocks[hash])

  defp annotate_frame(frame, _turns, _blocks), do: frame

  defp annotate_bar(bar, by_request) do
    case by_request[bar.id] do
      %{summary: summary} -> put_insight(bar, summary)
      nil -> bar
    end
  end

  defp put_insight(mark, nil), do: mark
  defp put_insight(mark, summary), do: Map.put(mark, :insight, summary)

  # The requests no turn claims: the waterfall's unattributed lane counted in
  # words, split the way `Insights` splits purpose — `utility` is overhead by
  # design, the rest is `unplaced`, conversational traffic that carried no
  # boundary. A running request is neither yet and is stated by the in-flight
  # badge instead.
  defp outside(bars, turns) do
    placed = turns |> Enum.flat_map(&(&1.request_ids || [])) |> MapSet.new()

    requests =
      Enum.reject(bars, fn bar -> bar.pending? or MapSet.member?(placed, bar.id) end)

    utility = Enum.count(requests, &(&1.class == "utility"))

    %{requests: requests, utility: utility, unplaced: length(requests) - utility}
  end

  # What the ledger's request rows badge: a prefix break and a cache-miss
  # class are per request and span turns — a `system_change` in one turn
  # explains a cold cache on every request after it — and both are already
  # on the `matching` rows. A root break is every conversation's first
  # request and says nothing; a hit is the common case and says nothing.
  defp request_marks(matching) do
    for record <- matching,
        marks = Enum.reject([break_mark(record), cache_mark(record)], &is_nil/1),
        marks != [],
        into: %{},
        do: {record.id, marks}
  end

  defp break_mark(%{prefix_break: break}) when break in [nil, "root"], do: nil

  defp break_mark(%{prefix_break: break}),
    do: {"badge-warning", break, "Prefix break — the prompt prefix moved here"}

  defp cache_mark(%{cache_miss_class: class}) when class in [nil, "hit"], do: nil

  defp cache_mark(%{cache_miss_class: class}),
    do:
      {"badge-ghost", class, "Cache-miss class — what the provider's cache did with this request"}

  # Node-local, and matched on the *asserted* key because that is the only
  # identity a request has before derivation gives it one.
  defp in_flight_entries(nil), do: []

  defp in_flight_entries(asserted_key),
    do: Enum.filter(InFlight.list(), &(&1.session_id == asserted_key))

  # A running request has no status, no class and no cost, so it stays out of
  # a filter that asks about any of them rather than being guessed at — the
  # same rule `/requests` applies, for the same reason. What it can answer is
  # evaluated by the evaluator that page uses for arrivals, so the two cannot
  # disagree about what a backend clause admits.
  defp pending_rows(entries, filter) do
    if Enum.all?(Filter.fields(filter), &(&1 in @pending_answerable)) do
      entries
      |> Enum.filter(&Filter.matches?(filter, %{backend_id: &1.backend_id}))
      |> Enum.map(&RequestComponents.pending_row/1)
    else
      []
    end
  end

  # Upstream work, which is not wall clock and on a fanned-out session is
  # several times more of it.
  defp busy_ms(requests) do
    Enum.reduce(requests, 0, fn
      %{completed_at: nil}, total -> total
      r, total -> total + DateTime.diff(r.completed_at, r.requested_at, :millisecond)
    end)
  end

  # One read, two shapes: the strip counts distinct outputs by kind; the turn
  # rows want the attributions filed under their turn.
  # The spawn edge read from the *agent's* side: which call started this
  # lane. The tool-call rows already carry `spawned_agent_id`, so this is a
  # regrouping rather than a query — and it is what lets a subagent's turn
  # say who asked for it instead of only that it was one.
  defp assign_spawning_calls(socket) do
    assign(
      socket,
      :spawning_calls,
      socket.assigns.tool_calls
      |> Enum.reject(&is_nil(&1.spawned_agent_id))
      |> Map.new(&{&1.spawned_agent_id, &1})
    )
  end

  defp assign_outputs(socket) do
    rows = Outputs.for_session(socket.assigns.session.id)

    socket
    |> assign(:outputs, Enum.uniq_by(rows, & &1.id))
    |> assign(
      :outputs_by_turn,
      rows |> Enum.reject(&is_nil(&1.turn_id)) |> Enum.group_by(& &1.turn_id)
    )
    # The same rows filed the other way: a call's detail says what that call
    # produced, which is the same attribution read from the side the reader
    # is standing on.
    |> assign(
      :outputs_by_call,
      rows |> Enum.reject(&is_nil(&1.tool_call_id)) |> Enum.group_by(& &1.tool_call_id)
    )
  end

  # The table view for the timeline, and the answer to "what took so long".
  defp slowest(bars) do
    bars
    |> Enum.filter(& &1.complete?)
    |> Enum.sort_by(& &1.ms, :desc)
  end

  # The table view, and the answer to "where did the tokens actually go?" that
  # a wide shallow graph makes hard to read off. Only nodes that carry `self`
  # appear: a turn's total is its messages restated, and listing both would
  # double-count by eye.
  defp largest(nodes) do
    nodes
    |> Enum.filter(&(&1.self_tokens > 0))
    |> Enum.sort_by(& &1.self_tokens, :desc)
  end

  defp toggle(set, key) do
    if MapSet.member?(set, key), do: MapSet.delete(set, key), else: MapSet.put(set, key)
  end

  # The grouped projection, computed once per load rather than per render.
  defp with_groups(%{buckets: buckets} = breakdown) do
    %{
      breakdown
      | buckets:
          Enum.map(buckets, fn bucket ->
            groups =
              bucket.children
              |> Composition.group_children()
              |> Enum.map(&%{&1 | key: bucket.key <> "/" <> &1.key})

            Map.put(bucket, :groups, groups)
          end)
    }
  end

  # What the open destination's calls asked for, read from their retained
  # use blocks. Only on this content-disclosed page, only for the open row,
  # and again on reload so a call that arrived since is read too.
  defp assign_network_specifics(%{assigns: %{network_selected: nil}} = socket),
    do: assign(socket, :network_specifics, %{})

  defp assign_network_specifics(%{assigns: %{network_selected: key}} = socket) do
    ids =
      case Enum.find(socket.assigns.network.destinations, &(&1.key == key)) do
        %{call_ids: ids} -> ids
        nil -> []
      end

    assign(
      socket,
      :network_specifics,
      NetworkSpecifics.for_calls(socket.assigns.session.id, ids)
    )
  end

  # A destination's stable key: every field it is grouped by.
  defp keyed_network(%{destinations: destinations} = network) do
    keyed =
      Enum.map(destinations, fn d ->
        key =
          [d.category, d.host, d.port, d.scheme, d.executed_by, d.confidence, d.via]
          |> Enum.map_join("|", &to_string/1)

        Map.put(d, :key, key)
      end)

    %{network | destinations: keyed}
  end

  @impl true
  def handle_event(_event, _params, %{assigns: %{content_disclosed?: false}} = socket),
    do: {:noreply, socket}

  def handle_event(event, params, socket) do
    IxwayWeb.AccessPolicy.event(__MODULE__, event, params, socket, fn params, socket ->
      authorized_handle_event(event, params, socket)
    end)
  end

  @impl true
  defdelegate render(assigns), to: IxwayWeb.SessionLive.Show.Page
end
