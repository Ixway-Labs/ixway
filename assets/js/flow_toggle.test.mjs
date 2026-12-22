import assert from "node:assert/strict"
import {test} from "node:test"
import {shouldRefocus} from "./flow_toggle.js"

test("the toggle pressed last takes the focus back when it is drawn again", () => {
  const body = {}
  assert.equal(shouldRefocus("routing-flow-lane-0-toggle", "routing-flow-lane-0-toggle", body, body), true)
  assert.equal(shouldRefocus("routing-flow-lane-0-toggle", "routing-flow-lane-0-toggle", null, body), true)
})

test("another toggle, or a focus taken meanwhile, keeps the focus where it is", () => {
  const body = {}
  assert.equal(shouldRefocus("routing-flow-lane-1-toggle", "routing-flow-lane-0-toggle", body, body), false)
  assert.equal(shouldRefocus("routing-flow-lane-0-toggle", "routing-flow-lane-0-toggle", {}, body), false)
  assert.equal(shouldRefocus("routing-flow-lane-0-toggle", null, body, body), false)
})
