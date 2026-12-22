defmodule IxwayWeb.SessionReplay do
  @moduledoc """
  The session page's Replay tab: the session redrawn as its cast of agents,
  played back from the timestamps the observation plane already holds.

  ## What is drawn, and where it comes from

  Every agent is a card in its spawn tree (`Ixway.Observe.SessionAgents`),
  named for the task its spawn call stated and carrying its goal: the brief
  that call handed it, or for the main agent the session's own inferred
  purpose, marked as inferred. As the playhead moves, a card shows what that
  agent is doing at that instant:

  * the model serving its current request, and how routing reached it: the
    intent it asked for, the strategy that chose, and any attempt that failed
    on the way (`Ixway.Observe.Sessions.routes/1`). An agent is not one
    model: routing can serve one intent from several, through a capacity
    failover or a mid-session switch of strategy, so naming the agent by its
    most frequent model can be wrong for much of its life;
  * whether a request is in flight (thinking) or a tool is running, from the
    request's `requested_at`/`completed_at` and the call's issue and result
    instants (`Ixway.Observe.ToolCalls.for_session/1`);
  * the tool it last ran and how many times, and its running token totals;
  * what its current turn was for: the turn label, skipping check-ins
    (`Ixway.Observe.Extract.Insights.check_in?/1`), which say only that the
    harness asked the agent how it was doing.

  Under the stage is a scrubber of requests in flight over time, with idle
  stretches compressed, and beside it the turns as a story: repeats folded
  and check-ins hidden unless asked for.

  ## Only the data crosses the socket

  `payload/1` turns rows the page has already loaded into one compact map,
  and the page pushes it once per change (`replay_data`). The animation, the
  playhead and the layout run in the browser in the `SessionReplay` hook; the
  server never sends a frame. Times are milliseconds from the session's first
  request, so the payload carries no timestamps to parse.

  A request still running has no end; it is sent with a `nil` end and the
  payload's `now_ms`, so the replay can follow a live session to its edge.
  """

  use Phoenix.Component

  import IxwayWeb.CoreComponents, only: [icon: 1]

  import IxwayWeb.DashboardComponents, only: [info: 1]

  alias Ixway.Observe.Extract.Insights
  alias Ixway.Observe.MCPUsage
  alias IxwayWeb.{Drill, Metric}

  @doc """
  The replay's data: agents, models, requests, tool calls and turns, as
  arrays indexed into one another.

  Takes the page's own reads: `requests` (the timeline's rows, pending ones
  included), `calls` (`ToolCalls.for_session/1`), `turns` (the session path's
  turns), `roster` (`SessionAgents.roster/1`) and `now`; and optionally
  `routes` (`Sessions.routes/1`) and `main_goal`, the session's inferred
  purpose, which stands as the main agent's goal.

  A request row is `[agent, from, to, input, output, model, route, failed,
  first_byte, reasoning, text, tool, class]`: `route` indexes `routes`, each
  distinct way a request was routed; `failed` lists the attempts that did not
  relay before the one that did, as `[model, outcome, http_status, reason]`,
  or is `nil`; and `reasoning`, `text` and `tool` are the output tokens
  `Sessions.output_profile/1` attributes to each (optional input `profiles`),
  which is how a response's generation is split into reasoning, writing to
  the person and composing tool calls.

  A call row is `[agent, tool, issued, result, error?, spawned, purpose,
  result_chars, href]`, `purpose` being the call's extracted label (optional input
  `call_labels`, tool call id to summary) where the call tier labeled it.

  A turn row is `[agent, from, to, summary, activity, billed_tokens, check_in?,
  turn_id, href, reason, provisional?]`. A missing-label reason stays separate
  from the agent's summary; provisional labels describe observed work so far.

  ## Money and exits

  Optional input `costs` (`Sessions.request_costs/1`, request id to a
  `Decimal`, or `nil` for a request no price matched) adds a request's cost
  as the row's 14th element: a number, or `nil` for UNPRICED, which the
  replay draws as a dash and leaves out of every total. An agent row carries
  `cost`, the formatted sum of its priced requests (`nil` when it has none:
  absence, never "$0.00"), and `unpriced`, how many of its requests had no
  price.

  Optional input `session_id` makes every row an exit: a request row's 15th
  element, a turn row's 9th and a call row's 9th is the `IxwayWeb.Drill`
  href of the request, turn or call, so the browser never builds a link.
  Optional `via` is the session page's origin, which every exit carries so
  the reader stays in the space they came from (ADR-0216).
  """
  @spec payload(%{
          required(:requests) => [map()],
          required(:calls) => [map()],
          required(:turns) => [map()],
          required(:roster) => [map()],
          required(:now) => DateTime.t(),
          optional(:routes) => %{Ecto.UUID.t() => map()},
          optional(:main_goal) => String.t() | nil,
          optional(:profiles) => %{Ecto.UUID.t() => map()},
          optional(:call_labels) => %{term() => String.t()},
          optional(:costs) => %{Ecto.UUID.t() => Decimal.t() | nil},
          optional(:session_id) => Ecto.UUID.t(),
          optional(:via) => atom() | nil
        }) :: map()
  def payload(%{requests: []}) do
    %{
      agents: [],
      models: [],
      routes: [],
      requests: [],
      calls: [],
      turns: [],
      span_ms: 0,
      now_ms: nil
    }
  end

  def payload(%{requests: requests, calls: calls, turns: turns, roster: roster, now: now} = input) do
    origin = requests |> Enum.map(& &1.requested_at) |> Enum.min(DateTime)
    ms = &offset(&1, origin)
    index = roster |> Enum.with_index() |> Map.new(fn {m, i} -> {m.id, i} end)
    models = requests |> Enum.map(& &1.model) |> Enum.reject(&is_nil/1) |> Enum.uniq()
    now_ms = if Enum.any?(requests, &(&1[:pending?] == true)), do: ms.(now)
    routes_by_request = Map.get(input, :routes, %{})
    {routes, route_index} = route_table(requests, routes_by_request)
    session_id = input[:session_id]
    drill = Drill.linker(%{via: input[:via]})
    costs = Map.get(input, :costs, %{})
    totals_by_agent = agent_costs(requests, roster, costs)

    request_rows =
      request_rows(requests, %{
        agents: index,
        models: Map.new(Enum.with_index(models)),
        routes: routes_by_request,
        route_index: route_index,
        profiles: Map.get(input, :profiles, %{}),
        costs: costs,
        session_id: session_id,
        drill: drill,
        ms: ms
      })

    %{
      agents: Enum.map(roster, &agent_row(&1, index, input[:main_goal], totals_by_agent)),
      models: models,
      routes: routes,
      requests: request_rows,
      calls: call_rows(calls, index, ms, Map.get(input, :call_labels, %{}), session_id, drill),
      turns: turn_rows(turns, index, ms, session_id, drill),
      span_ms: span(request_rows, now_ms),
      now_ms: now_ms
    }
  end

  # A running request has no end yet, and says so with `nil`.
  defp request_rows(requests, ctx) do
    for r <- requests do
      ended = if r[:pending?], do: nil, else: ctx.ms.(r.completed_at || r.requested_at)
      route = Map.get(ctx.routes, r.id)
      profile = Map.get(ctx.profiles, r.id, %{reasoning: 0, text: 0, tool: 0})

      [
        Map.get(ctx.agents, r.agent_id),
        ctx.ms.(r.requested_at),
        ended,
        r.input_tokens || 0,
        r.output_tokens || 0,
        Map.get(ctx.models, r.model),
        route && Map.get(ctx.route_index, route_key(route)),
        route && failed_attempts(route.attempts),
        first_byte_ms(r, ctx.ms),
        profile.reasoning,
        profile.text,
        profile.tool,
        Map.get(r, :class),
        request_cost(ctx.costs, r),
        request_href(ctx.session_id, r, ctx.drill)
      ]
    end
  end

  defp first_byte_ms(request, ms) do
    case Map.get(request, :first_byte_at) do
      nil -> nil
      at -> ms.(at)
    end
  end

  # An exit only where the payload was told whose session this is.
  defp request_href(nil, _request, _drill), do: nil
  defp request_href(_session_id, request, drill), do: drill.({:request, request.id})

  # Each distinct way the session's requests were routed, once, in order of
  # first use: what was asked for, the intent, the strategy that decided and
  # why. Requests point into it rather than each carrying the strings.
  defp route_table(requests, routes_by_request) do
    keys =
      requests
      |> Enum.map(&Map.get(routes_by_request, &1.id))
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&route_key/1)
      |> Enum.uniq()

    table =
      Enum.map(keys, fn {requested, intent, reason, strategy, mode, fallback?} ->
        %{
          requested: requested,
          intent: intent,
          reason: reason,
          strategy: strategy && strategy |> String.split(".") |> List.last(),
          mode: mode,
          fallback: fallback?
        }
      end)

    {table, keys |> Enum.with_index() |> Map.new()}
  end

  defp route_key(route),
    do: {route.requested, route.intent, route.reason, route.strategy, route.mode, route.fallback?}

  # The attempts that did not relay before the one that did. A request that
  # relayed first time has none, and says so with `nil` rather than `[]` so
  # the common case costs the wire nothing.
  defp failed_attempts(attempts) do
    case Enum.reject(attempts || [], fn [_model, outcome | _] -> outcome == "relayed" end) do
      [] -> nil
      failed -> failed
    end
  end

  # A request's cost as a number for the browser to sum: `nil` when no price
  # matched, and for a request still running, which has not been priced.
  defp request_cost(costs, request) do
    case Map.get(costs, request.id) do
      %Decimal{} = cost -> Decimal.to_float(cost)
      nil -> nil
    end
  end

  # Per roster member: the exact sum of its priced requests and the count of
  # those that had no price. Summed as `Decimal`, formatted once.
  defp agent_costs(requests, roster, costs) do
    by_agent = Enum.group_by(requests, & &1.agent_id)

    Map.new(roster, fn member ->
      rows = Map.get(by_agent, member.id, [])
      priced = for r <- rows, %Decimal{} = c <- [Map.get(costs, r.id)], do: c

      unpriced =
        Enum.count(rows, &(&1[:pending?] != true and Map.get(costs, &1.id, :unknown) == nil))

      total =
        case priced do
          [] -> nil
          priced -> Metric.money(Enum.reduce(priced, &Decimal.add/2))
        end

      {member.id, {total, unpriced}}
    end)
  end

  defp agent_row(member, index, main_goal, costs) do
    {cost, unpriced} = Map.fetch!(costs, member.id)

    {goal, inferred?} =
      case {member.kind, Map.get(member, :goal)} do
        {"main", nil} -> {main_goal, main_goal != nil}
        {_kind, goal} -> {goal, false}
      end

    %{
      id: member.id,
      label: member.label,
      cost: cost,
      unpriced: unpriced,
      kind: member.kind,
      type: member.subagent_type,
      model: member.model,
      goal: goal,
      goal_inferred: inferred?,
      depth: member.depth,
      parent: Map.get(index, member.parent_id)
    }
  end

  # A call with no issue instant was never placed in time (no output walk
  # for the response that made it), so it has nowhere to be on the replay.
  defp call_rows(calls, index, ms, labels, session_id, drill) do
    for c <- calls, c.issued_at, Map.has_key?(index, c.agent_id) do
      [
        Map.fetch!(index, c.agent_id),
        MCPUsage.operation_label(c),
        ms.(c.issued_at),
        c.result_at && ms.(c.result_at),
        c.is_error == true,
        Map.get(index, c.spawned_agent_id),
        Map.get(labels, c.id),
        Map.get(c, :result_chars),
        session_id && drill.({:session, session_id, turn: Map.get(c, :turn_id), call: c.id})
      ]
    end
  end

  # Untimed turns have no instant to appear at. A turn is sent with its own
  # label and pipeline explanation stay separate: a missing label must not
  # masquerade as an agent's activity or fold with another missing label.
  defp turn_rows(turns, index, ms, session_id, drill) do
    for t <- turns, t.started_at, Map.has_key?(index, t.agent_id) do
      [
        Map.fetch!(index, t.agent_id),
        ms.(t.started_at),
        t.ended_at && ms.(t.ended_at),
        t.summary,
        t.activity,
        t.billed_tokens,
        Insights.check_in?(t),
        t.turn_id,
        session_id && drill.({:session, session_id, turn: t.turn_id}),
        Map.get(t, :reason),
        Map.get(t, :provisional?, false)
      ]
    end
  end

  defp span(rows, now_ms) do
    rows
    |> Enum.flat_map(fn [_agent, t0, t1 | _rest] -> [t0, t1] end)
    |> Enum.reject(&is_nil/1)
    |> then(&[now_ms || 0 | &1])
    |> Enum.max()
  end

  defp offset(%DateTime{} = at, origin), do: DateTime.diff(at, origin, :millisecond)

  attr :id, :string, default: "session-replay"

  @doc """
  The replay's frame. The hook owns everything inside it once mounted
  (`phx-update="ignore"`), so the server renders the empty structure and the
  data arrives as a `replay_data` event.
  """
  @spec replay(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def replay(assigns) do
    ~H"""
    <div id={@id} phx-hook="SessionReplay" phx-update="ignore" class="replay grid gap-3">
      <%!--
        The frame is what Expand lays over the page. It is a child of the hooked
        element, not the element itself: LiveView may still write the hooked
        element's own attributes on a patch, but never its children's.
      --%>
      <div data-replay-frame class="replay-frame grid gap-3 xl:grid-cols-[minmax(0,1fr)_22rem]">
        <div class="grid min-w-0 gap-3">
          <section data-replay-cast class="rounded-box border border-base-300 bg-base-100 shadow-sm">
            <div class="flex flex-wrap items-center justify-between gap-2 border-b border-base-300 px-4 py-2">
              <div data-replay-now class="replay-now">Loading the session…</div>
              <div class="flex items-center gap-3">
                <%!-- The one place the instrument's instructions live. --%>
                <.info label="How to use the replay" align={:end}>
                  Click an agent to see it up close. Scroll to zoom the graph (far out an agent is a
                  glyph, closer a card, closest its full view) and drag to pan. Drag the heartbeat
                  to move the playhead; a ⋯ marks idle time compressed to a moment. The tape lists
                  every exchange up to the playhead, newest first. Costs are the ledger's: a request
                  no price matched shows a dash and is left out of every total.
                </.info>
                <div class="join" role="group" aria-label="Show the agents as">
                  <button data-replay-cast-view="graph" type="button" class="btn btn-xs join-item">
                    Graph
                  </button>
                  <button data-replay-cast-view="cards" type="button" class="btn btn-xs join-item">
                    Cards
                  </button>
                </div>
              </div>
            </div>
            <div data-replay-cards class="replay-stage-scroll">
              <div data-replay-stage class="replay-stage">
                <svg data-replay-edges class="replay-edges" aria-hidden="true"></svg>
              </div>
            </div>
            <%!--
              Zoomable: the wheel or a pinch zooms around the pointer, a drag
              pans, and each agent shows more the closer it is — a ring and a
              name far out, its current turn mid-way, its goal, running tool
              and tools close up. The legend is for the far view's marks.
            --%>
            <div data-replay-graph-box class="replay-graph-box" hidden>
              <div data-graph-legend class="replay-graph-legend"></div>
              <div class="replay-graph-view">
                <svg
                  data-replay-graph
                  class="replay-graph"
                  role="group"
                  aria-label="Every agent in its spawn tree"
                ></svg>
                <div class="replay-graph-tools">
                  <button data-graph-zoom="in" type="button" class="btn btn-xs" title="Zoom in">
                    +
                  </button>
                  <button data-graph-zoom="out" type="button" class="btn btn-xs" title="Zoom out">
                    −
                  </button>
                  <button
                    data-graph-zoom="fit"
                    type="button"
                    class="btn btn-xs"
                    title="Fit the tree"
                  >
                    Fit
                  </button>
                  <button
                    data-graph-legend-toggle
                    type="button"
                    class="btn btn-xs"
                    title="Show or hide what the colours mean"
                    aria-pressed="true"
                  >
                    Legend
                  </button>
                  <button
                    data-replay-expand
                    type="button"
                    class="btn btn-xs"
                    title="Expand the replay to the whole window (Esc to return)"
                    aria-pressed="false"
                  >
                    ⤢
                  </button>
                </div>
              </div>
            </div>
          </section>

          <.anatomy />

          <section class="rounded-box border border-base-300 bg-base-100 px-4 py-3 shadow-sm">
            <div class="flex flex-wrap items-center gap-2">
              <button data-replay-play type="button" class="btn btn-sm btn-primary w-24">Play</button>
              <div data-replay-speeds class="join" role="group" aria-label="Playback speed"></div>
              <button data-replay-next type="button" class="btn btn-sm btn-ghost">
                Next spawn
              </button>
              <button data-replay-prev-you type="button" class="btn btn-sm btn-ghost" hidden>
                ◀ Your last message
              </button>
              <button data-replay-next-you type="button" class="btn btn-sm btn-ghost" hidden>
                Your next message ▶
              </button>
              <button data-replay-end type="button" class="btn btn-sm btn-ghost">End</button>
              <button
                data-replay-expand
                type="button"
                class="btn btn-sm btn-ghost"
                title="Expand the replay to the whole window (Esc to return)"
                aria-pressed="false"
              >
                Expand
              </button>
              <div
                data-replay-legend
                class="ml-auto flex flex-wrap gap-3 text-xs text-base-content/60"
              >
              </div>
            </div>
            <svg
              data-replay-track
              class="replay-track mt-2"
              role="slider"
              tabindex="0"
              aria-label="Playhead: requests in flight over the session"
            ></svg>
          </section>
        </div>

        <section class="min-w-0 rounded-box border border-base-300 bg-base-100 shadow-sm">
          <div class="flex flex-wrap items-center justify-between gap-2 border-b border-base-300 px-4 py-2">
            <div>
              <div class="text-sm font-semibold">Story</div>
              <div data-replay-story-note class="text-xs text-base-content/60"></div>
            </div>
            <label class="flex items-center gap-1.5 text-xs text-base-content/70">
              <input data-replay-check-ins type="checkbox" class="checkbox checkbox-xs" />
              Show check-ins
            </label>
          </div>
          <div data-replay-goal class="replay-goal-box" hidden></div>
          <div data-replay-story class="replay-story"></div>
        </section>
      </div>
    </div>
    """
  end

  # One agent up close (`assets/js/session_anatomy.js`): where its time went,
  # the loop between you, it and its tools, the tape of what happened, and the
  # heartbeat that doubles as the scrubber. Hidden until an agent is opened.
  defp anatomy(assigns) do
    ~H"""
    <section data-replay-anatomy class="grid gap-3" hidden>
      <div class="rounded-box border border-base-300 bg-base-100 shadow-sm">
        <div class="flex flex-wrap items-start justify-between gap-3 border-b border-base-300 px-4 py-2">
          <div class="min-w-0 flex-1 basis-64">
            <div class="flex flex-wrap items-center gap-2">
              <span data-anatomy-name class="text-sm font-semibold"></span>
              <span data-anatomy-kind class="replay-kind"></span>
            </div>
            <p data-anatomy-goal class="replay-goal anatomy-goal"></p>
          </div>
          <button
            data-anatomy-back
            type="button"
            class="btn btn-sm btn-outline shrink-0"
            hidden
          >
            <.icon name="hero-arrow-left" class="size-4" /> Back to all agents
          </button>
        </div>
        <div class="grid gap-2 px-4 py-3">
          <div class="flex flex-wrap items-baseline justify-between gap-2 text-sm">
            <span data-anatomy-budget-title></span>
            <span data-anatomy-idle class="text-xs text-base-content/60"></span>
          </div>
          <div data-anatomy-bar class="anatomy-bar"></div>
          <div data-anatomy-keys class="flex flex-wrap gap-x-4 gap-y-1"></div>
        </div>
      </div>

      <div class="grid gap-3 xl:grid-cols-[minmax(0,1.1fr)_minmax(0,1fr)]">
        <div class="min-w-0 rounded-box border border-base-300 bg-base-100 shadow-sm">
          <div class="flex flex-wrap items-center justify-between gap-2 border-b border-base-300 px-4 py-2">
            <span data-anatomy-clock class="replay-clock"></span>
            <span class="text-xs text-base-content/60">You, the agent, and its tools</span>
          </div>
          <svg
            data-anatomy-loop
            class="anatomy-loop"
            viewBox="0 0 640 400"
            role="img"
            aria-label="The agent at the playhead, its tools and you"
          ></svg>
          <p data-anatomy-now class="anatomy-now"></p>
        </div>
        <div class="min-w-0 rounded-box border border-base-300 bg-base-100 shadow-sm">
          <div class="flex flex-wrap items-center justify-between gap-2 border-b border-base-300 px-4 py-2">
            <span class="text-sm font-semibold">The tape</span>
          </div>
          <div data-anatomy-tape class="anatomy-tape"></div>
        </div>
      </div>

      <div class="relative rounded-box border border-base-300 bg-base-100 px-4 py-3 shadow-sm">
        <div class="mb-1 flex flex-wrap items-baseline justify-between gap-2">
          <span class="text-sm font-semibold">Heartbeat</span>
          <span data-anatomy-cost class="replay-cost-total font-mono text-xs"></span>
        </div>
        <canvas
          data-anatomy-ribbon
          class="anatomy-ribbon"
          tabindex="0"
          aria-label="Heartbeat: what the agent was doing over the session"
        ></canvas>
        <div data-anatomy-tip class="anatomy-tip" hidden></div>
      </div>
    </section>
    """
  end
end
