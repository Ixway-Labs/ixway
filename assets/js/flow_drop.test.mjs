import assert from "node:assert/strict"
import {test} from "node:test"
import FlowDrop, {MODEL_TYPE} from "./flow_drop.js"
import {refocus} from "./routing_focus.js"

function hook(editable = true) {
  const listeners = new Map(), pushed = []
  const h = {el: {dataset: {palette: String(editable), task: "2"},
    addEventListener: (name, fn) => listeners.set(name, fn),
    removeEventListener: name => listeners.delete(name)},
    pushEvent: (name, params) => pushed.push([name, params])}
  FlowDrop.mounted.call(h)
  return {h, listeners, pushed}
}
function drop(types, value) {
  return {type: "drop", prevented: false, preventDefault() { this.prevented = true },
    dataTransfer: {types, getData: () => value}}
}
test("a palette drop adds a copy through the existing staging event", () => {
  const {listeners, pushed} = hook()
  listeners.get("drop")(drop([MODEL_TYPE], "model-a"))
  assert.deepEqual(pushed, [["profile_task", {op: "add_target", task: "2", target: "model-a"}]])
})
test("another branch's native drag and readonly drops do not add a model", () => {
  const first = hook(), readonly = hook(false)
  first.listeners.get("drop")(drop(["text/plain"], "model-a"))
  readonly.listeners.get("drop")(drop([MODEL_TYPE], "model-a"))
  assert.deepEqual(first.pushed, [])
  assert.deepEqual(readonly.pushed, [])
  FlowDrop.destroyed.call(first.h)
  assert.equal(first.listeners.size, 0)
})
test("a disabled earlier/later button returns focus to an enabled button of its row", () => {
  const row = {}, other = {}
  const buttons = [
    {disabled: true, getAttribute: () => "Earlier", closest: () => row},
    {disabled: false, getAttribute: () => "Later", closest: () => row},
    {disabled: false, getAttribute: () => "Elsewhere", closest: () => other},
  ]
  assert.equal(refocus(buttons, "Earlier"), buttons[1])
})
test("a Remove whose row is gone hands the focus to the first enabled button left", () => {
  const buttons = [
    {disabled: true, getAttribute: () => "Move a earlier", closest: () => ({})},
    {disabled: false, getAttribute: () => "Move a later", closest: () => ({})},
  ]
  assert.equal(refocus(buttons, "Remove b from ui"), buttons[1])
  assert.equal(refocus([], "Remove b from ui"), null)
})
test("the pressed row button is focused again after the redraw, unless focus moved on", async () => {
  const {keepFocus} = await import("./routing_focus.js")
  const own = new Map(), doc = new Map(), focused = []
  let observed
  const later = {disabled: false, getAttribute: () => "Move a later", closest: () => ({}), focus() { focused.push("later") }}
  let buttons = [later]
  const el = {contains: target => target === later, querySelectorAll: () => buttons,
    addEventListener: (n, f) => own.set(n, f), removeEventListener: n => own.delete(n)}
  const body = {}
  const fakeDoc = {body, activeElement: body, addEventListener: (n, f) => doc.set(n, f), removeEventListener: n => doc.delete(n)}
  class Observer { constructor(fn) { observed = fn } observe() {} disconnect() { observed = null } }
  const release = keepFocus(el, fakeDoc, Observer)
  own.get("click")({target: {closest: () => later}})
  observed()
  assert.deepEqual(focused, ["later"])
  // A press elsewhere forgets it.
  own.get("click")({target: {closest: () => later}})
  doc.get("pointerdown")({target: {}})
  observed()
  assert.deepEqual(focused, ["later"])
  release()
  assert.equal(own.size, 0)
  assert.equal(doc.size, 0)
  assert.equal(observed, null)
})
test("in a branch, a disabled button hands the focus within its own Narabe row", () => {
  const first = {}, second = {}
  const at = row => selector => (selector === "li, [data-narabe-item]" ? row : null)
  const buttons = [
    {disabled: false, getAttribute: () => "Move local later", closest: at(first)},
    {disabled: false, getAttribute: () => "Move cloud earlier", closest: at(second)},
    {disabled: true, getAttribute: () => "Move cloud later", closest: at(second)},
  ]
  assert.equal(refocus(buttons, "Move cloud later"), buttons[1])
})
