import assert from "node:assert/strict"
import {test} from "node:test"
import {GAP_MS, GAP_SHOWN_MS, attemptText, buildModel, describeRoute, momentUrl, restoreMoment, routeEvents, stateAt, storyRows, timeWarp} from "./session_replay.js"
import {costAt, costLabel, costNote, tapeEvents, usd} from "./session_anatomy.js"

// Two agents: main spawns a subagent at 1s, which reads a file, errors once,
// and checks in twice in a row before finishing.
const payload = {
  agents: [
    {label: "main", kind: "main", type: null, model: "claude-opus-5", depth: 0, parent: null},
    {label: "Trace the flow", kind: "subagent", type: "Explore", model: "claude-sonnet-5", depth: 1, parent: 0},
  ],
  models: ["claude-opus-5", "claude-sonnet-5"],
  requests: [
    [0, 0, 900, 1000, 50, 0],
    [1, 1200, 2000, 400, 20, 1],
    [1, 2500, 3000, 600, 30, 1],
  ],
  calls: [
    [0, "Agent", 1000, 3100, false, 1],
    [1, "Read", 2000, 2400, false, null],
    [1, "Bash", 2400, 2450, true, null],
  ],
  turns: [
    [1, 1200, 2400, "Traced the request flow.", "explore", 400, false, "t1"],
    [1, 2500, 2600, "Asked how it was doing.", "converse", 10, true, "t2"],
    [1, 2600, 2700, "Asked how it was doing.", "converse", 10, true, "t3"],
  ],
  span_ms: 3100,
  now_ms: null,
}

test("missing-label reasons remain separate from summaries and provisional labels do not fold into complete ones", () => {
  const reason = "not labeled — content is unavailable for backfill"
  const m = buildModel({...payload, turns: [
    [0, 0, 100, null, null, 100, false, "missing-1", null, reason, false],
    [0, 100, 200, null, null, 100, false, "missing-2", null, reason, false],
    [0, 200, 300, "Inspected the router.", "explore", 100, false, "observed", null, null, true],
    [0, 300, 400, "Inspected the router.", "explore", 100, false, "complete", null, null, false],
  ]})
  const rows = storyRows(m.agents)
  assert.equal(rows.length, 4)
  assert.equal(rows[0].text, null)
  assert.equal(rows[0].reason, reason)
  assert.equal(rows[2].provisional, true)
  assert.equal(rows[3].provisional, false)
})

test("a subagent appears when its spawning call is issued, not at its first request", () => {
  const m = buildModel(payload)
  assert.equal(m.agents[1].start, 1000)
  assert.equal(stateAt(m.agents[1], 999).visible, false)
  assert.equal(stateAt(m.agents[1], 1000).visible, true)
})

test("an invalid parent cannot put an agent among its own children", () => {
  const agents = [payload.agents[0], {...payload.agents[1], parent: 1}]
  const m = buildModel({...payload, agents})

  assert.equal(m.agents[1].parent, null)
  assert.deepEqual(m.agents.map(a => a.kids), [[], []])
  assert.equal(m.agents[1].start, 1000)
})

test("an agent's state reads what is in flight and what it has finished", () => {
  const sub = buildModel(payload).agents[1]

  const thinking = stateAt(sub, 1600)
  assert.equal(thinking.thinking, true)
  assert.equal(thinking.active, true)
  assert.equal(thinking.running, null)

  const reading = stateAt(sub, 2100)
  assert.equal(reading.running.tool, "Read")
  assert.equal(reading.requests, 1)
  assert.equal(reading.inp, 400)

  const failed = stateAt(sub, 2460)
  assert.equal(failed.fault.tool, "Bash")
  assert.equal(failed.counts.Bash, 1)

  assert.equal(stateAt(sub, 3000).done, true)
  assert.equal(stateAt(sub, 3000).inp, 1000)
})

test("a check-in never displaces the turn that did the work", () => {
  const sub = buildModel(payload).agents[1]
  assert.equal(stateAt(sub, 2650).turn.text, "Traced the request flow.")
})

test("the story hides check-ins unless asked, and folds an agent's repeats", () => {
  const m = buildModel(payload)
  assert.deepEqual(storyRows(m.agents).map(r => r.text), ["Traced the request flow."])

  const all = storyRows(m.agents, {checkIns: true})
  assert.deepEqual(all.map(r => [r.text, r.repeats]), [
    ["Traced the request flow.", 1],
    ["Asked how it was doing.", 2],
  ])
  assert.equal(all[1].billed, 20)
})

test("the story narrows to one agent", () => {
  const m = buildModel(payload)
  assert.deepEqual(storyRows(m.agents, {agent: 0}), [])
})

test("an idle gap longer than the threshold is compressed, and nothing shorter is", () => {
  const idle = GAP_MS * 5
  const w = timeWarp([[0, 1000], [1000 + idle, 2000 + idle], [2100 + idle, 2200 + idle]], 2200 + idle)

  assert.equal(w.gaps.length, 1)
  assert.equal(w.shownSpan, 1000 + GAP_SHOWN_MS + 1200)
  assert.equal(w.warp(1000 + idle), 1000 + GAP_SHOWN_MS)
  // The short gap between the last two bursts plays at its own length.
  assert.equal(w.warp(2100 + idle) - w.warp(2000 + idle), 100)
  // And the map inverts.
  assert.equal(w.unwarp(w.warp(1500 + idle)), 1500 + idle)
})

test("a running request ends at the payload's now, so a live session has an edge", () => {
  const live = {...payload, requests: [...payload.requests, [0, 3000, null, 10, 0, 0]], now_ms: 5000, span_ms: 5000}
  const m = buildModel(live)
  assert.equal(m.live, true)
  assert.equal(m.end, 5000)
  assert.equal(stateAt(m.agents[0], 5000).done, false)
  assert.equal(stateAt(m.agents[0], 4000).thinking, true)
})

// An intent served by three models: declared order until a capacity failover,
// back to the first choice, then a strategy that picks per request.
const routed = {
  agents: [{label: "main", kind: "main", type: null, model: "luna", depth: 0, parent: null, goal: "Build the replay.", goal_inferred: true}],
  models: ["luna", "flash", "sol"],
  routes: [
    {requested: "ixway/frontier", intent: "ixway/frontier", reason: "declared_order", strategy: "Live", mode: "enforce", fallback: false},
    {requested: "ixway/frontier", intent: "ixway/frontier", reason: "strategy", strategy: "SystemOne", mode: "enforce", fallback: false},
  ],
  requests: [
    [0, 0, 100, 10, 1, 0, 0, null],
    [0, 200, 300, 10, 1, 1, 0, [["luna", "capacity", null, "codex_account_unavailable"], ["sol", "capacity", null, null]]],
    [0, 400, 500, 10, 1, 0, 0, null],
    [0, 600, 700, 10, 1, 2, 1, null],
    [0, 800, 900, 10, 1, 0, 1, null],
  ],
  calls: [],
  turns: [],
  span_ms: 900,
  now_ms: null,
}

test("the model on a card is the one serving at the playhead, and switches are counted", () => {
  const main = buildModel(routed).agents[0]
  assert.equal(stateAt(main, 50).serving.model, 0)
  assert.equal(stateAt(main, 250).serving.model, 1)
  assert.equal(stateAt(main, 650).serving.model, 2)
  assert.equal(stateAt(main, 650).switches, 3)
  assert.equal(stateAt(main, 250).serving.failed.length, 2)
})

test("a route is described by what decided it, and names what was asked for when it differs", () => {
  const [declared, strategy] = routed.routes
  assert.equal(describeRoute(declared, "luna").short, "declared order")
  assert.equal(describeRoute(strategy, "sol").short, "SystemOne")
  assert.equal(describeRoute(strategy, "sol").long, "asked for ixway/frontier · chosen by SystemOne")
  assert.equal(describeRoute({...strategy, fallback: true}, "sol").long, "asked for ixway/frontier · chosen by SystemOne · strategy fell back")
  assert.equal(describeRoute(null, "sol"), null)
})

test("a failed attempt reads as what happened to which model", () => {
  assert.equal(attemptText(["luna", "capacity", null, "codex_account_unavailable"]), "luna at capacity (codex_account_unavailable)")
  assert.equal(attemptText(["glm", "upstream_error", "429", null]), "glm upstream error 429")
})

test("routing events mark a failover, the recovery and a change of strategy, not every model switch", () => {
  const events = routeEvents(buildModel(routed))
  assert.deepEqual(events.map(e => [e.kind, e.t0]), [["failover", 200], ["recovered", 400], ["route", 600]])
  assert.match(events[0].text, /Failover: luna at capacity \(codex_account_unavailable\), sol at capacity; served by flash/)
  assert.match(events[1].text, /Recovered after 1 request failed over: luna/)
  assert.match(events[2].text, /SystemOne now decides \(was declared order\)/)
})

test("a failover is one episode however its failures vary", () => {
  const varied = {
    ...routed,
    requests: [
      [0, 0, 100, 10, 1, 1, 0, [["luna", "capacity", null, null], ["glm", "connect_error", null, null]]],
      [0, 200, 300, 10, 1, 1, 0, [["luna", "capacity", null, null]]],
      [0, 400, 500, 10, 1, 0, 0, null],
    ],
  }
  assert.deepEqual(routeEvents(buildModel(varied)).map(e => e.kind), ["failover", "recovered"])
  assert.match(routeEvents(buildModel(varied))[1].text, /after 2 requests/)
})

test("the story interleaves routing events with the turns by time", () => {
  const m = buildModel({...routed, turns: [[0, 300, 350, "Built the scrubber.", "implement", 5, false, "t"]]})
  const rows = storyRows(m.agents, {events: routeEvents(m)})
  assert.deepEqual(rows.map(r => r.event ? r.kind : r.text), ["failover", "Built the scrubber.", "recovered", "route"])
})

test("a fork has nothing from before it was spawned: the copied history is its parent's", () => {
  const m = buildModel({
    agents: [
      {label: "main", kind: "main", type: null, model: "opus", depth: 0, parent: null},
      {label: "Research the APIs", kind: "subagent", type: "fork", model: "opus", depth: 1, parent: 0},
    ],
    models: ["opus"],
    routes: [],
    requests: [[0, 0, 500, 1, 1, 0], [0, 4000, 4500, 1, 1, 0], [1, 5100, 6000, 1, 1, 0]],
    calls: [
      [0, "Agent", 5000, 9000, false, 1],
      // Filed under the fork by its copied history, issued long before it.
      [1, "Bash", 400, 600, false, null],
      [1, "WebSearch", 6000, 6500, false, null],
    ],
    turns: [[1, 300, 450, "Created a Python test file.", "implement", 1, false, "old"], [1, 5100, 6000, "Searched job boards.", "research", 1, false, "new"]],
    span_ms: 9000,
    now_ms: null,
  })
  const fork = m.agents[1]
  assert.equal(fork.start, 5000)
  assert.deepEqual(fork.calls.map(c => c.tool), ["WebSearch"])
  assert.deepEqual(fork.turns.map(t => t.turnId), ["new"])
})

// -- money --------------------------------------------------------------------

// Request rows end `…, cost, href`; a null cost is a request no price matched.
const priced = {
  agents: [{id: "a-main", label: "main", kind: "main", type: null, model: "m", depth: 0, parent: null}],
  models: ["m"],
  requests: [
    [0, 0, 1000, 10, 1, 0, null, null, null, 0, 0, 0, null, 1.5, "/requests/r1"],
    [0, 2000, 3000, 10, 1, 0, null, null, null, 0, 0, 0, null, null, "/requests/r2"],
    [0, 4000, 5000, 10, 1, 0, null, null, null, 0, 0, 0, null, 0.25, "/requests/r3"],
  ],
  calls: [[0, "Read", 500, 600, false, null, null, null, "/sessions/s?call=c1"]],
  turns: [[0, 0, 900, "Read it.", "explore", 5, false, "t1", "/sessions/s?turn=t1"]],
  span_ms: 5000,
  now_ms: null,
}

test("the running cost sums priced requests as they finish, and an unpriced one adds nothing", () => {
  const agent = buildModel(priced).agents[0]
  assert.deepEqual(costAt(agent, 500), {cost: 0.75, priced: 1, unpriced: 0})
  assert.deepEqual(costAt(agent, 1000), {cost: 1.5, priced: 1, unpriced: 0})
  // The unpriced request has started: counted, not summed.
  assert.deepEqual(costAt(agent, 2500), {cost: 1.5, priced: 1, unpriced: 1})
  assert.deepEqual(costAt(agent, 6000), {cost: 1.75, priced: 2, unpriced: 1})
})

test("nothing priced so far is a dash, never $0.00", () => {
  const agent = buildModel({...priced, requests: [priced.requests[1]]}).agents[0]
  const spent = costAt(agent, 4000)
  assert.equal(spent.priced, 0)
  assert.equal(costLabel(spent), "—")
  assert.match(costNote(spent), /1 unpriced request is not included/)
  assert.equal(costNote(costAt(buildModel(priced).agents[0], 500)), "")
  // A measured zero is a price, and says so.
  assert.equal(usd(0), "$0.00")
})

test("money reads like the money cell: cents, grouping, and never a sub-cent amount as free", () => {
  assert.equal(usd(1234.5), "$1,234.50")
  assert.equal(usd(0.004), "<$0.01")
  assert.equal(usd(-0.004), "−<$0.01")
  assert.equal(usd(-12.3), "−$12.30")
  assert.equal(usd(-1234.567), "−$1,234.57")
  assert.equal(usd(0.005), "$0.01")
  assert.equal(usd(null), "—")
})

// -- exits --------------------------------------------------------------------

test("story rows, routing events, tape entries and calls carry the hrefs the server built", () => {
  const m = buildModel(priced)
  assert.equal(storyRows(m.agents)[0].href, "/sessions/s?turn=t1")
  const tape = tapeEvents(m.agents[0], [])
  assert.equal(tape.find(e => e.tool === "Read").href, "/sessions/s?call=c1")

  const failed = buildModel({
    ...priced,
    requests: [[0, 0, 100, 1, 1, 0, null, [["m2", "capacity", null, null]], null, 0, 0, 0, null, null, "/requests/r9"]],
  })
  assert.equal(routeEvents(failed).find(e => e.kind === "failover").href, "/requests/r9")
})

// -- the moment in the address -------------------------------------------------

test("a moment is merged into the address without losing the view, filters or hash", () => {
  assert.equal(
    momentUrl("https://x.test/sessions/s1?view=replay&status=ok#top", {seconds: 134.9, agentId: "a-sub"}),
    "/sessions/s1?view=replay&status=ok&t=134&agent=a-sub#top",
  )
})

test("moving on replaces the moment rather than stacking it, and no agent clears the agent", () => {
  const first = momentUrl("https://x.test/sessions/s1?view=replay", {seconds: 10, agentId: "a-sub"})
  assert.equal(momentUrl(`https://x.test${first}`, {seconds: 20, agentId: null}), "/sessions/s1?view=replay&t=20")
  assert.equal(momentUrl("https://x.test/sessions/s1", {seconds: -3, agentId: null}), "/sessions/s1?t=0")
})

test("a link's moment places the playhead and the agent, and holds playback", () => {
  const m = buildModel({...payload, agents: payload.agents.map((a, i) => ({...a, id: `a${i}`}))})
  const there = restoreMoment({t: 2, agent: "a1"}, m)
  assert.equal(there.agent, 1)
  assert.equal(there.w, m.warp(2000))
  assert.equal(there.held, true)
  // An agent the session does not have, and a time past its end, are not errors.
  assert.deepEqual(restoreMoment({t: null, agent: "gone"}, m), {agent: null, w: null, held: false})
  assert.equal(restoreMoment({t: 9999, agent: null}, m).w, m.warp(m.end))
  assert.deepEqual(restoreMoment(null, m), {agent: null, w: null, held: false})
})
