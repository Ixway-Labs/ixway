import assert from "node:assert/strict"
import {test} from "node:test"
import {buildModel} from "./session_replay.js"
import {YOU_GAP_MS, budget, duration, family, segments, share, tapeEvents, tokens} from "./session_anatomy.js"

// One agent: a response that reasons and calls a tool, the tool's round trip,
// a reply to the person, a long silence, the person's next message, and a
// tool that asks the person something.
// Request rows: [agent, from, to, in, out, model, route, failed, first_byte, reasoning, text, tool, class]
// Call rows:    [agent, tool, issued, result, error, spawned, purpose, result_chars]
const payload = {
  agents: [{label: "main", kind: "main", type: null, model: "luna", depth: 0, parent: null, goal: "Build it.", goal_inferred: true}],
  models: ["luna"],
  routes: [],
  requests: [
    [0, 0, 1000, 500, 100, 0, null, null, 200, 50, 0, 50, null],
    [0, 1300, 2000, 900, 40, 0, null, null, 1400, 0, 40, 0, null],
    [0, 2000 + YOU_GAP_MS + 5000, 2000 + YOU_GAP_MS + 6000, 1200, 20, 0, null, null, null, 0, 0, 20, null],
  ],
  calls: [
    [0, "read", 1000, 1300, false, null, "Read the router to find the replay route.", 4200],
    [0, "ask_user", 2000 + YOU_GAP_MS + 6000, 2000 + YOU_GAP_MS + 9000, false, null, null, 30],
  ],
  turns: [],
  span_ms: 2000 + YOU_GAP_MS + 9000,
  now_ms: null,
}

const agent = () => buildModel(payload).agents[0]

test("a response splits into waiting, reasoning, writing and composing by what it produced", () => {
  const {segs} = segments(agent())
  const first = segs.filter(s => s.lane === 1 && s.r.t0 === 0).map(s => [s.kind, s.s, s.e])
  // 200ms to first byte; half the output was reasoning; the rest was a tool call.
  assert.deepEqual(first, [["wait", 0, 200], ["reason", 200, 600], ["compose", 600, 1000]])
  const second = segs.filter(s => s.lane === 1 && s.r.t0 === 1300).map(s => s.kind)
  assert.deepEqual(second, ["wait", "write"])
})

test("a reply followed by a long silence is time waiting on you, and the next request is your message", () => {
  const {segs, youMsgs} = segments(agent())
  const you = segs.filter(s => s.kind === "you")
  assert.deepEqual(you.map(s => [s.s, s.e]), [[2000, 2000 + YOU_GAP_MS + 5000]])
  assert.deepEqual(youMsgs, [0, 2000 + YOU_GAP_MS + 5000])
})

test("a response with calls is never read as a reply, even with no tool tokens counted", () => {
  const m = buildModel({
    ...payload,
    // The first response's output was not walked: no tool tokens, but its call is known.
    requests: [[0, 0, 1000, 500, 10, 0, null, null, 100, 0, 0, 0, null], [0, 1000 + YOU_GAP_MS * 2, 1000 + YOU_GAP_MS * 2 + 100, 1, 1, 0, null, null, null, 0, 1, 0, null]],
    calls: [[0, "bash", 1000, 1000 + YOU_GAP_MS * 2, false, null, null, 10]],
  })
  assert.equal(segments(m.agents[0]).segs.filter(s => s.kind === "you").length, 0)
})

test("a tool that asks the person is drawn on your lane, not the tools'", () => {
  const {segs} = segments(agent())
  const ask = segs.find(s => s.c?.tool === "ask_user")
  assert.equal(ask.lane, 0)
  assert.equal(ask.kind, "ask")
  assert.equal(family("AskUserQuestion"), "you")
  assert.equal(family("Read"), "look")
  assert.equal(family("apply_patch"), "change")
})

test("each second is counted once, for the most specific thing happening in it", () => {
  // A tool running beside a model write: the write wins the overlap.
  const segs = [
    {lane: 1, s: 0, e: 3000, kind: "write"},
    {lane: 2, s: 2000, e: 5000, kind: "run"},
    {lane: 0, s: 5000, e: 9000, kind: "you"},
  ]
  const {total, idle} = budget(segs, 0, 12000)
  assert.deepEqual(total, {write: 4, run: 2, you: 4})
  assert.equal(idle, 3)
})

test("the tape carries each call's extracted purpose and what came back", () => {
  const a = agent()
  const ev = tapeEvents(a, segments(a).youMsgs)
  const read = ev.find(e => e.tool === "read")
  assert.equal(read.purpose, "Read the router to find the replay route.")
  assert.match(read.what, /300ms · 4\.2k chars back/)
  assert.deepEqual(ev.map(e => e.kind), ["you", "reason", "look", "write", "you", "ask"])
})

test("a subagent never waits on you: its quiet stretches are its parent's to explain", () => {
  const m = buildModel({
    ...payload,
    agents: [payload.agents[0], {label: "child", kind: "subagent", type: null, model: "luna", depth: 1, parent: 0}],
    requests: [[1, 0, 1000, 1, 1, 0, null, null, 100, 0, 10, 0, null], [1, 1000 + YOU_GAP_MS * 3, 1000 + YOU_GAP_MS * 3 + 100, 1, 1, 0, null, null, null, 0, 1, 0, null]],
    calls: [],
  })
  const {segs, youMsgs} = segments(m.agents[1])
  assert.equal(segs.filter(s => s.kind === "you").length, 0)
  assert.deepEqual(youMsgs, [])
})

test("token, duration and share forms match the Elixir formatters", () => {
  assert.equal(tokens(0), "0")
  assert.equal(tokens(999), "999")
  assert.equal(tokens(1000), "1k")
  assert.equal(tokens(12300), "12.3k")
  assert.equal(tokens(1234567), "1.23M")
  assert.equal(tokens(999999), "1M")
  assert.equal(duration(412), "412ms")
  assert.equal(duration(1500), "1.5s")
  assert.equal(duration(59960), "1m 00s")
  assert.equal(duration(65000), "1m 05s")
  assert.equal(duration(3661000), "1h 01m")
  assert.equal(share(1, 8), "12.5%")
  assert.equal(share(1, 0), "—")
})
