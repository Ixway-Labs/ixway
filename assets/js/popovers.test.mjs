import assert from "node:assert/strict"
import {test} from "node:test"
import {
  conceal, floatDropdown, hideInfo, hoverTips, keepFloat, keepPopover, nextIndex, place, reveal,
  showInfo, sinkDropdown, tipElement,
} from "./popovers.js"

const view = {width: 1000, height: 800}
const button = {top: 100, bottom: 124, left: 600, right: 624}
const menu = {width: 180, height: 120}

test("a popover opens below its button, its edge lined up by align", () => {
  assert.deepEqual(place(button, menu, view, "start"), {top: 128, left: 600, side: "below"})
  assert.deepEqual(place(button, menu, view, "end"), {top: 128, left: 444, side: "below"})
})

test("near the bottom of the viewport it flips above", () => {
  const low = {top: 740, bottom: 764, left: 600, right: 624}
  assert.deepEqual(place(low, menu, view, "end"), {top: 616, left: 444, side: "above"})
})

test("it stays below when there is no room above either", () => {
  const short = {width: 1000, height: 200}
  const mid = {top: 60, bottom: 84, left: 10, right: 34}
  assert.equal(place(mid, menu, short).side, "below")
})

test("it is clamped inside the viewport sideways", () => {
  const edge = {top: 100, bottom: 124, left: 950, right: 974}
  assert.equal(place(edge, menu, view, "start").left, 1000 - 180 - 8)
  const near = {top: 100, bottom: 124, left: 2, right: 26}
  assert.equal(place(near, menu, view, "end").left, 8)
})

test("the arrow keys wrap through the items, Home and End jump", () => {
  assert.equal(nextIndex("ArrowDown", -1, 3), 0)
  assert.equal(nextIndex("ArrowDown", 2, 3), 0)
  assert.equal(nextIndex("ArrowUp", 0, 3), 2)
  assert.equal(nextIndex("ArrowUp", -1, 3), 2)
  assert.equal(nextIndex("Home", 2, 3), 0)
  assert.equal(nextIndex("End", 0, 3), 2)
  assert.equal(nextIndex("Enter", 0, 3), null)
  assert.equal(nextIndex("ArrowDown", -1, 0), null)
})

function element(attrs = {}, openNow = false) {
  const attributes = new Map(Object.entries(attrs))
  return {
    attributes,
    hasAttribute: name => attributes.has(name),
    getAttribute: name => (attributes.has(name) ? attributes.get(name) : null),
    setAttribute: (name, value) => attributes.set(name, String(value)),
    matches: selector => selector === ":popover-open" && openNow,
  }
}

test("a patch keeps an open popover where it was placed", () => {
  const from = element({popover: "auto", style: "top: 4px; left: 8px", "data-side": "above"}, true)
  const to = element({popover: "auto"})
  keepPopover(from, to)
  assert.equal(to.getAttribute("style"), "top: 4px; left: 8px")
  assert.equal(to.getAttribute("data-side"), "above")
})

test("a closed popover, or any other element, takes the template's attributes", () => {
  const closed = element({popover: "auto", style: "top: 4px"}, false)
  const to = element({popover: "auto"})
  keepPopover(closed, to)
  assert.equal(to.getAttribute("style"), null)

  const plain = element({style: "top: 4px"}, true)
  const to2 = element({})
  keepPopover(plain, to2)
  assert.equal(to2.getAttribute("style"), null)
})

// An (i): a span holding its button and its manual popover.
function info({align = "start"} = {}) {
  const pop = {
    isOpen: false,
    dataset: {align},
    style: {},
    offsetWidth: 200,
    offsetHeight: 60,
    showPopover() { this.isOpen = true },
    hidePopover() { this.isOpen = false },
    matches(selector) { return selector === ":popover-open" ? this.isOpen : selector === ".ix-info-pop" },
  }
  const button = {getBoundingClientRect: () => ({top: 100, bottom: 124, left: 300, right: 324})}
  const span = {
    querySelector: selector => (selector === ":scope > .ix-info-pop" ? pop : null),
  }
  pop.parentElement = {querySelector: selector => (selector === ":scope > button" ? button : null)}
  return {span, pop}
}

const win = {innerWidth: 1000, innerHeight: 800, clearTimeout() {}}

test("an (i) opens its definition in the top layer, placed under its button", () => {
  const open = new Set()
  const {span, pop} = info()
  showInfo(span, win, open)
  assert.equal(pop.isOpen, true)
  assert.equal(pop.style.top, "128px")
  assert.equal(pop.style.left, "300px")
  assert.ok(open.has(pop))
})

test("an end-aligned (i) hangs its definition leftwards", () => {
  const {span, pop} = info({align: "end"})
  showInfo(span, win, new Set())
  assert.equal(pop.style.left, `${324 - 200}px`)
})

test("hiding an (i) closes it and stops placing it", () => {
  const open = new Set()
  const {span, pop} = info()
  showInfo(span, win, open)
  hideInfo(span, open)
  assert.equal(pop.isOpen, false)
  assert.equal(open.size, 0)
})

test("a tip centres over its term and prefers above, falling below near the top", () => {
  const term = {top: 300, bottom: 320, left: 400, right: 500}
  const tip = {width: 160, height: 40}
  assert.deepEqual(place(term, tip, view, "center", "above"), {top: 256, left: 370, side: "above"})
  const high = {top: 20, bottom: 40, left: 400, right: 500}
  assert.deepEqual(place(high, tip, view, "center", "above"), {top: 44, left: 370, side: "below"})
})

test("a menu that prefers above opens above, and below only when above does not fit", () => {
  const low = {top: 700, bottom: 736, left: 20, right: 220}
  assert.equal(place(low, menu, view, "start", "above").side, "above")
  const top = {top: 20, bottom: 56, left: 20, right: 220}
  assert.equal(place(top, menu, view, "start", "above").side, "below")
})

// A popover-capable element: showing an open one or hiding a closed one throws,
// as the browser does.
function popoverElement() {
  return {
    isOpen: false,
    style: {},
    dataset: {},
    attributes: new Map(),
    offsetWidth: 160,
    offsetHeight: 40,
    setAttribute(name, value) { this.attributes.set(name, String(value)) },
    matches(selector) { return selector === ":popover-open" && this.isOpen },
    showPopover() { if (this.isOpen) throw new Error("InvalidStateError"); this.isOpen = true },
    hidePopover() { if (!this.isOpen) throw new Error("InvalidStateError"); this.isOpen = false },
  }
}

test("reveal and conceal are safe to repeat, and fall back to hidden", () => {
  const el = popoverElement()
  reveal(el)
  reveal(el)
  assert.equal(el.isOpen, true)
  conceal(el)
  conceal(el)
  assert.equal(el.isOpen, false)

  const old = {hidden: true}
  reveal(old)
  assert.equal(old.hidden, false)
  conceal(old)
  assert.equal(old.hidden, true)
})

function fakeDoc() {
  const byId = new Map()
  return {
    created: 0,
    getElementById: id => byId.get(id) ?? null,
    createElement() {
      this.created += 1
      return popoverElement()
    },
    body: {appendChild: el => byId.set(el.id, el)},
  }
}

function fakeTimers() {
  let next = 1
  const pending = new Map()
  return {
    innerWidth: 1000,
    innerHeight: 800,
    pending,
    setTimeout(fn, ms) { pending.set(next, {fn, ms}); return next++ },
    clearTimeout(id) { pending.delete(id) },
    flush() { for (const [id, {fn}] of [...pending]) { pending.delete(id); fn() } },
  }
}

// A `data-tip` term, with an inner child the way `<.term>` and
// `<.metric_number>` render a focusable span inside the tipped one.
function term(text, rect = {top: 300, bottom: 320, left: 400, right: 500}) {
  const inner = {}
  const el = {
    isConnected: true,
    getAttribute: name => (name === "data-tip" ? text : null),
    getBoundingClientRect: () => rect,
    contains: node => node === el || node === inner,
    closest: selector => (selector === "[data-tip]" ? el : null),
  }
  inner.closest = el.closest
  inner.matches = selector => selector === ":focus-visible"
  return {el, inner}
}

test("the hover tip is one element in the top layer, made once, outside the page", () => {
  const doc = fakeDoc()
  const tip = tipElement(doc)
  assert.equal(tipElement(doc), tip)
  assert.equal(doc.created, 1)
  assert.equal(tip.attributes.get("role"), "tooltip")
  assert.equal(tip.attributes.get("popover"), "manual")
})

test("a resting pointer shows the term's text after a delay, placed against the term", () => {
  const doc = fakeDoc()
  const win = fakeTimers()
  const tips = hoverTips(doc, win)
  const {el} = term("repeated diagnose, change, verify cycles")

  tips.over({target: el})
  const tip = tipElement(doc)
  assert.equal(tip.isOpen, false, "nothing before the delay")
  assert.equal([...win.pending.values()][0].ms, 900)

  win.flush()
  assert.equal(tip.isOpen, true)
  assert.equal(tip.textContent, "repeated diagnose, change, verify cycles")
  assert.equal(tip.style.top, "256px")
  assert.equal(tip.style.left, "370px")
  assert.equal(tip.dataset.side, "above")
})

test("leaving before the delay shows nothing; leaving after hides it", () => {
  const doc = fakeDoc()
  const win = fakeTimers()
  const tips = hoverTips(doc, win)
  const {el, inner} = term("exact")

  tips.over({target: el})
  tips.out({target: el, relatedTarget: null})
  win.flush()
  assert.equal(tipElement(doc).isOpen, false)

  tips.over({target: el})
  win.flush()
  tips.out({target: el, relatedTarget: inner})
  assert.equal(tipElement(doc).isOpen, true, "moving onto the term's own child is not leaving")
  tips.out({target: inner, relatedTarget: null})
  assert.equal(tipElement(doc).isOpen, false)
})

test("from one open tip to the next term answers at once", () => {
  const doc = fakeDoc()
  const win = fakeTimers()
  const tips = hoverTips(doc, win)
  const a = term("first")
  const b = term("second")

  tips.over({target: a.el})
  win.flush()
  tips.over({target: b.el})
  assert.equal(tipElement(doc).textContent, "second")
  assert.equal(win.pending.size, 0)
})

test("keyboard focus and a tap show it at once; Escape and a press elsewhere hide it", () => {
  const doc = fakeDoc()
  const win = fakeTimers()
  const tips = hoverTips(doc, win)
  const {el, inner} = term("$0.12345")

  tips.focus({target: inner})
  assert.equal(tipElement(doc).isOpen, true)
  tips.blur({target: inner, relatedTarget: null})
  assert.equal(tipElement(doc).isOpen, false)

  tips.tap({target: inner})
  assert.equal(tipElement(doc).isOpen, true)
  tips.press({target: inner})
  assert.equal(tipElement(doc).isOpen, true, "a press on the term itself keeps it")
  tips.press({target: {}})
  assert.equal(tipElement(doc).isOpen, false)

  tips.tap({target: el})
  tips.hide()
  assert.equal(tipElement(doc).isOpen, false)
})

test("a mouse focusing a term is not a keyboard request", () => {
  const doc = fakeDoc()
  const tips = hoverTips(doc, fakeTimers())
  const {inner} = term("exact")
  inner.matches = () => false
  tips.focus({target: inner})
  assert.equal(tipElement(doc).isOpen, false)
})

test("a term with no text shows nothing, and a patched-away term takes its tip with it", () => {
  const doc = fakeDoc()
  const win = fakeTimers()
  const tips = hoverTips(doc, win)

  tips.tap({target: term("  ").el})
  assert.equal(tipElement(doc).isOpen, false)

  const {el} = term("gone soon")
  tips.tap({target: el})
  el.isConnected = false
  tips.reposition()
  assert.equal(tipElement(doc).isOpen, false)
  assert.equal(tips.state.term, null)
})

// A `<details class="dropdown">`: its summary, and content laid out in flow
// at `flow` until it is pinned. `origin` is where a transformed ancestor puts
// the fixed containing block.
function dropdown({classes = [], flow = {left: 50, top: 60}, origin = {x: 0, y: 0}} = {}) {
  const summary = {getBoundingClientRect: () => ({top: 100, bottom: 130, left: 600, right: 700})}
  const style = {}
  const content = {
    style,
    offsetWidth: 240,
    offsetHeight: 200,
    removeAttribute(name) { if (name === "style") for (const k of Object.keys(style)) delete style[k] },
    getBoundingClientRect() {
      if (style.position !== "fixed") return {...flow, width: 240 * 0.95, height: 200 * 0.95}
      return {left: origin.x + parseFloat(style.left), top: origin.y + parseFloat(style.top), width: 240, height: 200}
    },
  }
  const details = {
    open: true,
    classList: {contains: name => classes.includes(name)},
    querySelector: selector =>
      selector === ":scope > summary" ? summary : selector === ":scope > .dropdown-content" ? content : null,
  }
  return {details, content}
}

test("an open dropdown's menu is pinned under its summary, out of every clipping ancestor", () => {
  const {details, content} = dropdown()
  floatDropdown(details, {innerWidth: 1000, innerHeight: 800})
  assert.equal(content.style.position, "fixed")
  assert.equal(content.style.width, "240px", "its unscaled width, not the opening animation's")
  assert.equal(content.style.top, "134px")
  assert.equal(content.style.left, "600px")

  sinkDropdown(details)
  assert.equal(content.style.position, undefined)
})

test("dropdown-end lines up right edges; dropdown-top opens above", () => {
  const end = dropdown({classes: ["dropdown-end"]})
  floatDropdown(end.details, {innerWidth: 1000, innerHeight: 800})
  assert.equal(end.content.style.left, `${700 - 240}px`)

  const up = dropdown({classes: ["dropdown-top"]})
  up.details.querySelector(":scope > summary").getBoundingClientRect =
    () => ({top: 700, bottom: 736, left: 20, right: 260})
  floatDropdown(up.details, {innerWidth: 1000, innerHeight: 800})
  assert.equal(up.content.style.top, `${700 - 4 - 200}px`)
})

test("inside a transformed ancestor the containing block's offset is taken off", () => {
  const {details, content} = dropdown({origin: {x: -300, y: 10}})
  floatDropdown(details, {innerWidth: 1000, innerHeight: 800})
  assert.equal(content.style.left, `${600 + 300}px`)
  assert.equal(content.style.top, `${134 - 10}px`)
})

test("a patch keeps an open dropdown's pinned menu where it was", () => {
  const style = "position: fixed; top: 134px; left: 600px"
  const content = (open, position = "fixed") => ({
    classList: {contains: name => name === "dropdown-content"},
    style: {position},
    getAttribute: () => style,
    parentElement: {matches: () => open},
  })
  const to = element({})
  keepFloat(content(true), to)
  assert.equal(to.getAttribute("style"), style)

  const closed = element({})
  keepFloat(content(false), closed)
  assert.equal(closed.getAttribute("style"), null)

  const inFlow = element({})
  keepFloat(content(true, ""), inFlow)
  assert.equal(inFlow.getAttribute("style"), null)
})
