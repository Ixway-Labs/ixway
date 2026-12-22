defmodule IxwayWeb.SessionLive.Show.Page do
  @moduledoc "Session view selection, summary panels, timeline and scoped inspector layout."

  use IxwayWeb, :html

  import IxwayWeb.FilterComponents, only: [filter_bar: 1, scope_banner: 1]

  import IxwayWeb.FlameGraph
  import IxwayWeb.Waterfall
  import IxwayWeb.SessionLive.Show.Breakdowns
  import IxwayWeb.SessionLive.Show.Calls, only: [tool_call_inspector: 1, tool_calls_panel: 1]
  import IxwayWeb.SessionLive.Show.Clock
  import IxwayWeb.SessionLive.Show.Connections

  import IxwayWeb.SessionLive.Show.Links,
    only: [
      requests_href: 3,
      session_path: 3,
      session_window: 1,
      tab_path: 4,
      unpriced_href: 2,
      waste_href: 2
    ]

  import IxwayWeb.SessionLive.Show.Summary
  import IxwayWeb.SessionLive.Show.Timeline

  alias Ixway.Query.Filter

  alias IxwayWeb.{Drill, DurationText, FlameGraph, SessionReplay, Waterfall}
  alias IxwayWeb.TimeText

  defp tabs do
    [
      {"tree", "Flame graph", "hero-fire"},
      {"timeline", "Timeline", "hero-clock"},
      {"replay", "Replay", "hero-play"},
      {"billed", "Billed", "hero-banknotes"}
    ]
  end

  # The metadata-only heading's scope line: the count, grouped, and the start
  # in the reader's zone.
  defp session_scope(session) do
    assigns = %{count: session.request_count, started_at: session.started_at}

    ~H"{delimit(@count)} requests · {TimeText.display(@started_at, :second)}"
  end

  defp session_scope(session, clock, totals, via) do
    assigns = %{session: session, clock: clock, totals: totals, via: via}

    ~H"""
    {delimit(@session.request_count)} requests · started
    <span id="session-started" data-clock={@clock}>
      {stamp(@session.started_at, @clock)}
    </span>
    · <.session_cost totals={@totals} unpriced_href={unpriced_href(@session, @via)} />
    """
  end

  # Above 1.0 means requests overlapped, which on a fanned-out session is the
  # headline number.
  defp overcommit(_busy_ms, 0), do: "1.0"
  defp overcommit(busy_ms, span_ms), do: :erlang.float_to_binary(busy_ms / span_ms, decimals: 1)

  attr :totals, :map, required: true, doc: "`Ixway.Observe.Sessions.totals/1`"
  attr :unpriced_href, :string, required: true

  # The whole session's cost, in the header and so on every tab: the priced
  # total through the shared money cell, and the requests no price matched
  # counted beside it rather than summed in as free. Nothing priced is
  # UNPRICED, never $0; nothing that reported a cost at all is the dash every
  # cost cell uses for "not reported". Filters aside, like the request count
  # before it — the Billed tab restates the money for a filtered set.
  defp session_cost(assigns) do
    ~H"""
    <span id="session-cost">
      cost
      <.money
        amount={@totals.cost_usd}
        unpriced={is_nil(@totals.cost_usd) and @totals.unpriced > 0}
      />
      <span :if={@totals.unpriced > 0}>
        ·
        <.link
          id="session-cost-unpriced"
          navigate={@unpriced_href}
          class="link link-hover"
          title="No price matched these requests, so their cost is unknown rather than zero"
        >
          {delimit(@totals.unpriced)} unpriced {ngettext(
            "request",
            "requests",
            @totals.unpriced
          )}
        </.link>
        <span :if={@totals.cost_usd}>not included</span>
      </span>
    </span>
    """
  end

  # Client declarations and legacy inference are distinct evidence, neither
  # an authenticated identity. Explain the evidence on hover to keep the badge compact.
  attr :harness, :string, default: nil
  attr :source, :string, default: nil

  defp session_harness(assigns) do
    {label, hint} =
      case {assigns.harness, assigns.source} do
        # `Ixway.Observe.Harness` reports this source only for a declared,
        # known name, so its product label always exists.
        {name, "client_reported"} when is_binary(name) and name != "other" ->
          {IxwayWeb.Terms.label(:harness, name),
           "The opening request declared this harness through X-Ixway-Harness. This is client-reported, not verified identity."}

        {"codex", _} ->
          {"Codex",
           "Inferred from the opening request's Responses API format; other clients can use this format too."}

        {"claude_code", _} ->
          {"Claude Code",
           "Inferred from account or device metadata in the opening Anthropic request; the client has not explicitly identified its harness."}

        {"lemieux", "inferred"} ->
          {"Lemieux",
           "Inferred from the opening request's Lemieux-Ixway/1 user agent; the client has not explicitly declared its harness."}

        {"roo_code", "inferred"} ->
          {"Roo Code",
           "Inferred from the opening request's RooCode user agent; the client has not explicitly declared its harness."}

        {"oh_my_pi", "inferred"} ->
          {"oh-my-pi",
           "Inferred from the opening request's omp user agent; the client has not declared its harness with an accepted X-Ixway-Harness value."}

        _ ->
          {"Unknown", "The originating harness could not be identified from the opening request."}
      end

    assigns = assign(assigns, label: label, hint: hint)

    ~H"""
    <span id="session-harness" class="badge badge-outline badge-sm" title={@hint}>
      Harness: {@label}
    </span>
    """
  end

  # The project the session's work belonged to, from its labeled work
  # context, beside the harness: the first context's name and how many more,
  # all of them on hover. With one repository it opens the other sessions in
  # it. Available turn context does not wait for the session summary.
  attr :contexts, :list, required: true
  attr :via, :atom, default: nil

  defp session_project(%{contexts: contexts} = assigns) do
    repositories =
      contexts |> Enum.map(& &1["repository"]) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    assigns =
      assign(assigns,
        first: List.first(contexts),
        more: length(contexts) - 1,
        hint: Enum.map_join(contexts, "\n", &project_hint/1),
        href: project_href(repositories, assigns.via)
      )

    ~H"""
    <span
      :if={@first}
      id="session-project"
      class="inline-flex items-center gap-1 text-sm"
      title={@hint}
    >
      <.icon name="hero-folder" class="size-4 shrink-0 text-base-content/60" />
      <span class="sr-only">Project</span>
      <.link :if={@href} navigate={@href} class="link link-hover">{@first["name"]}</.link>
      <span :if={!@href}>{@first["name"]}</span>
      <span :if={@more > 0} class="text-base-content/60">+{@more}</span>
    </span>
    """
  end

  defp project_hint(context) do
    [context["name"], context["repository"], context["workspace"], context["source"]]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp project_href([repository], via) do
    Drill.to(
      {:sessions, Filter.put(Filter.new(:sessions), {:work_repository, :eq, repository})},
      %{window: :all, via: via}
    )
  end

  defp project_href(_none_or_several, _via), do: nil

  @doc "Renders the admitted session view, respecting the current disclosure and selected filters."
  @spec render(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def render(%{content_disclosed?: false} = assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:sessions}
      via={@via}
    >
      <div id="session-metadata" class="space-y-4">
        <.page_heading
          title="Session"
          scope={session_scope(@session)}
          current_scope={@current_scope}
        >
          <:info label="About this session">
            Your access shows this session's metadata only.
          </:info>
        </.page_heading>

        <p id="content-not-disclosed" class="text-sm text-base-content/60">Content not disclosed</p>

        <.panel title="Requests">
          <.metadata_requests rows={@metadata_rows} via={@via} />
        </.panel>
      </div>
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
      active={:sessions}
      via={@via}
      filter={@filter}
    >
      <%!--
        The heading claims a 20rem basis before the clock and Requests
        controls take their share, so on a phone they wrap below it instead
        of squeezing it to a sliver. Wide screens keep one row.
      --%>
      <div class="flex flex-wrap items-start justify-between gap-3">
        <div id="session-header" class="min-w-0 flex-1 basis-80">
          <%!--
            The way back is the origin the reader drilled from — the
            insights ledger, a filtered request list — and the sessions
            index when there was none (ADR-0064's entity mode).
          --%>
          <.scope_banner
            filter={Filter.new(:sessions)}
            opts={[entity: :sessions]}
            via={@via}
            clear={session_path(@session.id, %{}, @via)}
          />
          <.page_heading
            title="Session"
            class="mt-1"
            live
            id="session-live"
            scope={session_scope(@session, @clock, @totals, @via)}
          >
            <:aside>
              <span
                :if={@in_flight > 0}
                id="session-status"
                class="badge badge-success badge-soft badge-sm"
              >
                Running
              </span>
            </:aside>
          </.page_heading>
          <dl class="mt-3 grid gap-3 border-t border-base-300 pt-3 sm:grid-cols-3">
            <div id="session-client-session-id" class="min-w-0">
              <dt class="text-xs text-muted">Client session id</dt>
              <dd
                class="mt-1"
                title="The session id the client sent. This page's own id is the one in the address bar."
              >
                <.short_id value={@session.asserted_key} length={12} />
              </dd>
            </div>
            <div class="min-w-0">
              <dt class="text-xs text-muted">Harness</dt>
              <dd class="mt-1">
                <.session_harness harness={@session.harness} source={@session.harness_source} />
              </dd>
            </div>
            <div :if={@project_contexts != []} class="min-w-0">
              <dt class="text-xs text-muted">Project</dt>
              <dd class="mt-1"><.session_project contexts={@project_contexts} via={@via} /></dd>
            </div>
            <%!--
              What the work concerned — the vendors compared, the files and
              documents worked on — named by the labeler. Context for this
              session, never its project, and marked inferred like the rest.
            --%>
            <div :if={@topics != []} id="session-topics" class="min-w-0 sm:col-span-3">
              <dt class="text-xs text-muted">
                Topics <span class="text-base-content/40">· inferred</span>
              </dt>
              <%!-- Plain text, not badges: the top three and a count (R7). --%>
              <dd class="mt-1 text-sm" title={Enum.join(@topics, "\n")}>
                <span :for={{topic, index} <- Enum.with_index(Enum.take(@topics, 3))}>
                  <span :if={index > 0} class="text-base-content/40"> · </span><span id={"session-topic-#{index}"}>{topic}</span>
                </span>
                <span :if={length(@topics) > 3} class="text-base-content/60">
                  +{length(@topics) - 3}
                </span>
              </dd>
            </div>
          </dl>
        </div>

        <div class="flex flex-wrap items-center gap-2">
          <%!--
            One clock for the whole page, on every tab: the timeline's axis
            and rows, the slowest-requests table, the tool-call details and
            this heading all read it. It used to sit inside the timeline
            panel, and only when that panel had bars, while the tool-call
            panel on every tab dated its cells through it out of sight.
            Elapsed has no origin outside the timeline, so everything else
            reads as clock time under it.
          --%>
          <span id="session-clock-label" class="text-xs text-base-content/60">Times</span>
          <div
            id="timeline-clock"
            class="join"
            role="group"
            aria-labelledby="session-clock-label"
          >
            <button
              :for={
                {clock, label, title} <- [
                  {"elapsed", "Elapsed",
                   "Timeline times since the first request; other dates as clock time"},
                  {"local", "Clock", "Every time as wall-clock time in your browser's time zone"}
                ]
              }
              id={"clock-#{clock}"}
              type="button"
              phx-click="clock"
              phx-value-clock={clock}
              aria-pressed={to_string(@clock == clock)}
              title={title}
              class={["btn btn-xs join-item", @clock == clock && "btn-active"]}
            >
              {label}
            </button>
          </div>
          <%!--
            A scroll, not a navigation: the requests are on this page now, so
            sending the reader to a filtered copy of them somewhere else would
            be the long way round to what is already below them.
          --%>
          <a :if={@show_session_panels?} href="#session-requests" class="btn btn-sm">
            <.icon name="hero-list-bullet" class="size-4" /> Requests
          </a>
          <.link
            :if={@view == "replay"}
            id="session-requests-link"
            navigate={requests_href(@session, @filter, @via)}
            class="btn btn-sm"
          >
            <.icon name="hero-list-bullet" class="size-4" /> Requests
          </.link>
        </div>
      </div>

      <%!--
        Above the tabs, not inside one. "What this session was for" is not an
        answer the flame graph, the timeline or the bill competes with — it is
        the frame all three are read inside, and a reader who has to find the
        Path tab to learn it reads the other three unframed.
      --%>
      <.session_summary
        via={@via}
        summary={@summary}
        labeling={@labeling}
        folded={@summary_folded?}
        reader={@reader}
      />

      <div role="tablist" class="tabs tabs-border">
        <.link
          :for={{view, label, icon} <- tabs()}
          id={"tab-#{view}"}
          patch={tab_path(@session.id, @filter, view, @via)}
          role="tab"
          aria-selected={to_string(@view == view)}
          class={["tab gap-1.5", @view == view && "tab-active font-medium"]}
        >
          <.icon name={icon} class="size-4" />{label}
        </.link>
      </div>

      <%!--
        `/requests`' bar, drawn over this session's rows: the same controls,
        the same prose values and glossaries, and the same URL, so a narrowed
        session opens on `/requests` narrowed the same way.
      --%>
      <.filter_bar
        primary={[:backend, :status, :request_class]}
        id="session-request-filters"
        prefix="session-filter"
        dims={@dims}
        filter={@filter}
        opts={@filter_opts}
        options={@options}
      />

      <%!--
        What is applied, each removable, and anything a link carried that
        this page cannot apply — a window, another session — as an ignored
        chip rather than a silent slice. Every ✕ keeps the tab it is on.
      --%>
      <.scope_banner
        :if={@any_filter? or @filter.invalid != []}
        id="session-filter-chips"
        filter={@filter}
        opts={@filter_opts}
        clear={session_path(@session.id, %{"view" => @view}, @via)}
        options={@options}
      />

      <div
        :if={@any_filter?}
        id="session-filter-scope"
        class="flex items-start gap-2 rounded-box bg-base-200 px-4 py-2"
      >
        <.icon name="hero-funnel" class="size-4 shrink-0" />
        <span class="text-sm">
          {length(@matching)} of {@total_requests} requests match.
          <%= cond do %>
            <% @view == "tree" -> %>
              The tree is <span class="font-medium">recomputed</span>
              with the same shape. Only matching requests contribute to frame widths and the root total.
            <% @view == "billed" -> %>
              The bill is restated from just those requests.
            <% @view == "replay" -> %>
              The replay plays only those requests; every agent, tool call and turn is still drawn.
            <% true -> %>
              The timeline and the Requests table show only those.
          <% end %>
        </span>
      </div>

      <%!--
        The timeline's summary strip: its own four timing stats, then the
        two cells that were Path's coverage and products lines. One strip,
        because the merged tab answers both questions — when did things
        happen, and what was the session doing — and a reader sizes every
        figure below against these.
      --%>
      <div
        :if={@view == "timeline"}
        id="session-timeline-stats"
        class="ix-stats"
      >
        <%!--
          drill: none — this session's own timing; the page is the entity.
          Only when something was placed in time: with no timed request the
          four would read "0s · 1.0× · 0" as measurements, directly above
          an empty state saying there was nothing to measure.
        --%>
        <.stat
          :if={@bars != []}
          label="Wall clock"
          icon="hero-clock"
          tone={:hero}
          hint="First request to last completion"
        >
          {DurationText.tick(@span_ms)}
        </.stat>
        <.stat
          :if={@bars != []}
          label="Upstream work"
          icon="hero-cpu-chip"
          hint="Every request's duration, summed"
        >
          {DurationText.tick(@busy_ms)}
          <:note>
            <span
              class="text-base-content/70"
              title="Work divided by wall clock — above 1x means requests overlapped"
            >
              Overcommit {overcommit(@busy_ms, @span_ms)}×
            </span>
            ·
            <span class="text-base-content/70" title="Most requests outstanding at once">
              Peak in flight <.metric_number value={@peak} />
            </span>
          </:note>
        </.stat>
        <.path_strip path={@path} labeling={@labeling} />
        <.outputs_strip via={@via} outputs={@outputs} session_id={@session.id} />
      </div>

      <.session_billing :if={@view == "tree"} billing={@billing} />

      <%!--
        The billed view. The accretion tree shows each unique block once; a
        bill is per request, replay included, and this is the only tab where
        that replay is *visible* — the same content billed under every later
        call.
      --%>
      <div :if={@view == "billed"} class="ix-stats">
        <%!--
          drill: none — this session's own bill; the graph below is the breakdown.
          The session's cost and its unpriced count are stated once, in the
          heading; the Cost tile reappears only for a filtered set, whose
          money is not the heading's.
        --%>
        <.stat
          id="billed-input"
          label={IxwayWeb.Terms.measure(:input)}
          icon="hero-arrow-right-end-on-rectangle"
          tone={:hero}
          hint={meter_hint(@billing.input, @billing.requests, "Total input, every request")}
        >
          <.metric_number value={@billing.input.tokens} />
        </.stat>
        <.stat
          id="billed-output"
          label={IxwayWeb.Terms.measure(:output)}
          icon="hero-arrow-left-start-on-rectangle"
          hint={meter_hint(@billing.output, @billing.requests, "Includes reported reasoning")}
        >
          <.metric_number value={@billing.output.tokens} />
        </.stat>
        <.stat
          :if={@any_filter?}
          id="billed-filtered-cost"
          label={IxwayWeb.Terms.measure(:cost)}
          icon="hero-banknotes"
          hint="Matching requests, priced ones only"
        >
          <.money
            compact
            amount={@billed.cost_usd}
            unpriced={is_nil(@billed.cost_usd) and @billed.requests > 0}
            unpriced_count={@billed.unpriced}
          />
        </.stat>
        <.stat label="Priced" icon="hero-check-circle" hint="Requests with a resolved price">
          <.metric_number value={@billed.priced} /> / <.metric_number value={@billed.requests} />
        </.stat>
      </div>

      <div :if={@view == "billed" and @billed.requests == 0} id="billed-empty">
        <.empty_state reason={:pending} title="Nothing billed">
          No finished request in this session has reported usage yet.
        </.empty_state>
      </div>

      <.panel
        :if={@view == "billed" and @billed.requests > 0}
        id="billed-panel"
        title={IxwayWeb.Terms.measure(:billed_tokens) <> ", request by request"}
        subtitle="Tokens billed per request"
      >
        <:info>
          Width is tokens billed, so a request that re-sent the whole conversation is wide however little it added.
        </:info>
        <:actions>
          <button
            :if={@root_key != "0000"}
            id="billed-fit"
            phx-click="zoom"
            phx-value-key="0000"
            class="btn btn-ghost btn-xs"
          >
            <.icon name="hero-arrows-pointing-out" class="size-3.5" /> whole session
          </button>
        </:actions>

        <div class="px-3 py-3">
          <.flame_graph id="billed-graph" frames={@frames} frame_href={&request_frame_href(&1, @via)} />
        </div>

        <div class="flex flex-wrap items-center gap-x-4 gap-y-1.5 border-t border-base-300 px-4 py-2 text-xs">
          <span class="flex items-center gap-1.5">
            <.legend_swatch kind="agent" /> request, in dispatch order
          </span>
          <span class="flex items-center gap-1.5">
            <.legend_swatch kind="block" /> billing tier, as the provider reported it
          </span>
          <span class="text-base-content/60">
            Width is billed tokens — replay included, which is the point.
          </span>
        </div>
      </.panel>

      <%!--
        The timeline. A peer view rather than a re-weighting: the accretion tree
        stores each unique block once, so a block has no duration, and the two
        views bottom out in different things — content there, requests here.
      --%>
      <.panel
        :if={@view == "timeline" and @bars != []}
        title="Requests over time"
        subtitle="One lane per agent"
      >
        <:info>Pale is the wait before first byte, solid is generation.</:info>
        <:actions>
          <%!--
            The axis reads three ways, through the page's clock above. Elapsed
            is the default and the reason the waterfall is drawn at all —
            "four minutes in" is what a reader of one session asks — but a
            session correlated against a deploy, an incident or a log needs a
            date, and a reader in Sydney needs it in their own hours.
          --%>
          <span class="hidden text-xs text-base-content/60 sm:inline">{length(@bars)} requests</span>
          <span
            :if={@hidden_frames > 0}
            id="frames-hidden"
            class="badge badge-ghost badge-sm"
            title="Shorter than a pixel at this range. Narrow the range to see them."
          >
            +{@hidden_frames} too brief
          </span>
        </:actions>

        <div
          :if={length(@overview) > 1}
          class="flex items-center gap-3 border-b border-base-300 px-4 py-2"
        >
          <span class="shrink-0 text-xs text-base-content/60">Range</span>
          <.flame_range
            id="flame-range"
            frames={@overview}
            from={elem(@window, 0)}
            to={elem(@window, 1)}
            class="grow"
          />
          <button
            :if={FlameGraph.zoomed?(@window)}
            id="range-fit"
            type="button"
            phx-click="fit"
            aria-label={"Show the whole range (now zoomed #{FlameGraph.magnification(@window)}×)"}
            title="Show the whole range"
            class="btn btn-ghost btn-xs shrink-0"
          >
            <.icon name="hero-arrows-pointing-out" class="size-3.5" /> Show all
            <span class="text-base-content/60">{FlameGraph.magnification(@window)}×</span>
          </button>
        </div>

        <div class="px-4 py-4">
          <.waterfall
            id="waterfall"
            bars={@bars}
            lanes={@lanes}
            ticks={
              Enum.map(@ticks, fn tick ->
                %{tick | label: tick_label(tick, @clock, @axis_origin)}
              end)
            }
            band={@band}
          />
          <p id="timeline-clock-caption" class="mt-1 text-right text-xs text-base-content/60">
            {clock_caption(@clock)}
          </p>
        </div>

        <div
          id="timeline-legend"
          class="flex flex-wrap items-center gap-x-4 gap-y-1.5 border-t border-base-300 px-4 py-2 text-xs"
        >
          <span :for={class <- Waterfall.legend(@bars)} class="flex items-center gap-1.5">
            <span
              class="inline-block size-3 rounded-[3px]"
              style={"background: var(--flame-#{Waterfall.palette(class)}-line)"}
            ></span>
            <.term axis={:request_class} value={class} id={"timeline-class-#{dom_key(class)}"} />
          </span>
          <span class="flex items-center gap-1.5 text-base-content/60">
            <span class="inline-block h-3 w-6 rounded-[3px] bg-base-content/25"></span>
            waiting · generating
          </span>
          <%!--
            What the indent under the waterfall means. The ledger is the
            only place agent attribution is drawn as *structure* rather than
            as a lane, so the legend has to name it.
          --%>
          <span
            :if={Enum.any?(@path.turns, &(&1.agent_kind == "subagent"))}
            id="timeline-legend-subagent"
            class="flex items-center gap-1.5 text-base-content/60"
          >
            <span class="inline-block h-3 w-0.5 rounded bg-secondary/50"></span>
            indented in the ledger: a subagent's turn
          </span>
          <span :if={@band != []} class="text-base-content/60">turns:</span>
          <span
            :for={{activity, label} <- Waterfall.activity_legend(@band)}
            class="flex items-center gap-1.5"
          >
            <span
              class="inline-block size-3 rounded-[3px]"
              style={Waterfall.activity_swatch(activity)}
            ></span>
            {label}
          </span>
        </div>
      </.panel>

      <div :if={@view == "timeline" and @bars == []} id="timeline-empty">
        <.empty_state reason={:pending} title="No requests to place">
          No finished request in this session has timing recorded yet.
        </.empty_state>
      </div>

      <%!--
        The chronological detail under the waterfall. The bars say when and
        how long; the ledger says what the session was doing, in what order,
        with what tools, producing what — the question Path answered, on the
        same page as the one the timeline answers, because they were one
        question at two grains.
      --%>
      <%!--
        The session as its cast of agents, played back. The hook owns the
        frame once mounted; its data arrives as a `replay_data` event.
      --%>
      <SessionReplay.replay :if={@view == "replay"} />

      <.path_ledger
        :if={@view == "timeline"}
        via={@via}
        path={@path}
        phases={@phases}
        untimed={@untimed}
        outside={@outside}
        paging={@paging}
        bar_index={@bar_index}
        request_marks={@request_marks}
        lanes={@lanes}
        density={@density}
        open_disclosures={@open_disclosures}
        turn={@turn}
        outputs_by_turn={@outputs_by_turn}
        clock={@clock}
        session_id={@session.id}
        spawning_calls={@spawning_calls}
        labeling={@labeling}
        reader={@reader}
        agents={Map.new(@roster, &{&1.id, &1})}
        show_check_ins?={@show_check_ins?}
        check_in_count={@check_in_count}
        call_indexes={call_indexes(@tool_calls, @call_inputs, @call_specifics)}
      />

      <div :if={@show_session_panels?} class="@container min-w-0">
        <%!-- Split only when both columns can show the default table widths. --%>
        <div
          id="session-detail-panels"
          class="grid gap-4 @min-[80rem]:grid-cols-[minmax(44rem,6fr)_minmax(35rem,5fr)]"
        >
          <div class="min-w-0 space-y-4">
            <.conversation_tree
              :if={@view == "tree"}
              attributed_tokens={@tree_accounting.total_tokens}
              display_total={@tree_display_total}
              frames={@frames}
              overview={@overview}
              hidden_frames={@hidden_frames}
              window={@window}
              trail={@trail}
              root_key={@root_key}
              include_unplaced?={@include_unplaced?}
              any_filter?={@any_filter?}
              in_flight={@in_flight}
              session_id={@session.id}
            />

            <%!--
              The tool-call layer, as a table: what each call returned, at what
              size, whether it failed, and — for Agent/Task calls — which subagent
              it spawned. Session-wide regardless of filters, because a call's use
              and result ride different requests.
            --%>
            <.tool_calls_panel
              tool_calls={@tool_calls}
              focus_id={@call}
              collapsed={MapSet.member?(@collapsed, "tools")}
              repeated_only?={@repeated_only?}
              labels={@insights.calls}
            />

            <.panel
              id="session-requests"
              title="Requests"
              subtitle={"Last #{@rows_limit} matching"}
            >
              <:actions>
                <%!--
                  Past the last 200, or beside other sessions: the ledger narrowed
                  to this session and to whatever this table is filtered to.
                --%>
                <.link
                  id="session-requests-open"
                  navigate={requests_href(@session, @filter, @via)}
                  class="btn btn-ghost btn-xs gap-1"
                >
                  <.icon name="hero-magnifying-glass" class="size-3.5" /> Open in Requests
                </.link>
              </:actions>

              <%!--
                Pending rows first: they are the newest thing that has happened, and
                they are the reason someone has this page open.
              --%>
              <.session_request_table
                pending={@pending}
                matching={@matching}
                via={@via}
              />
            </.panel>
          </div>
          <div class="min-w-0 space-y-4">
            <%!--
              Network destinations this session's calls named: host (never the URL),
              what kind of action, the program, and whose machine connected.
              Absent when no call named a destination.
            --%>
            <.panel
              :if={@network.destinations != []}
              id="network-panel"
              title="Network"
              subtitle="Calls by destination"
              collapsible
              toggle_value="network"
              collapsed={MapSet.member?(@collapsed, "network")}
            >
              <:info label="About network destinations">
                Only the host is stored, never the path, query or credentials. A destination
                without a host was built at run time or run by the provider. Open a row for its
                calls and each retained search query or URL, credentials removed, query values masked.
              </:info>
              <p id="network-split" class="px-4 py-2 text-sm text-base-content/70">
                {network_line(@network)}
              </p>
              <div class="ix-scroll-x @container overflow-x-auto">
                <%!-- drill: a row opens its calls in a drawer; the org page holds the cross-session view --%>
                <.network_table destinations={@network.destinations} selected={@network_selected} />
              </div>
            </.panel>

            <.composition_panel
              composition={@composition}
              rows={@composition_rows}
              colors={@composition_colors}
              billed_input={@reconciliation.billed}
              any_filter?={@any_filter?}
              expanded_buckets={@expanded_buckets}
              expanded_groups={@expanded_groups}
              session={@session}
              via={@via}
            />

            <%!--
              MCP servers this session's calls reached, with the built-in/MCP split.
              Transport is the wire's honest answer: only provider-hosted, vendor
              connector and IDE servers are known; everything else reads Unknown.
              Absent when the session called no MCP server.
            --%>
            <.panel
              :if={@mcp.servers != []}
              id="mcp-servers-panel"
              title="MCP servers"
              subtitle="MCP servers this session called"
              collapsible
              toggle_value="mcp"
              collapsed={MapSet.member?(@collapsed, "mcp")}
            >
              <:info label="About MCP transport">
                Harnesses never send whether a server runs locally (stdio) or remotely (HTTP), so
                most servers read Unknown. Transport is known only for provider-hosted servers and
                vendor connectors (Remote) and for the IDE bridge (Local).
              </:info>
              <p id="mcp-split" class="px-4 py-2 text-sm text-base-content/70">
                {mcp_split_line(@mcp.split)}
              </p>
              <div class="ix-scroll-x @container overflow-x-auto">
                <%!-- drill: a row opens its calls in a drawer; the org page holds the cross-session view --%>
                <.mcp_servers_table servers={@mcp.servers} selected={@mcp_selected} />
              </div>
            </.panel>

            <%!--
              The roll-up of the "Ran under" column (ADR-0289): one row per skill,
              workflow or agent type the session's calls ran under. Absent when
              none did, rather than an empty panel implying attribution is off.
            --%>
            <.panel
              :if={@invocations != []}
              id="invocations-panel"
              title="Skills and workflows"
              subtitle="Attribution of tool calls"
              collapsible
              toggle_value="invocations"
              collapsed={MapSet.member?(@collapsed, "invocations")}
            >
              <:info label="About this attribution">
                A call after an activation in the same turn is attributed with medium confidence.
                Calls that ran under nothing recognized are left out.
              </:info>
              <div class="ix-scroll-x @container overflow-x-auto">
                <%!-- drill: none — the Explore link in each row narrows Explore to these calls --%>
                <.invocations_table rows={@invocations} session={@session} />
              </div>
            </.panel>
          </div>
        </div>
      </div>

      <div :if={@view == "tree"} class="@container min-w-0">
        <div class="grid items-start gap-4 @min-[56rem]:grid-cols-2">
          <.panel
            title="Reconciliation"
            subtitle="Definitions"
          >
            <dl class="divide-y divide-base-300 text-sm">
              <div class="flex gap-4 px-4 py-2">
                <dt class="w-44 shrink-0 text-base-content/60">Conservation</dt>
                <dd>
                  <p>
                    The conversation contains {delimit(@tree_accounting.placed_tokens)} of {delimit(
                      @tree_accounting.total_tokens
                    )} attributed tokens in this scope. See Unplaced attribution for the remainder.
                  </p>
                  <p>Attribution includes input and output. Provider billing uses separate counts.</p>
                </dd>
              </div>
              <div class="flex gap-4 px-4 py-2">
                <dt class="w-44 shrink-0 text-base-content/60">Input attribution</dt>
                <dd>
                  <p>
                    Across the session, {delimit(@reconciliation.attributed)} input tokens have attribution. Another {delimit(
                      @reconciliation.replay
                    )} ({@reconciliation.replay_pct}% of reported input) fall outside it.
                  </p>
                  <p>
                    Replay and attribution gaps contribute to this difference. It cannot measure cache usage or cost.
                  </p>
                  <.link
                    id="session-replay-diagnostics"
                    navigate={waste_href(@session, @via)}
                    class="link"
                  >Replay diagnostics</.link>
                </dd>
              </div>
              <div class="flex gap-4 px-4 py-2">
                <dt class="w-44 shrink-0 text-base-content/60">Splits are estimates</dt>
                <dd>
                  <p>
                    Provider usage sets the totals. Local token counts or estimates divide them among frames.
                  </p>
                  <p>Dashed borders mark frames based mostly on estimates.</p>
                </dd>
              </div>
            </dl>
          </.panel>

          <.panel
            id="unplaced-attribution"
            title="Unplaced attribution"
            subtitle={if @any_filter?, do: "Matching requests", else: "Whole session"}
          >
            <:info label="About unplaced attribution">
              Attribution shares that no conversation block claimed. This is separate from
              provider billing and does not establish waste. Categories use metadata, never payloads.
            </:info>
            <div class="border-b border-base-300 px-4 py-2">
              <button
                id="include-unplaced"
                type="button"
                phx-click="include_unplaced"
                aria-pressed={to_string(@include_unplaced?)}
                class="btn btn-ghost btn-sm"
              >
                <.icon
                  name={if @include_unplaced?, do: "hero-check-circle", else: "hero-plus-circle"}
                  class="size-4"
                /> Include unplaced tokens
              </button>
            </div>
            <p id="unplaced-summary" class="px-4 py-3 text-sm">
              <strong>{delimit(@tree_accounting.unplaced_tokens)} tokens</strong>
              · {percent_of(@tree_accounting.unplaced_tokens, @tree_accounting.total_tokens)} of attribution
              · {if @include_unplaced?, do: "included in", else: "excluded from"} the graph.
            </p>
            <dl class="divide-y divide-base-300">
              <div
                :for={group <- @tree_accounting.unplaced}
                :if={group.total_tokens > 0}
                id={"unplaced-#{group.category}"}
                class="flex flex-wrap items-baseline justify-between gap-2 px-4 py-2 text-sm"
              >
                <dt>
                  {unplaced_label(group.category)}
                  <span class="block text-xs text-muted">{unplaced_hint(group.category)}</span>
                  <span class="block text-xs text-muted">Request classes: {unplaced_classes(
                    group.classes
                  )}</span>
                  <span :if={group.interrupted_tokens > 0} class="block text-xs text-muted">
                    Interrupted requests: {delimit(group.interrupted_tokens)} tokens
                  </span>
                </dt>
                <dd class="font-mono text-xs tabular-nums">
                  {delimit(group.total_tokens)} total · {delimit(group.input_tokens)} input · {delimit(
                    group.output_tokens
                  )} output
                </dd>
              </div>
            </dl>
          </.panel>
        </div>
      </div>

      <%!--
        Where the tokens went, without hovering anything. Also the relief the
        palette's sub-3:1 fills are conditional on.
      --%>
      <.panel
        :if={@view == "tree" and @largest != []}
        title="Largest frames"
        subtitle="Nodes with their own tokens"
        collapsible
        toggle_value="largest"
        collapsed={MapSet.member?(@collapsed, "largest")}
      >
        <%!--
          Zoom stays the row's action; a turn frame also opens its ledger
          row on the timeline, through the name. Block and message frames
          have no page (ADR-0064), so `frame_href/3` hands those an inert cell.
        --%>
        <.largest_frames_table rows={@largest} session_id={@session.id} via={@via} />
      </.panel>

      <.panel
        :if={@view == "timeline" and @slowest != []}
        title="Slowest requests"
        subtitle="Wall-clock time"
        collapsible
        toggle_value="slowest"
        collapsed={MapSet.member?(@collapsed, "slowest")}
      >
        <%!--
          A row here *is* a request, so the row opens it: the class cell is
          the anchor and the rest of the row is a convenience (ADR-0064).
        --%>
        <.slowest_table rows={@slowest} via={@via} clock={@clock} />
      </.panel>

      <%!--
        A Network or MCP row's calls open in a drawer at the page's edge,
        beside the row rather than below a long table. Rendered here, outside
        every panel, so no container query box becomes its containing block.
      --%>
      <.tool_call_inspector
        :if={call = @show_session_panels? && Enum.find(@tool_calls, &(&1.id == @tool_selected))}
        call={enriched_call(call, @call_inputs, @call_specifics)}
        session_id={@session.id}
        window={session_window(@session)}
        label={@insights.calls[call.id]}
        outputs={Map.get(@outputs_by_call, call.id, [])}
        first_turn_by_agent={@first_turn_by_agent}
        clock={@clock}
        via={@via}
      />
      <.mcp_inspector
        :if={server = Enum.find(@mcp.servers, &(&1.key == @mcp_selected))}
        server={server}
        calls={mcp_server_calls(@tool_calls, Map.get(@mcp.calls, server.key, []))}
        session_id={@session.id}
        via={@via}
        clock={@clock}
      />
      <.network_inspector
        :if={destination = Enum.find(@network.destinations, &(&1.key == @network_selected))}
        destination={destination}
        calls={calls_by_id(@tool_calls, destination.call_ids)}
        specifics={@network_specifics}
        session_id={@session.id}
        via={@via}
        clock={@clock}
      />
    </Layouts.app>
    """
  end

  defp enriched_call(call, inputs, specifics) do
    call
    |> Map.put(:input_view, inputs[call.id])
    |> Map.put(:asked_for, specifics[call.id])
  end

  defp call_indexes(calls, inputs, specifics) do
    enriched = Enum.map(calls, &enriched_call(&1, inputs, specifics))

    %{
      by_id: Map.new(enriched, &{&1.id, &1}),
      by_request:
        enriched
        |> Enum.reject(&is_nil(&1.issued_request_id))
        |> Enum.group_by(& &1.issued_request_id)
    }
  end

  defp unplaced_classes(classes) do
    classes
    |> Enum.filter(fn {_class, tokens} -> tokens > 0 end)
    |> Enum.sort()
    |> Enum.map_join(", ", fn {class, tokens} -> "#{class} (#{delimit(tokens)} tokens)" end)
  end

  defp unplaced_label("system"), do: "System instructions"
  defp unplaced_label("tools"), do: "Tool definitions"
  defp unplaced_label("additional"), do: "Additional shares for matching content"
  defp unplaced_label("unmatched"), do: "Message content without a frame"
  defp unplaced_label(_other), do: "Other attribution"

  defp unplaced_hint("system"), do: "Top-level instructions have no conversation-message frame."
  defp unplaced_hint("tools"), do: "Tool schemas have no conversation-message frame."

  defp unplaced_hint("additional"),
    do: "Matching content exists; its frames claimed other attribution rows."

  defp unplaced_hint("unmatched"), do: "No eligible conversation block matched during this build."
  defp unplaced_hint(_other), do: "Section metadata does not identify a more specific category."
end
