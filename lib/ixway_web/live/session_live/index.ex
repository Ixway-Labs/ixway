defmodule IxwayWeb.SessionLive.Index do
  @moduledoc """
  Every conversation, one row each.

  ## One table, because two could not be read together

  This page used to carry two. The top one grouped the ledger by the session id
  the **client asserted**; the bottom listed reconstructed `Session` rows by
  **UUID**. A conversation could be in either without being in the other — a
  client that sends no header has no asserted key at all, and a request settled
  thirty seconds ago has no reconstruction yet — so a reader comparing the two
  was comparing two populations, and nothing on the page said so.

  `Sessions.overview/1` merges them: grouped by the derived session where
  derivation has run and by the asserted key where it has not. A row says which
  it is, because only a derived row has a tree and a timeline to open.

  ## Staying current

  Two events, and the page follows both.

  **Settlements** arrive through `Ixway.Observe.TailDigest.topic/0` — the raw
  tail coalesced to at most one message per 250ms, so a viewer's fold-and-render
  rate is bounded by the clock rather than by request rate — and are folded in
  memory, keyed on the **asserted key**, which is what the tail payload carries
  and which a derived row also holds. Count, tokens, cost, unpriced tally and
  last activity are all running totals over requests, so a settled request is
  applied by arithmetic rather than by re-grouping the ledger, and a brand-new
  conversation appears the moment its first request lands. The digest's
  in-flight opens and closes are not folded — this page shows conversations,
  not relays — and a digest that *dropped* events under overload arms the
  reconcile instead: the re-query restores
  exactly what the elided arithmetic would have added.

  Three columns resist that and are why a throttled re-query still runs
  underneath. `models` and `agents` are `count(distinct …)` aggregates: knowing
  a session was at three distinct models and that a fourth request used
  `qwen3-32b` does not say whether the answer is now three or four. `attributed`
  is written by a background job over the prefix graph. So the fold advances
  none of them, and `@reconcile_ms` later one query restores them exactly. The
  alternative — querying per settled request — scales at viewers ×
  requests/second, which is precisely the load this page is under when someone
  is watching it.

  A conversation with **no asserted key** cannot be folded at all: the tail
  broadcasts `nil` for most requests, and `nil == nil` would make one anonymous
  row claim all of them. Those advance only on the reconcile.

  ## The filter is the URL

  Window, key, model, backend, class, archetype, outcome, the
  client-asserted user, the person and org unit (ADR-0065), and the
  turn-grain dimensions — a turn's activity, domain or keyword, a tool
  called, a work-product kind, a prompt cluster, a repeated opening text —
  read by `IxwayWeb.Filters` and applied by `Sessions.overview/1`; the
  turn-grain ones are `EXISTS` over the session's own rows
  (`Ixway.Query.Bindings`), so a session appears when one of its turns
  qualifies. The labeler's own sessions are hidden by a
  *default chip* (`not[class]=ixway_extraction`, and its classification
  sibling) rather than a hidden rule: one per `self`-path call means they
  outnumber conversations by an order of magnitude and bury them, and a
  list that quietly drops rows is worse than one that says which it is
  showing. The chip's ✕ brings them back.

  A second default chip, `housekeeping_only=false`, hides sessions of
  housekeeping alone: a harness naming a thread or checking a model
  sends those under an id of its own, or none, so each opens a session that
  holds no conversation. It is a session-grain clause
  (`Ixway.Observe.Sessions.housekeeping_clause/4`), not `not[class]=utility`,
  which would also strip the housekeeping out of the conversations it
  served, and it leaves ixway's own traffic to the first chip. The fold
  gives each settling row its session's answer before matching, so a stray
  title call never opens a row.

  The fold applies the same filter to each settled row through
  `Ixway.Query.Filter.matches?/2`, so it excludes what the query excludes —
  a row the tail carries no label for cannot match an archetype clause and
  waits for the reconcile — and the reconcile re-queries with the filter
  still in assigns, so a broadcast never widens a narrowed page.

  **Derivations** carry no foldable column either — `Ixway.Observe.Derive`
  announces only that some request finished deriving — so they arm the same
  re-query on their own throttle. Derivation is an Oban job that runs well
  after the response, so its events neither follow nor pace the tail\'s.

  ## Shared with Personal

  The state, the fold and the table are `IxwayWeb.SessionLive.Browser`, which
  `IxwayWeb.Me.SessionsLive` draws too with the viewer's keys forced onto the
  filter. This module is the organisation's page: its route, its heading, its
  admission and its tab strip.
  """

  use IxwayWeb, :live_view

  alias IxwayWeb.SessionLive.Browser

  @viewing :org

  @impl true
  def mount(_params, _session, socket) do
    {:ok, socket |> assign(:page_title, "Sessions") |> Browser.init(@viewing)}
  end

  @doc """
  The page's allowlist and codec options, for a reader that parses its URL
  the way it does — the tab strip, which carries into this page only what
  it reads (`IxwayWeb.Layouts.page_tabs/1`).
  """
  @spec filter_spec() :: {IxwayWeb.Filters.dims(), IxwayWeb.Filters.opts()}
  def filter_spec, do: {Browser.dims(@viewing), Browser.filter_opts()}

  @impl true
  def handle_params(params, _uri, socket), do: {:noreply, Browser.params(socket, params)}

  # One digest is one pass over the interval's settled rows and one render.
  # The digest's `started`/`closed` lists are ignored: they describe relays,
  # and this table describes conversations.
  @impl true
  def handle_info({:tail_digest, digest}, socket), do: {:noreply, Browser.digest(socket, digest)}
  def handle_info({:derived, _announcement}, socket), do: {:noreply, Browser.derived(socket)}
  def handle_info(:reconcile, socket), do: {:noreply, Browser.reconcile(socket)}

  @impl true
  def handle_event(event, params, socket) do
    IxwayWeb.AccessPolicy.event(__MODULE__, event, params, socket, fn params, socket ->
      Browser.event(event, params, socket)
    end)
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
      active={:sessions}
      filter={@filter}
    >
      <.page_heading
        title="Sessions"
        id="sessions-live"
        scope={Browser.scope_line(@viewing, @filter, @sessions, @sessions_limit, @read_at)}
        ask={%{page: "Sessions", window: IxwayWeb.Filters.window_short(@filter)}}
        current_scope={@current_scope}
        views={@saved_views}
      >
        <:info label="About sessions">
          The conversations most recently active in the window, capped at {@sessions_limit}. Open
          one for its flame graph, its timeline and its requests.
        </:info>
      </.page_heading>
      <Layouts.page_tabs active={:sessions} filter={@filter} />

      <Browser.body
        scope={@viewing}
        filter={@filter}
        dims={@dims}
        filter_opts={@filter_opts}
        options={@options}
        presets={@presets}
        via={@via}
        sessions={@sessions}
        paging={@paging}
        sort={@sort}
        admitted={@admitted}
        reader={@reader}
        connect_open?={@connect_open?}
        people={@people}
        can_change_narratives={@can_change_narratives}
      />
    </Layouts.app>
    """
  end
end
