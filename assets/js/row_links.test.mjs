import assert from "node:assert/strict"
import {test} from "node:test"
import {INTERACTIVE, handleRowClick, rowAction} from "./row_links.js"

// A fake DOM of plain objects. `closest(selector)` walks parents; a node
// matches `tr` by tag and anything else through its `interactive` flag, which
// stands in for the INTERACTIVE selector list.
function node(tag, parent = null, extra = {}) {
  const n = {tag, parent, children: [], ...extra}
  parent?.children.push(n)
  n.closest = selector =>
    selector === "tr"
      ? walk(n, x => x.tag === "tr")
      : walk(n, x => x.interactive)
  n.contains = other => {
    for (let x = other; x; x = x.parent) if (x === n) return true
    return false
  }
  return n
}
const walk = (n, pred) => {
  for (let x = n; x; x = x.parent) if (pred(x)) return x
  return null
}
const descendants = n => n.children.flatMap(c => [c, ...descendants(c)])

function row(parent = null) {
  const tr = node("tr", parent)
  tr.querySelectorAll = () => descendants(tr).filter(x => x.rowLink)
  return tr
}
function link(tr, href = "/x") {
  const td = node("td", tr)
  const a = node("a", td, {rowLink: true, interactive: true, href})
  a.getAttribute = () => href
  a.click = () => (a.clicked = (a.clicked ?? 0) + 1)
  return a
}

const click = (target, extra = {}) => ({
  type: "click", button: 0, target, defaultPrevented: false, ctrlKey: false, metaKey: false,
  preventDefault() { this.defaultPrevented = true }, ...extra,
})

function windowStub(selection) {
  const opened = []
  return {opened, getSelection: () => selection, open: (...a) => opened.push(a)}
}

test("a click on a plain cell clicks the row's link", () => {
  const tr = row(); const a = link(tr)
  const cell = node("td", tr)
  const w = windowStub(null)
  handleRowClick(click(cell), w)
  assert.equal(a.clicked, 1)
  assert.deepEqual(w.opened, [])
})

test("a click on the link itself or any interactive element is left alone", () => {
  const tr = row(); const a = link(tr)
  const button = node("button", node("td", tr), {interactive: true})
  const w = windowStub(null)
  handleRowClick(click(a), w)
  handleRowClick(click(button), w)
  assert.equal(a.clicked, undefined)
})

test("an already default-prevented click is left alone", () => {
  const tr = row(); const a = link(tr)
  handleRowClick(click(node("td", tr), {defaultPrevented: true}), windowStub(null))
  assert.equal(a.clicked, undefined)
})

test("only the primary button navigates", () => {
  const tr = row(); const a = link(tr)
  handleRowClick(click(node("td", tr), {button: 2}), windowStub(null))
  assert.equal(a.clicked, undefined)
})

test("ctrl or meta opens a new tab and does not click the link", () => {
  const tr = row(); const a = link(tr, "/requests/1")
  for (const mod of ["ctrlKey", "metaKey"]) {
    const w = windowStub(null)
    handleRowClick(click(node("td", tr), {[mod]: true}), w)
    assert.deepEqual(w.opened, [["/requests/1", "_blank", "noopener"]])
  }
  assert.equal(a.clicked, undefined)
})

test("a middle click opens a new tab; other auxclicks do not", () => {
  const tr = row(); link(tr, "/s/2")
  const w = windowStub(null)
  handleRowClick(click(node("td", tr), {type: "auxclick", button: 1}), w)
  handleRowClick(click(node("td", tr), {type: "auxclick", button: 2}), w)
  assert.deepEqual(w.opened, [["/s/2", "_blank", "noopener"]])
})

test("a middle click on an interactive element is left alone", () => {
  const tr = row(); const a = link(tr)
  const w = windowStub(null)
  handleRowClick(click(a, {type: "auxclick", button: 1}), w)
  assert.deepEqual(w.opened, [])
})

test("a text selection inside the row suppresses the click", () => {
  const tr = row(); const a = link(tr)
  const cell = node("td", tr)
  handleRowClick(click(cell), windowStub({isCollapsed: false, anchorNode: cell}))
  assert.equal(a.clicked, undefined)
  handleRowClick(click(cell), windowStub({isCollapsed: true, anchorNode: cell}))
  assert.equal(a.clicked, 1)
  handleRowClick(click(cell), windowStub({isCollapsed: false, anchorNode: node("p")}))
  assert.equal(a.clicked, 2)
})

test("a row with no marked link does nothing", () => {
  const tr = row()
  assert.equal(rowAction(click(node("td", tr)), null), null)
})

test("a marker in a nested table does not make the outer row clickable", () => {
  const outer = row()
  const inner = row(node("td", outer))
  link(inner)
  assert.equal(rowAction(click(node("td", outer)), null), null)
  assert.ok(rowAction(click(node("td", inner)), null))
})

test("the first marked link wins", () => {
  const tr = row(); const first = link(tr, "/a"); link(tr, "/b")
  handleRowClick(click(node("td", tr)), windowStub(null))
  assert.equal(first.clicked, 1)
})

test("a click anywhere inside a popover, such as a row's ⋯ menu, never reaches the row", () => {
  assert.match(INTERACTIVE, /\[popover\]/)
})
