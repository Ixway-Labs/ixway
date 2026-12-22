import assert from "node:assert/strict"
import {test} from "node:test"
import {LOD, layoutTree, lodFor, toolMix, wrap} from "./session_graph.js"

// main spawns a and b; a spawns c and d.
const agents = [
  {i: 0, parent: null, start: 0},
  {i: 1, parent: 0, start: 10},
  {i: 2, parent: 0, start: 20},
  {i: 3, parent: 1, start: 30},
  {i: 4, parent: 1, start: 40},
]

test("each leaf takes a row, and a parent sits level with the middle of its children", () => {
  const {pos, rows, height} = layoutTree(agents, {width: 1200, rowH: 100})
  const row = i => pos.get(i).row
  assert.equal(rows, 3)
  assert.deepEqual([row(3), row(4), row(2)], [0, 1, 2])
  assert.equal(row(1), 0.5)
  assert.equal(row(0), (0.5 + 2) / 2)
  assert.equal(height, 50 + 3 * 100)
})

test("depth runs left to right, one column per generation", () => {
  const {pos} = layoutTree(agents, {width: 1200, rowH: 100})
  const x = i => pos.get(i).x
  assert.ok(x(0) < x(1) && x(1) < x(3))
  assert.equal(x(1), x(2))
  assert.equal(x(3), x(4))
})

test("a narrow column never squeezes generations together", () => {
  const {pos} = layoutTree(agents, {width: 300, rowH: 100, colMin: 210})
  assert.equal(pos.get(1).x - pos.get(0).x, 210)
})

test("parent cycles and missing parents leave every agent drawable", () => {
  const {pos, rows} = layoutTree([
    {i: 0, parent: 0, start: 0},
    {i: 1, parent: 2, start: 1},
    {i: 2, parent: 1, start: 2},
    {i: 3, parent: 99, start: 3},
  ], {width: 1200, rowH: 100})

  assert.equal(pos.size, 4)
  assert.equal(rows, 3)
  assert.equal(pos.get(0).x, pos.get(1).x)
  assert.ok(pos.get(2).x > pos.get(1).x)
  assert.equal(pos.get(3).x, pos.get(0).x)
})

test("text wraps at word boundaries, and says when it was cut", () => {
  assert.deepEqual(wrap("Trace the existing Analyze flow end to end", 20, 3), ["Trace the existing", "Analyze flow end to", "end"])
  assert.deepEqual(wrap("Trace the existing Analyze flow end to end", 20, 2), ["Trace the existing", "Analyze flow end to…"])
  assert.deepEqual(wrap("short", 20, 2), ["short"])
  assert.deepEqual(wrap("", 20, 2), [])
  // A word longer than a line is clipped, never overflowed.
  assert.deepEqual(wrap("x".repeat(30), 10, 1), ["xxxxxxxxx…"])
})

test("the zoom decides how much a node shows", () => {
  assert.equal(lodFor(0.1), "far")
  assert.equal(lodFor(LOD.mid - 0.01), "far")
  assert.equal(lodFor(LOD.mid), "mid")
  assert.equal(lodFor(LOD.near - 0.01), "mid")
  assert.equal(lodFor(LOD.near), "near")
  assert.equal(lodFor(2.4), "near")
})

test("the donut is time in each kind of tool by now, as shares, never asking-you time", () => {
  const calls = [
    {tool: "Read", t0: 0, t1: 1000},
    {tool: "Bash", t0: 1000, t1: 4000},
    {tool: "ask_user", t0: 4000, t1: 9000},
    {tool: "Edit", t0: 9000, t1: 10000},
  ]
  assert.deepEqual(toolMix(calls, 4000), [{kind: "look", share: 0.25}, {kind: "run", share: 0.75}])
  // A call still running counts up to now.
  assert.deepEqual(toolMix(calls, 2500).map(x => [x.kind, x.share]), [["look", 0.4], ["run", 0.6]])
  assert.deepEqual(toolMix([], 1000), [])
})
