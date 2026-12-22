import assert from "node:assert/strict"
import {test} from "node:test"
import {ROUTES, lengthAt, moving, packetRate, route, slice} from "./flow_mark.js"

test("routes run tip to junction to junction to tip, along the kit's construction", () => {
  // Each arm is 16.166 units and the bridge 15.834: the kit's 80.5 for the
  // whole mark is four arms and one bridge.
  const r = route("TL", "BR")
  assert.ok(Math.abs(r.j1 - 16.166) < 0.01)
  assert.ok(Math.abs(r.j2 - r.j1 - 15.834) < 0.01)
  assert.ok(Math.abs(4 * r.j1 + (r.j2 - r.j1) - 80.5) < 0.05)
  assert.deepEqual(ROUTES.map(x => [x.pts[0], x.pts[3]]), [
    [[8, 10], [40, 10]], [[8, 10], [40, 38]], [[8, 38], [40, 10]], [[8, 38], [40, 38]]
  ])
})

test("a slice that spans a junction bends at it", () => {
  const r = route("BL", "TR")
  assert.equal(slice(r, r.j1 - 2, r.j1 + 2), "M15.08 25.73L16.08 24L18.08 24")
  // Clamped to the route, so a packet entering or leaving never draws past a tip.
  assert.equal(slice(r, -5, 0), "M8 38L8 38")
})

test("no observed traffic is a still mark; the busy end is capped", () => {
  for (const idle of [0, "0", "", undefined, null, -3, "nope"]) assert.equal(packetRate(idle), 0)
  assert.ok(packetRate(0.1) > 0)
  assert.ok(packetRate(10) > packetRate(1))
  assert.equal(packetRate(1e6), 6)
})

test("a packet is a dash until the bridge and a dot after it", () => {
  const r = route("TL", "TR")
  assert.equal(lengthAt(r, r.j1 - 1, 8), 8)
  assert.ok(Math.abs(lengthAt(r, r.j2 + 1, 8) - 0.01) < 1e-9)
  const mid = lengthAt(r, (r.j1 + r.j2) / 2, 8)
  assert.ok(mid > 3.9 && mid < 4.1)
})

test("motion stops for reduced motion, a pause, a dropped socket, or off screen", () => {
  const live = {reduced: false, paused: false, offline: false, visible: true}
  assert.equal(moving(live), true)
  for (const key of ["reduced", "paused", "offline"]) assert.equal(moving({...live, [key]: true}), false, key)
  assert.equal(moving({...live, visible: false}), false)
})
