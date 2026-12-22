import assert from "node:assert/strict"
import {test} from "node:test"
import {rowGroups, pageGroups, keepTablePage, installTablePagination} from "./table_pagination.js"

function fixture(count = 61) {
  let callback
  globalThis.MutationObserver = class {
    constructor(fn) { callback = fn }
    observe() {}
  }
  class El {
    constructor(tag, text = "") {
      this.tagName = tag.toUpperCase(); this.nodeType = 1; this.children = []; this.parentElement = null
      this.dataset = {}; this.attrs = {}; this.textContent = text; this.listeners = {}; this.id = ""
      this.classes = new Set()
      this.classList = {toggle: (name, flag) => flag ? this.classes.add(name) : this.classes.delete(name), remove: name => this.classes.delete(name)}
    }
    get isConnected() { return this === body || !!this.parentElement?.isConnected }
    append(child) { if (typeof child === "string") return; child.remove(); this.children.push(child); child.parentElement = this }
    after(child) { child.remove(); const parent = this.parentElement; parent.children.splice(parent.children.indexOf(this) + 1, 0, child); child.parentElement = parent }
    remove() { if (this.parentElement) this.parentElement.children.splice(this.parentElement.children.indexOf(this), 1); this.parentElement = null }
    hasAttribute(key) { return key === "data-native-pager" ? "nativePager" in this.dataset : key in this.attrs }
    setAttribute(key, value) { this.attrs[key] = value }
    getAttribute(key) { return this.attrs[key] }
    matches(selector) { return selector.startsWith("table") && this.tagName === "TABLE" && !this.hasAttribute("data-pagination") }
    closest(selector) { if (selector === "[data-native-pager]" ? this.hasAttribute("data-native-pager") : this.matches(selector)) return this; return this.parentElement?.closest(selector) }
    querySelectorAll(selector) { return this.children.flatMap(child => [...(child.matches(selector) ? [child] : []), ...child.querySelectorAll(selector)]) }
    addEventListener(event, fn) { this.listeners[event] = fn }
  }
  const body = new El("body")
  const table = new El("table"); table.id = "records"
  body.append(table)
  const makeRows = n => Array.from({length: n}, (_, i) => Object.assign(new El("tr", `Record ${i}`), {id: `r${i}`, cells: [{colSpan: 1}, {colSpan: 1}]}))
  table.tBodies = [{rows: makeRows(count)}]
  const doc = {body, createElement: tag => new El(tag), querySelectorAll: selector => body.querySelectorAll(selector)}
  const change = async (target, addedNodes = []) => { callback([{target, addedNodes}]); await Promise.resolve() }
  installTablePagination(doc)
  return {body, table, change, makeRows, nav: () => body.children.find(el => el.hasAttribute("data-native-pager"))}
}

test("detail rows stay with their parent and page bounds clamp", () => {
  const parent = {cells: [{colSpan: 1}, {colSpan: 1}]}
  const detail = {cells: [{colSpan: 7}]}
  const second = {cells: [{colSpan: 1}, {colSpan: 1}]}
  const groups = rowGroups([parent, detail, second])
  assert.deepEqual(groups, [[parent, detail], [second]])
  assert.deepEqual([...pageGroups(groups, 1, 1).visible], [parent, detail])
  assert.equal(pageGroups(groups, 99, 1).page, 2)
})

test("native pages retain the entire ordering, reset on sort/refresh and resize", async () => {
  const f = fixture()
  const hidden = () => f.table.tBodies[0].rows.filter(row => row.classes.has("ix-page-hidden")).length
  assert.equal(hidden(), 36)
  f.nav().children[2].listeners.click()
  assert.ok(f.table.tBodies[0].rows[0].classes.has("ix-page-hidden"))
  assert.ok(!f.table.tBodies[0].rows[25].classes.has("ix-page-hidden"))
  f.table.tBodies[0].rows.reverse()
  await f.change(f.table)
  assert.ok(!f.table.tBodies[0].rows[0].classes.has("ix-page-hidden"))
  assert.match(f.nav().children[1].textContent, /Page 1 of 3/)
  const sizes = f.nav().children[3].children
  sizes[1].listeners.click()
  assert.equal(hidden(), 11)
  assert.equal(sizes[1].getAttribute("aria-pressed"), "true")
  assert.equal(sizes[0].getAttribute("aria-pressed"), "false")
  f.table.tBodies[0].rows = f.makeRows(12)
  await f.change(f.table)
  assert.equal(hidden(), 0)
  assert.equal(f.nav().hidden, true)
})

test("patch removal recreates pager, server ownership unhides and navigation cleans up", async () => {
  const f = fixture()
  const original = f.nav(); original.remove()
  await f.change(f.body)
  assert.equal(f.nav(), original)
  f.table.setAttribute("data-pagination", "server")
  await f.change(f.table)
  assert.equal(f.nav(), undefined)
  assert.ok(f.table.tBodies[0].rows.every(row => !row.classes.has("ix-page-hidden")))
  const g = fixture()
  g.table.remove()
  await g.change(g.body)
  assert.equal(g.nav(), undefined)
})

test("short tables do not gain furniture and growing tables become pageable", async () => {
  const f = fixture(3)
  assert.equal(f.nav(), undefined)
  f.table.tBodies[0].rows = f.makeRows(26)
  await f.change(f.table)
  assert.ok(f.nav())
})

test("a table refresh leaves unchanged pager controls alone", async () => {
  const f = fixture()
  const nav = f.nav()
  for (const [element, key] of [[nav, "hidden"], [nav.children[0], "disabled"], [nav.children[2], "disabled"]]) {
    const previous = element[key]
    Object.defineProperty(element, key, {get: () => previous, set: () => assert.fail(`rewrote ${key}`)})
  }
  for (const choice of nav.children[3].children) choice.setAttribute = () => assert.fail("rewrote page size")
  await f.change(f.table)
})

test("a class-only LiveView patch preserves the browser page slice", () => {
  const classes = new Set()
  keepTablePage({tagName: "TR", classList: {contains: () => true}}, {tagName: "TR", classList: {add: name => classes.add(name)}})
  assert.ok(classes.has("ix-page-hidden"))
})
