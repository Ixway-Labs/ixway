defmodule IxwayWeb.SessionLive.Show.Timeline do
  @moduledoc "Turn ledger, request groups, outcome lines and links from the timeline to recorded outputs."

  use IxwayWeb, :html

  import IxwayWeb.SessionLive.Show.Calls, only: [call_lines: 1]
  import IxwayWeb.SessionLive.Show.Clock, only: [bar_stamp: 2]
  import IxwayWeb.SessionLive.Show.Summary, only: [output_chip: 1]

  alias IxwayWeb.{Drill, Labeling, Waterfall}

  @product_kinds_shown 4

  attr :path, :map, required: true
  attr :labeling, :atom, required: true

  # Path's coverage and products lines, as two cells of the timeline's
  # summary strip. Coverage is stated so every count on the page can be
  # sized — and stated even at zero, because "nothing labeled" and "nothing
  # to label" are different facts.
  @doc "Summarizes the observed turns and products in the current path."
  @spec path_strip(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def path_strip(assigns) do
    kinds =
      assigns.path.products
      |> Enum.group_by(& &1.kind)
      |> Enum.sort_by(fn {kind, rows} -> {-length(rows), kind} end)

    assigns =
      assigns
      |> assign(:kinds, Enum.take(kinds, @product_kinds_shown))
      |> assign(:more_kinds, max(length(kinds) - @product_kinds_shown, 0))

    ~H"""
    <%!-- drill: none — the links inside the tile open the turns and their coverage --%>
    <.stat id="session-turns" label="Turns" icon="hero-map">
      <div
        id="path-coverage"
        class="flex flex-wrap items-baseline gap-x-3 gap-y-0.5 text-xs font-normal tracking-normal"
      >
        <span class="text-2xl font-semibold tabular-nums tracking-tight">
          <.metric_number value={@path.coverage.turns} /> turns
        </span>
        <span class="text-base-content/70 tabular-nums">
          {delimit(@path.coverage.labeled)} labeled
        </span>
        <span :if={@path.coverage.pending > 0} class="text-warning tabular-nums">
          {delimit(@path.coverage.pending)} {if @labeling == :off,
            do: "not labeled — labeling is off",
            else: "not labeled yet"}
        </span>
        <span
          :if={@path.coverage.ineligible > 0}
          class="text-base-content/60 tabular-nums"
          title="Turns carried only by background requests, such as compaction or title generation, which are never labeled"
        >
          {delimit(@path.coverage.ineligible)} background only
        </span>
        <%!--
          Requests place a turn in time. Where none carried the boundary —
          a reconstructed thread replayed by one request, say — the ledger's
          gutter figures are absent rather than zero, the band has no cell,
          and the gap is stated here rather than left to be inferred.
        --%>
        <span
          :if={@path.coverage.measured < @path.coverage.turns}
          class="text-base-content/60 tabular-nums"
        >
          {delimit(@path.coverage.turns - @path.coverage.measured)} not timed
        </span>
      </div>
    </.stat>

    <%!-- drill: none — this session's own detected products; the page is the entity --%>
    <.stat
      id="session-produced"
      label="Produced"
      icon="hero-check-badge"
      hint="Detected from what the tools returned, not guessed"
    >
      <%!-- Detector-proven existence; the labeler only titles (ADR-0030). --%>
      <p
        :if={@path.products == []}
        id="path-products-empty"
        class="text-xs font-normal tracking-normal text-base-content/60"
        title="Work products appear when labeled turns contain commits, file edits, test runs, or answered questions"
      >
        none detected
      </p>
      <div
        :if={@path.products != []}
        id="path-products"
        class="flex flex-wrap gap-1.5 text-xs font-normal tracking-normal"
      >
        <span
          :for={{kind, rows} <- @kinds}
          id={"path-product-#{kind}"}
          class="badge badge-ghost badge-sm gap-1"
        >
          <span class="font-medium">{kind}</span>
          <span class="tabular-nums"><.metric_number value={length(rows)} /></span>
        </span>
        <span :if={@more_kinds > 0} class="badge badge-ghost badge-sm text-base-content/70">
          +<.metric_number value={@more_kinds} /> kinds
        </span>
      </div>
    </.stat>
    """
  end

  # How many of the requests outside any turn the grouped row lists when
  # opened. A long session can have hundreds or thousands of them; the
  # rest are one line and the Requests table.
  @outside_shown 50

  attr :path, :map, required: true
  attr :phases, :list, required: true
  attr :untimed, :list, required: true
  attr :outside, :map, required: true
  attr :paging, :map, required: true
  attr :bar_index, :map, required: true
  attr :request_marks, :map, required: true
  attr :lanes, :list, required: true
  attr :density, :string, required: true
  attr :open_disclosures, :any, required: true
  attr :turn, :string, default: nil, doc: "the addressed turn, marked"
  attr :outputs_by_turn, :map, default: %{}, doc: "ADR-0067 attributions filed by turn"
  attr :clock, :string, default: "elapsed"
  attr :session_id, :string, required: true
  attr :spawning_calls, :map, default: %{}, doc: "agent id → the tool call that spawned it"
  attr :labeling, :atom, required: true
  attr :reader, :map, required: true, doc: "`AccessPolicy.link_admission/1`"
  attr :agents, :map, default: %{}, doc: "agent id → its `SessionAgents.roster/1` member"
  attr :show_check_ins?, :boolean, default: false
  attr :check_in_count, :integer, default: 0
  attr :call_indexes, :map, required: true
  attr :via, :atom, default: nil, doc: "the page's origin, which every drill carries (ADR-0216)"

  # Path's phase/turn ledger, under the waterfall: every turn in wall-clock
  # order, grouped into phases of like work. The turn is the unit here where
  # the bar is the unit above, and the band is the join between them.
  @doc "Shows the turn ledger and unplaced requests with their current disclosures."
  @spec path_ledger(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def path_ledger(assigns) do
    {shown, page} = Pagination.page(assigns.phases, assigns.paging["phases"])

    assigns =
      assigns
      |> assign(:shown, shown)
      |> assign(:phases_page, page)
      |> assign(:outside_shown, @outside_shown)
      |> assign(
        :lane_kinds,
        Map.new(Enum.with_index(assigns.lanes), fn {l, i} -> {i, l.kind} end)
      )

    ~H"""
    <.panel
      id="session-path"
      title="Path"
      subtitle="Turns by phase, in time order"
    >
      <:actions>
        <%!--
          Check-ins are a subagent turn that only talked: the harness asking
          how it was doing, and the agent answering. They are most of the
          rows on a fanned-out session and none of the work, so they are set
          aside and counted, never dropped.
        --%>
        <button
          :if={@check_in_count > 0}
          id="toggle-check-ins"
          type="button"
          phx-click="check_ins"
          aria-pressed={to_string(@show_check_ins?)}
          title="Subagent turns that only talked: no tool call, nothing produced"
          class={["btn btn-xs", @show_check_ins? && "btn-active"]}
        >
          <.icon name={if @show_check_ins?, do: "hero-eye", else: "hero-eye-slash"} class="size-3.5" />
          {delimit(@check_in_count)} {ngettext("check-in", "check-ins", @check_in_count)}
        </button>
        <div class="join" role="group" aria-label="Row detail">
          <button
            :for={
              {density, label, title} <- [
                {"compact", "Compact", "One line per turn; open a turn to see its requests"},
                {"detailed", "Detailed", "Every turn open, with the requests that served it"}
              ]
            }
            id={"density-#{density}"}
            type="button"
            phx-click="density"
            phx-value-density={density}
            aria-pressed={to_string(@density == density)}
            title={title}
            class={["btn btn-xs join-item", @density == density && "btn-active"]}
          >
            {label}
          </button>
        </div>
      </:actions>
      <%!--
        The unit of measurement behind these labels, and a warning when it is
        not one: more than one model or taxonomy version means the rows are
        several measurements shown together (ADR-0030).
      --%>
      <p
        :if={@path.provenance.models != []}
        id="path-provenance"
        class="px-4 pt-3 text-xs text-base-content/60"
      >
        labeled by {Enum.join(@path.provenance.models, ", ")} · taxonomy {Enum.join(
          @path.provenance.taxonomies,
          ", "
        )}
      </p>

      <div
        :if={length(@path.provenance.models) > 1 or length(@path.provenance.taxonomies) > 1}
        id="path-mixed-provenance"
        class="mx-4 mt-3 alert alert-warning alert-soft text-xs"
      >
        <.icon name="hero-exclamation-triangle" class="size-4 shrink-0" />
        <span>
          These labels combine separate measurements from different models or taxonomy versions.
        </span>
      </div>

      <div :if={@path.turns == []} id="path-empty" class="px-4 py-3 text-sm text-base-content/60">
        No turns recorded for this session yet.
      </div>

      <%!--
        Rows below say "not labeled" one at a time; this says why once, with
        the one step that changes it, so the reader is not left to infer the
        cause from a column of identical reasons.
      --%>
      <Labeling.notice
        :if={@path.coverage.pending > 0}
        reader={@reader}
        id="path-labeling"
        topic={:turns_pending}
        state={@labeling}
        class="mx-4 mt-3"
      />

      <div :if={@path.turns != []} class="space-y-4 p-4">
        <section :for={{phase, index} <- Enum.with_index(@shown)} id={"phase-#{index}"}>
          <header class="flex flex-wrap items-baseline gap-x-3 gap-y-1 border-b border-base-300 pb-1 text-xs">
            <span class="size-2 shrink-0 rounded-sm" style={Waterfall.activity_swatch(phase.activity)}></span>
            <span :if={phase.labeled?} class="font-semibold tracking-tight">
              {phase.activity} · {phase.domain}
            </span>
            <span :if={!phase.labeled?} class="font-semibold tracking-tight text-base-content/60">
              unlabeled
            </span>
            <span class="text-base-content/60 tabular-nums">
              {turn_count(phase)} {ngettext("turn", "turns", turn_count(phase))} · {delimit(
                phase.requests
              )} req ·
              <.token_count count={phase.billed_tokens} />{if phase.billed_tokens, do: " tokens"}
            </span>
            <%!--
              A phase whose activity already happened and was left: the
              session came back to it. Deterministic from the two axes — no
              label beyond what is already stored.
            --%>
            <span :if={phase.returned?} class="badge badge-warning badge-xs gap-1">
              <.icon name="hero-arrow-uturn-left" class="size-3" /> returned
            </span>
          </header>

          <ol class="mt-2 space-y-2">
            <.turn_row
              :for={turn <- phase.turns}
              via={@via}
              turn={turn}
              current?={@turn in turn_ids(turn)}
              addressed={@turn}
              open?={turn_open?(@open_disclosures, @density, turn.turn_id)}
              served={served(turn, @bar_index)}
              density={@density}
              call_index={@call_indexes.by_id}
              request_calls={@call_indexes.by_request}
              marks={@request_marks}
              lane_kinds={@lane_kinds}
              outputs={Map.get(@outputs_by_turn, turn.turn_id, [])}
              clock={@clock}
              session_id={@session_id}
              spawning_call={@spawning_calls[turn.agent_id]}
              agent={@agents[turn.agent_id]}
            />
          </ol>
        </section>

        <%!--
          What the turn spine cannot place, in words. Un-timed turns are
          rows all the same — the anchor, the reason, the products — folded
          under one line rather than trailing the phases as if they were one.
        --%>
        <div :if={@untimed != []} id="path-untimed" class="text-xs">
          <.disclosure_toggle
            id="toggle-path-untimed"
            open?={MapSet.member?(@open_disclosures, "untimed")}
            key="untimed"
          >
            {delimit(length(@untimed))} {ngettext(
              "turn not timed — no request carried its boundary",
              "turns not timed — no request carried their boundary",
              length(@untimed)
            )}
          </.disclosure_toggle>
          <ol
            :if={MapSet.member?(@open_disclosures, "untimed")}
            id="path-untimed-turns"
            class="mt-2 space-y-2 pl-4"
          >
            <.turn_row
              :for={turn <- @untimed}
              via={@via}
              turn={turn}
              current?={turn.turn_id == @turn}
              open?={false}
              served={[]}
              density={@density}
              call_index={@call_indexes.by_id}
              request_calls={@call_indexes.by_request}
              marks={@request_marks}
              lane_kinds={@lane_kinds}
              outputs={Map.get(@outputs_by_turn, turn.turn_id, [])}
              clock={@clock}
              session_id={@session_id}
              spawning_call={@spawning_calls[turn.agent_id]}
              agent={@agents[turn.agent_id]}
            />
          </ol>
        </div>

        <%!--
          The one element with no equivalent on either tab before: a page
          that lists turns *and* requests has to say where the requests that
          belong to no turn went — the waterfall's unattributed lane, counted.
        --%>
        <div :if={@outside.requests != []} id="path-outside" class="text-xs">
          <.disclosure_toggle
            id="toggle-path-outside"
            open?={MapSet.member?(@open_disclosures, "outside")}
            key="outside"
          >
            {delimit(length(@outside.requests))} {ngettext(
              "request",
              "requests",
              length(@outside.requests)
            )} outside any turn — {delimit(@outside.utility)} utility, {delimit(@outside.unplaced)} unplaced
          </.disclosure_toggle>
          <div
            :if={MapSet.member?(@open_disclosures, "outside")}
            id="path-outside-requests"
            class="mt-2 pl-4"
          >
            <.served_requests
              via={@via}
              bars={Enum.take(@outside.requests, @outside_shown)}
              request_calls={@call_indexes.by_request}
              session_id={@session_id}
              marks={@request_marks}
              lane_kinds={@lane_kinds}
              clock={@clock}
            />
            <p :if={length(@outside.requests) > @outside_shown} class="mt-1 text-base-content/60">
              … and {delimit(length(@outside.requests) - @outside_shown)} more — every request is in the
              Requests table below.
            </p>
          </div>
        </div>

        <%!--
          Paged rather than capped. The rail used to draw a fixed 60 phases
          and say what it dropped; a pager says the same thing and lets the
          reader reach the rest.
        --%>
        <.pager meta={@phases_page} table="phases" />
      </div>
    </.panel>
    """
  end

  # A folded row stands for several turns, and the phase says how many turns
  # it holds, not how many rows it draws.
  defp turn_count(phase), do: phase.turns |> Enum.map(&Map.get(&1, :repeats, 1)) |> Enum.sum()

  # Every turn a row stands for: itself, or each turn a fold put under it.
  defp turn_ids(turn), do: Map.get(turn, :turn_ids, [turn.turn_id])

  # In compact a turn is closed unless opened; in detailed, open unless
  # closed. The set holds the exceptions.
  defp turn_open?(open, density, turn_id) do
    MapSet.member?(open, turn_id) != (density == "detailed")
  end

  # A turn's serving requests as the bars the waterfall placed — under a
  # filter some are not drawn, and the row says how many rather than
  # quietly listing fewer than its loop depth.
  defp served(%{request_ids: nil}, _index), do: []

  defp served(turn, index) do
    turn.request_ids |> Enum.map(&Map.get(index, &1)) |> Enum.reject(&is_nil/1)
  end

  attr :id, :string, required: true
  attr :key, :string, required: true
  attr :open?, :boolean, required: true
  slot :inner_block, required: true

  defp disclosure_toggle(assigns) do
    ~H"""
    <button
      id={@id}
      type="button"
      phx-click="toggle_disclosure"
      phx-value-key={@key}
      aria-expanded={to_string(@open?)}
      class="flex items-center gap-1 text-left text-base-content/60 hover:text-base-content"
    >
      <.icon
        name={if @open?, do: "hero-chevron-down", else: "hero-chevron-right"}
        class="size-3.5 shrink-0"
      />
      <span>{render_slot(@inner_block)}</span>
    </button>
    """
  end

  attr :bars, :list, required: true
  attr :marks, :map, required: true
  attr :lane_kinds, :map, required: true
  attr :request_calls, :map, default: %{}, doc: "request id → the calls that request issued"
  attr :session_id, :string, default: nil
  attr :clock, :string, default: "elapsed"
  attr :via, :atom, default: nil, doc: "the page's origin, which every drill carries (ADR-0216)"

  # Requests as rows: the readout a bar gives on hover, in the bar's own
  # words (`Waterfall.headline/1` and its siblings), plus the time under
  # whichever clock the reader chose, the lane, the two per-request marks,
  # and a way to the request's page.
  defp served_requests(assigns) do
    ~H"""
    <ol class="space-y-1">
      <li
        :for={bar <- @bars}
        id={"served-request-#{bar.id}"}
        data-request-id={bar.id}
        class="flex flex-wrap items-center gap-x-3 gap-y-0.5 text-xs"
      >
        <span class="font-mono text-base-content/60" data-clock={@clock}>
          {bar_stamp(bar, @clock)}
        </span>
        <span class="flex items-center gap-1.5">
          <span
            class="inline-block size-2 shrink-0 rounded-[2px]"
            style={"background: var(--flame-#{bar.kind}-line)"}
          ></span>
          <.term axis={:request_class} value={bar.class || "unclassified"} />
          <span :if={@lane_kinds[bar.row] != bar.class} class="text-base-content/60">
            · <.term axis={:request_class} value={@lane_kinds[bar.row]} />
          </span>
        </span>
        <span class="font-medium tabular-nums">{Waterfall.headline(bar)}</span>
        <span class="text-base-content/60">{Waterfall.split_phrase(bar)}</span>
        <span :if={Waterfall.tokens_phrase(bar)} class="tabular-nums">
          {Waterfall.tokens_phrase(bar)}
        </span>
        <span class="text-base-content/60">{Waterfall.context_phrase(bar)}</span>
        <span
          :for={{tone, label, title} <- Map.get(@marks, bar.id, [])}
          class={["badge badge-xs", tone]}
          title={title}
        >
          {label}
        </span>
        <.link
          navigate={Drill.to({:request, bar.id}, %{via: @via})}
          class="link link-hover text-base-content/60"
        >
          Inspect
        </.link>
        <div :if={Map.get(@request_calls, bar.id, []) != []} class="basis-full pl-4">
          <.call_lines
            id={"request-calls-#{bar.id}"}
            calls={Map.fetch!(@request_calls, bar.id)}
            session_id={@session_id}
            via={@via}
          />
        </div>
      </li>
    </ol>
    """
  end

  attr :turn, :map, required: true
  attr :current?, :boolean, required: true
  attr :open?, :boolean, required: true
  attr :served, :list, required: true
  attr :density, :string, default: "compact"
  attr :call_index, :map, default: %{}
  attr :request_calls, :map, default: %{}
  attr :marks, :map, required: true
  attr :lane_kinds, :map, required: true
  attr :outputs, :list, default: []
  attr :clock, :string, default: "elapsed"
  attr :session_id, :string, required: true
  attr :spawning_call, :map, default: nil, doc: "the tool call that spawned this turn's agent"
  attr :agent, :map, default: nil, doc: "this turn's agent from `SessionAgents.roster/1`"
  attr :addressed, :string, default: nil, doc: "the turn the URL names, which a fold may hold"
  attr :via, :atom, default: nil, doc: "the page's origin, which every drill carries (ADR-0216)"

  # One turn. The `#turn-insight-{id}` anchor is a deep-link target from
  # `/insights` and the band's cells, and stays whatever else changes here.
  defp turn_row(assigns) do
    ~H"""
    <li
      id={"turn-insight-#{@turn.turn_id}"}
      aria-current={@current? && "true"}
      data-agent-kind={@turn.agent_kind}
      class={[
        "scroll-mt-24 rounded-box",
        @current? && "-mx-2 px-2 py-1 ring-2 ring-primary-text/50 bg-primary/5",
        @turn.agent_kind == "subagent" && "ml-4 border-l-2 border-secondary/50 pl-3"
      ]}
    >
      <%!--
        A subagent's turn is not the main thread's, and a badge at the end of
        a line was not enough to say so: the row is indented under a rule in
        the band's secondary tone, and it names *which* subagent and which
        call asked for it. The spawning call links to its own detail, which
        is where the prompt hash that verified the edge sits.
      --%>
      <p
        :if={@turn.agent_kind == "subagent"}
        id={"turn-agent-#{@turn.turn_id}"}
        class="mb-0.5 flex flex-wrap items-center gap-x-1.5 text-xs text-secondary"
      >
        <.icon name="hero-arrow-turn-down-right" class="size-3 shrink-0" />
        <%!--
          Named for the task its spawn call stated, where that was stored;
          the agent key is the fallback, and the hover either way.
        --%>
        <span
          :if={@agent && @agent.title}
          class="max-w-96 truncate font-medium"
          title={if @agent.goal, do: "Goal: #{@agent.goal}", else: @turn.agent_key}
        >
          {@agent.title}
        </span>
        <span class="text-muted">
          {if @agent && @agent.subagent_type, do: "#{@agent.subagent_type} subagent", else: "subagent"}
        </span>
        <span
          :if={is_nil(@agent) or is_nil(@agent.title)}
          class="font-mono opacity-80"
          title={@turn.agent_key}
        >
          {String.slice(@turn.agent_key || @turn.agent_id, 0, 8)}
        </span>
        <span :if={@spawning_call} class="text-base-content/60">
          · spawned by
          <.link
            navigate={Drill.to({:session, @session_id, call: @spawning_call.id}, %{via: @via})}
            class="link link-hover"
          >
            {@spawning_call.tool_name || "a tool call"}
          </.link>
        </span>
        <%!--
          No call, but the client named the parent itself (ADR-0113). That is
          the *exact* edge where a matched call is inference, so it is said
          plainly rather than left under "no spawning call" — an operator
          reading that would think the lineage was unknown when the harness
          had stated it.
        --%>
        <span
          :if={is_nil(@spawning_call) and @turn.parent_agent_key}
          class="text-base-content/60"
        >
          · under
          <span class="font-mono opacity-80" title={@turn.parent_agent_key}>
            {String.slice(@turn.parent_agent_key, 0, 8)}
          </span>
          <span class="opacity-60">(asserted)</span>
        </span>
        <%!--
          `link_spawns/1` found no call for this lane and the client asserted
          no parent: an agent whose spawning call has not been replayed back
          into the parent's history yet, a spawn tool this deployment has not
          named in `classify.spawn_tools`, or a thread that accreted before
          the layer existed. Absent, not guessed.
        --%>
        <span
          :if={is_nil(@spawning_call) and is_nil(@turn.parent_agent_key)}
          class="text-base-content/60"
        >
          · no spawning call recorded
        </span>
      </p>

      <div class="flex flex-wrap items-baseline gap-x-2 gap-y-1">
        <%!--
          The summary is the only prose the observation plane holds and it
          reads at full width. The old table truncated it in a `max-w-md`
          cell while three low-cardinality badges each got a full column.
        --%>
        <p :if={@turn.summary} class="min-w-0 flex-1 text-sm">
          {@turn.summary}
          <span :if={Map.get(@turn, :provisional?, false)} class="ml-1 text-xs text-muted">
            (observed so far)
          </span>
          <%!--
            One agent saying the same thing turn after turn is one row: the
            count is the fold, and the turns it folded keep their anchors so a
            link to any of them still lands here.
          --%>
          <span
            :if={Map.get(@turn, :repeats, 1) > 1}
            id={"turn-repeats-#{@turn.turn_id}"}
            class="badge badge-ghost badge-sm ml-1 align-middle font-semibold tabular-nums"
            title="Consecutive turns of this agent with the same label, folded into one row"
          >
            ×{@turn.repeats}
          </span>
          <span
            :for={id <- tl(turn_ids(@turn))}
            id={"turn-insight-#{id}"}
            aria-current={@addressed == id && "true"}
            class="scroll-mt-24"
          ></span>
        </p>
        <p :if={is_nil(@turn.summary)} class="min-w-0 flex-1 text-sm text-base-content/60">
          {@turn.reason}
        </p>
      </div>

      <div class="mt-0.5 flex flex-wrap items-center gap-x-3 gap-y-1 text-xs text-base-content/60">
        <%!--
          Requests per turn is loop depth, and it is the number this view
          exists to surface: one request was an exchange, thirty was a long
          agentic loop, and nothing else in the product says which. The count
          is also the way into those requests: it used to be stated here and
          again as a disclosure on a line of its own, two lines per turn
          saying one thing.
        --%>
        <.disclosure_toggle
          :if={@turn.requests}
          id={"toggle-turn-requests-#{@turn.turn_id}"}
          key={@turn.turn_id}
          open?={@open?}
        >
          <span class="tabular-nums">{delimit(@turn.requests)} req</span>
        </.disclosure_toggle>
        <span
          :if={@turn.billed_tokens}
          class="tabular-nums"
          title={IxwayWeb.Terms.measure(:billed_tokens) <> " of the requests serving this turn"}
        >
          <.token_count count={@turn.billed_tokens} /> tokens
        </span>
        <%!--
          No request carried this turn's boundary, so it was never placed in
          time. Absent, not zero — "0 req" would read as "did no work"
          rather than "not known".
        --%>
        <span
          :if={is_nil(@turn.requests)}
          class="text-base-content/60"
          title="No request carried this turn's boundary message, so its cost and loop depth are unknown"
        >
          — not timed
        </span>
        <span :for={keyword <- @turn.keywords} class="badge badge-ghost badge-xs">
          {keyword}
        </span>
      </div>

      <%!--
        The calls the turn *issued* — a different placement from the requests
        that served it (a call is filed by its use message, a request by the
        highest boundary it carried). Open in the detailed density.
      --%>
      <div :if={@turn.calls != []} class="mt-1 text-xs">
        <.call_lines
          id={"turn-calls-#{@turn.turn_id}"}
          calls={Enum.map(@turn.calls, &Map.get(@call_index, &1.id, &1))}
          session_id={@session_id}
          via={@via}
          open={@density == "detailed"}
        />
      </div>

      <div :if={@turn.products != []} class="mt-1 flex flex-wrap gap-1">
        <span
          :for={product <- @turn.products}
          class="badge badge-success badge-soft badge-xs gap-1"
          title={product.title}
        >
          <.icon name="hero-check" class="size-3" />
          <.term value={product.kind} /><span
            :if={product.title}
            class="max-w-56 truncate"
          >: {product.title}</span>
        </span>
      </div>

      <%!--
        The durable outputs this turn's calls produced, amended, pushed,
        opened or merged (ADR-0067) — one chip per attribution, linking out
        where the repository resolved and nowhere otherwise: a path is a
        fact to quote, never a URL to guess.
      --%>
      <div :if={@outputs != []} id={"turn-outputs-#{@turn.turn_id}"} class="mt-1 flex flex-wrap gap-1">
        <.output_chip
          :for={output <- @outputs}
          via={@via}
          output={output}
          id={"turn-output-#{@turn.turn_id}-#{output.id}-#{output.role}"}
        />
      </div>

      <%!--
        The requests that served the turn, per request, from the bars already
        placed.
      --%>
      <div :if={@turn.requests && @open?} class="mt-1 text-xs">
        <div id={"turn-requests-#{@turn.turn_id}"} class="pl-4">
          <.served_requests
            via={@via}
            bars={@served}
            request_calls={@request_calls}
            session_id={@session_id}
            marks={@marks}
            lane_kinds={@lane_kinds}
            clock={@clock}
          />
          <p :if={length(@served) < @turn.requests} class="mt-1 text-base-content/60">
            {delimit(@turn.requests - length(@served))} of these are outside the current filter.
          </p>
        </div>
      </div>
    </li>
    """
  end
end
