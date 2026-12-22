import assert from "node:assert/strict"
import {test} from "node:test"
import FlameTip, {tipPosition, syncPlotLink} from "./flame_tip.js"

const host = {hostW: 1000, hostH: 520, tipW: 240, tipH: 100}

test("the readout sits below the pointer while it fits", () => {
  assert.deepEqual(tipPosition({x: 100, y: 200, ...host}), {left: 100, top: 216})
})

test("near the host's bottom it flips above the pointer", () => {
  assert.deepEqual(tipPosition({x: 100, y: 500, ...host}), {left: 100, top: 392})
})

test("with no room above either it stays below rather than leave the host's top", () => {
  assert.deepEqual(tipPosition({x: 100, y: 50, ...host, hostH: 120}), {left: 100, top: 66})
})

test("it is kept inside the viewport horizontally, off its very edge", () => {
  assert.equal(tipPosition({x: 900, y: 10, ...host}).left, 752)
  assert.equal(tipPosition({x: -5, y: 10, ...host}).left, 8)
})

// A host whose readout element a patch can replace, as morphdom did when the
// treemap was re-cut.
function fakeHost() {
  const node = () => ({hidden: true, children: [], style: {}, offsetWidth: 240, offsetHeight: 60,
    replaceChildren(...c) { this.children = c }})
  const listeners = {}
  const listenerOptions = {}
  const el = {
    tip: node(),
    querySelector(sel) { return sel === "[data-flame-tip]" ? this.tip : null },
    addEventListener(name, fn, options) { listeners[name] = fn; listenerOptions[name] = options },
    getBoundingClientRect: () => ({left: 0, top: 0, width: 1000, height: 520}),
  }
  return {el, listeners, listenerOptions, node}
}

function fakeWindow() {
  const listeners = {}
  globalThis.window = {
    listeners,
    innerWidth: 1000,
    innerHeight: 520,
    addEventListener(name, fn) { listeners[name] = fn },
    removeEventListener(name, fn) { if (listeners[name] === fn) delete listeners[name] },
  }
  globalThis.document = {createElement: () => ({})}
}

test("after a patch replaces the readout, hover fills the new one", () => {
  fakeWindow()
  const {el, listeners, node} = fakeHost()
  const hook = Object.assign(Object.create(FlameTip), {el})
  hook.mounted()

  const mark = {getAttribute: (a) => (a === "data-tip-headline" ? "sample" : null)}
  const event = {target: {closest: () => mark}, clientX: 10, clientY: 10}

  const stale = el.tip
  el.tip = node()
  hook.updated()
  listeners.pointermove(event)

  assert.equal(el.tip.hidden, false)
  assert.equal(el.tip.children.length, 1)
  assert.equal(stale.hidden, true)
})

test("a scroll hides the readout, and the listener goes with the hook", () => {
  fakeWindow()
  const {el, listeners} = fakeHost()
  const hook = Object.assign(Object.create(FlameTip), {el})
  hook.mounted()

  const mark = {getAttribute: (a) => (a === "data-tip-headline" ? "implement" : null)}
  listeners.pointermove({target: {closest: () => mark}, clientX: 10, clientY: 10})
  assert.equal(el.tip.hidden, false)

  window.listeners.scroll()
  assert.equal(el.tip.hidden, true)

  hook.destroyed()
  assert.equal(window.listeners.scroll, undefined)
})

// A readout that supports popovers, the way every current browser does.
function popoverNode() {
  return {
    open: false, children: [], style: {}, offsetWidth: 240, offsetHeight: 60,
    replaceChildren(...c) { this.children = c },
    matches(sel) { return sel === ":popover-open" && this.open },
    showPopover() { if (this.open) throw new Error("already open"); this.open = true },
    hidePopover() { if (!this.open) throw new Error("not open"); this.open = false },
  }
}

const markNamed = name => ({getAttribute: (a) => (a === "data-tip-headline" ? name : null)})

test("the readout opens in the top layer, placed in viewport coordinates", () => {
  fakeWindow()
  const {el, listeners} = fakeHost()
  // A chart deep in a scrolled, clipping panel: the host's own offset must
  // not leak into a position that is now relative to the viewport.
  el.getBoundingClientRect = () => ({left: 300, top: 400, width: 200, height: 100})
  el.tip = popoverNode()
  const hook = Object.assign(Object.create(FlameTip), {el})
  hook.mounted()

  const mark = markNamed("read")
  listeners.pointermove({target: {closest: () => mark}, clientX: 320, clientY: 420})
  listeners.pointermove({target: {closest: () => mark}, clientX: 330, clientY: 420})

  assert.equal(el.tip.open, true)
  assert.equal(el.tip.style.left, "342px")
  assert.equal(el.tip.style.top, "436px")

  listeners.pointerleave()
  assert.equal(el.tip.open, false)
  hook.hide()
  assert.equal(el.tip.open, false, "hiding twice does not throw")
})

test("near the viewport's bottom the readout flips above the pointer", () => {
  fakeWindow()
  const {el, listeners} = fakeHost()
  el.tip = popoverNode()
  const hook = Object.assign(Object.create(FlameTip), {el})
  hook.mounted()

  listeners.pointermove({target: {closest: () => markNamed("read")}, clientX: 10, clientY: 500})
  assert.equal(el.tip.style.top, `${500 - 8 - 60}px`)
})

test("nearest point follows the x bucket then the closest series without waiting for a dot", async () => {
  const {nearestPoint} = await import("./flame_tip.js")
  const points = [{x: 10, y: 100, mark: "a"}, {x: 10, y: 200, mark: "b"}, {x: 80, y: 200, mark: "c"}]
  assert.equal(nearestPoint(points, 20, 180), "b")
  assert.equal(nearestPoint(points, 20, 40), "a")
  assert.equal(nearestPoint(points, 70, 30), "c")
  assert.equal(nearestPoint([], 20, 40), null)
})

test("plot whitespace reads immediately, axes stay quiet and geometry refreshes on resize", () => {
  fakeWindow()
  const {el, listeners} = fakeHost()
  const hook = Object.assign(Object.create(FlameTip), {el})
  hook.mounted()
  let reads = 0
  const mark = markNamed("Spend · $2.51")
  const overlay = linkNode()
  overlay.getBoundingClientRect = () => {
    reads++
    return {left: 56, top: 12, right: 294, bottom: 192}
  }
  const chart = {
    querySelector: () => overlay,
    querySelectorAll: () => [{getBoundingClientRect: () => ({left: 96, top: 96, width: 8, height: 8}), closest: () => mark}],
  }
  const target = {closest: selector => selector === "svg[data-chart-nearest]" ? chart : null}
  listeners.pointerover({target, clientX: 100, clientY: 40})
  assert.equal(el.tip.children[0].textContent, "Spend · $2.51")
  assert.equal(el.tip.hidden, false)
  listeners.pointermove({target, clientX: 110, clientY: 50})
  assert.equal(reads, 1)
  listeners.pointermove({target, clientX: 20, clientY: 50})
  assert.equal(el.tip.hidden, true)
  listeners.pointermove({target, clientX: 300, clientY: 50})
  assert.equal(el.tip.hidden, true)
  window.listeners.resize()
  listeners.pointermove({target, clientX: 100, clientY: 40})
  assert.equal(reads, 2)
  listeners.keydown({key: "Escape"})
  assert.equal(el.tip.hidden, true)
  listeners.focusin({target: {closest: () => ({...mark, getBoundingClientRect: () => ({left: 100, bottom: 100, height: 8})})}})
  assert.equal(el.tip.hidden, false)
})

function linkNode(attributes = {}) {
  const attrs = new Map(Object.entries(attributes))
  return {getAttribute: name => attrs.get(name) ?? null,
    setAttribute: (name, value) => attrs.set(name, value), removeAttribute: name => attrs.delete(name)}
}

test("plot overlay uses real navigation attributes and clears non-drillable targets", () => {
  const overlay = linkNode()
  const mark = linkNode({href: "/requests?from=hour", "data-phx-link": "redirect", "data-phx-link-state": "push", "aria-label": "Spend · $2.51"})
  syncPlotLink(overlay, mark)
  assert.equal(overlay.getAttribute("href"), "/requests?from=hour")
  assert.equal(overlay.getAttribute("data-phx-link"), "redirect")
  assert.equal(overlay.getAttribute("aria-label"), "Spend · $2.51")
  syncPlotLink(overlay, linkNode({"aria-label": "No drill"}))
  assert.equal(overlay.getAttribute("href"), null)
  assert.equal(overlay.getAttribute("data-phx-link"), null)
  assert.equal(overlay.getAttribute("aria-label"), null)
  syncPlotLink(overlay, null)
  assert.equal(overlay.getAttribute("aria-label"), null)
})

test("pointerdown and contextmenu prepare the nearest native link without intercepting clicks", () => {
  fakeWindow()
  const {el, listeners, listenerOptions} = fakeHost()
  const overlay = linkNode()
  const mark = linkNode({href: "/requests?model=small", "data-phx-link": "redirect", "data-phx-link-state": "push", "aria-label": "Small · $1", "data-tip-headline": "Small · $1"})
  el.querySelectorAll = () => [overlay]
  overlay.getBoundingClientRect = () => ({left: 56, top: 12, right: 704, bottom: 192})
  const chart = {
    querySelector: () => overlay,
    querySelectorAll: () => [{getBoundingClientRect: () => ({left: 100, top: 100, width: 8, height: 8}), closest: () => mark}],
  }
  const hook = Object.assign(Object.create(FlameTip), {el})
  hook.mounted()
  const event = {target: {closest: selector => selector === "svg[data-chart-nearest]" ? chart : null}, clientX: 200, clientY: 40,
    ctrlKey: true, metaKey: true, button: 1,
    preventDefault() { throw new Error("native link behavior must remain intact") }}
  listeners.pointerdown(event)
  assert.equal(overlay.getAttribute("href"), "/requests?model=small")
  window.listeners.scroll()
  assert.equal(overlay.getAttribute("href"), null)
  listeners.click({...event, button: 0})
  assert.deepEqual(listenerOptions.click, {capture: true})
  assert.deepEqual(listenerOptions.auxclick, {capture: true})
  assert.equal(overlay.getAttribute("href"), "/requests?model=small")
  window.listeners.scroll()
  listeners.auxclick(event)
  assert.equal(overlay.getAttribute("href"), "/requests?model=small")
  listeners.pointerleave()
  assert.equal(overlay.getAttribute("href"), null)
  listeners.contextmenu(event)
  assert.equal(overlay.getAttribute("href"), "/requests?model=small")
  hook.updated()
  assert.equal(overlay.getAttribute("href"), null)
})
