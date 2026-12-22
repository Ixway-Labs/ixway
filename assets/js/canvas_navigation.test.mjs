import {test} from "node:test"
import assert from "node:assert/strict"
import {guardTidy, panDelta, installCanvasNavigation} from "./canvas_navigation.js"

const frame = {left: 0, top: 0, right: 400, bottom: 300, width: 400, height: 300}
const wheel = (more = {}) => ({deltaX: 0, deltaY: 1000, deltaMode: 0, ...more})

test("a fitted graph leaves ordinary wheel input to the page", () => {
  assert.deepEqual(panDelta(wheel(), {frame, content: {left: 20, top: 20, right: 380, bottom: 280}}), {x: 0, y: 0})
})

test("overflow panning is slower, capped and bounded by the remaining content", () => {
  assert.deepEqual(panDelta(wheel(), {frame, content: {left: 0, top: -40, right: 400, bottom: 600}}), {x: 0, y: 40})
  assert.deepEqual(panDelta(wheel(), {frame, content: {left: 0, top: -40, right: 400, bottom: 311}}), {x: 0, y: 11})
  assert.deepEqual(panDelta(wheel({deltaY: -10, deltaMode: 1}), {frame, content: {left: 0, top: -20, right: 400, bottom: 450}}), {x: 0, y: -20})
  assert.deepEqual(panDelta(wheel(), {frame, content: {left: -60, top: 20, right: 600, bottom: 280}}), {x: 40, y: 0})
})

test("a boundary hands scrolling back to the page", () => {
  assert.deepEqual(panDelta(wheel(), {frame, content: {left: 0, top: -200, right: 400, bottom: 300}}), {x: 0, y: 0})
})

test("a wheel at the bottom of a wide picture pans on to the right, then hands back to the page", () => {
  // Taller and wider than its box, scrolled to the bottom: End is to the right.
  const wide = {frame, content: {left: 0, top: -200, right: 700, bottom: 300}}
  assert.deepEqual(panDelta(wheel(), wide), {x: 40, y: 0})
  // Up at the top goes back to the left.
  const back = {frame, content: {left: -300, top: 0, right: 400, bottom: 500}}
  assert.deepEqual(panDelta(wheel({deltaY: -1000}), back), {x: -40, y: 0})
  // At both edges, the page scrolls.
  assert.deepEqual(panDelta(wheel(), {frame, content: {left: -300, top: -200, right: 400, bottom: 300}}), {x: 0, y: 0})
  // A trackpad's own horizontal motion is never redirected.
  assert.deepEqual(panDelta(wheel({deltaX: 0.5}), wide), {x: 0.175, y: 0})
})

test("mouse drag pans overflow while controls, nodes and fitted graphs retain their own behavior", () => {
  const listeners = new Map(), calls = []
  let content = {...frame}
  const root = {
    clientHeight: 300,
    querySelector: () => ({getBoundingClientRect: () => frame}),
    querySelectorAll: () => [{getBoundingClientRect: () => content}],
    addEventListener: (name, fn) => listeners.set(name, fn),
    removeEventListener: name => listeners.delete(name),
  }
  const remove = installCanvasNavigation(root, {pointerDown: event => calls.push(event.button), wheel: event => calls.push([event.deltaX, event.deltaY])})
  const event = {button: 0, pointerId: 1, target: {closest: () => null}, stopImmediatePropagation() {}}
  listeners.get("pointerdown")(event)
  assert.deepEqual(calls, [])
  content = {...frame, left: -50, right: 450}
  listeners.get("pointerdown")(event)
  assert.deepEqual(calls, [1], "Hakushi receives its native pan gesture")
  event.target.closest = () => ({})
  listeners.get("pointerdown")(event)
  assert.deepEqual(calls, [1], "node/field events reach the original engine")
  event.target.closest = () => null
  listeners.get("wheel")({...event, ...wheel()})
  assert.deepEqual(calls.at(-1), [40, 0])
  listeners.get("wheel")({...event, ...wheel({ctrlKey: true})})
  assert.deepEqual(calls.at(-1), [0, 24])
  remove()
  assert.equal(listeners.size, 0)
})

test("over a field a plain wheel is the field's, a pinch zooms the canvas, and an open menu keeps both", () => {
  const listeners = new Map(), calls = []
  const root = {
    clientHeight: 300,
    querySelector: () => ({getBoundingClientRect: () => frame}),
    querySelectorAll: () => [{getBoundingClientRect: () => ({...frame, left: -50, right: 450})}],
    addEventListener: (name, fn) => listeners.set(name, fn),
    removeEventListener: name => listeners.delete(name),
  }
  installCanvasNavigation(root, {pointerDown() {}, wheel: event => calls.push([event.deltaX, event.deltaY])})
  const over = (inMenu, extra = {}) => {
    const control = {closest: selector => (selector === ".erabi-popup" && inMenu ? {} : null)}
    return {prevented: false, preventDefault() { this.prevented = true }, stopImmediatePropagation() {},
      target: {closest: () => control}, ...wheel(extra)}
  }
  listeners.get("wheel")(over(false))
  assert.deepEqual(calls, [], "a field scrolls itself")
  listeners.get("wheel")(over(false, {ctrlKey: true}))
  assert.deepEqual(calls, [[0, 24]], "a pinch over a field zooms the canvas, not the page")
  const menu = over(true, {ctrlKey: true})
  listeners.get("wheel")(menu)
  assert.equal(calls.length, 1)
  assert.equal(menu.prevented, true, "nor the page behind an open menu")
})

test("a canvas without tidy up holds back ⇧L, except where it is a capital L", () => {
  const listeners = new Map()
  const root = {dataset: {noTidy: ""}, addEventListener: (n, f) => listeners.set(n, f), removeEventListener: n => listeners.delete(n)}
  const remove = guardTidy(root)
  const press = (target, more = {}) => ({key: "L", shiftKey: true, target, held: false,
    preventDefault() { this.held = true }, stopImmediatePropagation() {}, ...more})
  const onCanvas = press({closest: () => null})
  listeners.get("keydown")(onCanvas)
  assert.equal(onCanvas.held, true)
  const inField = press({closest: () => ({})})
  listeners.get("keydown")(inField)
  assert.equal(inField.held, false)
  const lower = press({closest: () => null}, {key: "l", shiftKey: false})
  listeners.get("keydown")(lower)
  assert.equal(lower.held, false)
  remove()
  assert.equal(listeners.size, 0)
  // Other canvases keep Hakushi's shortcut.
  const other = {dataset: {}, addEventListener: (n, f) => listeners.set(n, f)}
  guardTidy(other)
  assert.equal(listeners.size, 0)
})
