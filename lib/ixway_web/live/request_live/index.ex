defmodule IxwayWeb.RequestLive.Index do
  @moduledoc """
  Every settled request, newest first, filterable.

  This is the ledger made browsable. Unlike the live tail it reads Postgres,
  so it survives a reconnect and reaches back past the tail's in-memory
  window.

  ## History and Live

  `?mode=live` switches the page to Live mode (`IxwayWeb.RequestLive.LiveMode`),
  which took over what Live tail did: no ledger read, an "N elided" badge,
  in-flight rows, pause and resume. History is the default and everything
  below describes it. Both modes share the one digest subscription.

  ## Live arrivals

  The page also folds settled requests in at the top as they arrive — **but
  only the ones matching the applied filters**. A filter that quietly stops
  narrowing the moment traffic starts is worse than a page that never moves:
  the reader believes they are looking at one set of rows and is shown
  another. `Ixway.Query.Filter.matches?/2` therefore evaluates the very
  filter `Ledger.recent/1` composed into SQL, against each broadcast row —
  one spec, two evaluators, held together by `Ixway.Query.FilterAgreementTest`
  rather than by a hand-kept mirror. An empty backend selection is no
  constraint, `unpriced` is a filter *value* rather than a range bound, and
  asking for a priced range excludes unpriced rows before any bound is typed.

  The filter is the URL (`IxwayWeb.Filters`): a time window, outcome,
  status, backend, key, model, class, cost, the client-asserted user, the
  asserted session id, and the person and org unit the request attributes
  to (ADR-0065, resolved at read time) have controls; the derived session,
  agent, dialect, cache-miss class, interrupted flag, ledger chain and
  prefix parent are applied when a link carries them and show as chips,
  and `errors_only=true` still reads as "status is not ok". A clause on
  the person or unit never folds an arrival in — a broadcast row carries
  no resolution — so a narrowed page is a re-query behind on those.

  Outcome is the filter that tells a policy refusal from a failure: both are
  stored as `gateway_error`, and only the recorded error's limit separates
  them (`Ixway.Observe.RequestOutcome`). A broadcast carries that error, so
  an arrival is matched with its outcome put on it first, and
  `outcome=refused` stays live like any column.

  Arrivals come from `Ixway.Observe.TailDigest.topic/0`, not the raw tail and
  in-flight topics: a digest applies a whole 250ms interval of traffic in one
  pass and one render, so a viewer costs the same at a thousand requests a
  second as at four. Within a digest, `started` is applied before `rows`
  before `closed` — the order under which per-kind
  batching cannot misorder any one request's lifecycle; see `TailDigest`.
  A digest's `dropped` count is ignored here, deliberately: this page is the
  ledger made browsable, and any row the live fold missed is one re-query
  (filter, page move, reload) away, unlike the tail, which has nothing behind
  it and discloses the gap instead.

  The fold is from the event payload alone. Re-reading Postgres per settled
  request would cost (viewers x requests/second) queries, which is precisely
  the cost the broadcast exists to avoid.

  The table is paged (LIMIT/OFFSET against the ledger), and only page one
  folds arrivals in: each row takes its request-time position and evicts from the far end so
  the page holds its size, while deeper pages are stable reads — a row
  shifting under the reader mid-scroll is worse than a page that is a moment
  behind. Re-applying a filter (or changing page) re-reads the ledger.

  ## Shared with Personal

  The state, the fold, Live mode's wiring and the table are
  `IxwayWeb.RequestLive.Browser`, which `IxwayWeb.Me.RequestsLive` draws too with
  the viewer's keys forced onto the filter. This module is the organisation's
  page: its route, its heading, its admission and its tab strip.
  """

  use IxwayWeb, :live_view

  alias IxwayWeb.RequestLive.Browser

  @viewing :org

  @doc """
  The page's allowlist and codec options, for Ask's page context
  (`IxwayWeb.AskContext`), which reads this page's URL the way the page does.
  """
  @spec filter_spec() :: {IxwayWeb.Filters.dims(), IxwayWeb.Filters.opts()}
  def filter_spec, do: {Browser.dims(@viewing), Browser.filter_opts()}

  @impl true
  def mount(_params, _session, socket) do
    {:ok, Browser.init(socket, @viewing)}
  end

  @impl true
  def handle_params(params, _uri, socket), do: {:noreply, Browser.params(socket, params)}

  @impl true
  def handle_info({:tail_digest, digest}, socket), do: {:noreply, Browser.digest(socket, digest)}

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
      active={:requests}
      filter={@filter}
    >
      <.page_heading
        title={@page_title}
        live={@mode == :live}
        id="requests-live-indicator"
        scope={
          Browser.scope_line(%{
            mode: @mode,
            scope: @viewing,
            filter: @filter,
            page: @page,
            read_at: @read_at,
            count: @count,
            paused: @paused
          })
        }
        ask={%{page: "Requests", window: Browser.ask_window(@mode, @filter)}}
        current_scope={@current_scope}
        views={@saved_views}
      >
        <:info label="About requests">
          History is the settled-request ledger, newest first; page one updates live while it is
          sorted by time. Live shows only what arrives while the page is open, plus requests in
          flight now, and reads no ledger.
        </:info>
        <:aside>
          <Browser.aside
            scope={@viewing}
            mode={@mode}
            elided={@elided}
            missed={@missed}
            count={@count}
            paused={@paused}
          />
        </:aside>
      </.page_heading>

      <Browser.body
        scope={@viewing}
        mode={@mode}
        streams={@streams}
        filter={@filter}
        dims={@dims}
        filter_opts={@filter_opts}
        options={@options}
        via={@via}
        page={@page}
        sort={@sort}
        empty?={@empty?}
        count={@count}
        setup_complete?={@setup_complete?}
        connect_open?={@connect_open?}
      />
    </Layouts.app>
    """
  end
end
