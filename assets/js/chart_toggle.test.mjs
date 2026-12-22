import assert from "node:assert/strict"
import {test} from "node:test"
import {
  applyMeasure, applyView, measureKey, readChoice, readMeasure, storageKey, writeChoice, writeMeasure,
} from "./chart_toggle.js"

const memory = () => {
  const data = new Map()
  return {getItem: (k) => data.get(k) ?? null, setItem: (k, v) => data.set(k, v)}
}
const throwing = {
  getItem() { throw new Error("blocked") },
  setItem() { throw new Error("blocked") },
}

function root() {
  const attrs = {}
  const button = (view) => {
    const a = {"data-view-set": view}
    return {a, getAttribute: (n) => a[n], setAttribute: (n, v) => { a[n] = v }}
  }
  const buttons = [button("chart"), button("table")]
  return {
    attrs, buttons,
    setAttribute: (n, v) => { attrs[n] = v },
    querySelectorAll: () => buttons,
  }
}

test("a choice round-trips per viz id", () => {
  const s = memory()
  assert.equal(readChoice(s, "a"), null)
  assert.equal(writeChoice(s, "a", "table"), true)
  assert.equal(readChoice(s, "a"), "table")
  assert.equal(readChoice(s, "b"), null)
  assert.equal(storageKey("a"), "ixway:viz:a")
})

test("unavailable storage and junk values fall back to the server default", () => {
  assert.equal(readChoice(throwing, "a"), null)
  assert.equal(writeChoice(throwing, "a", "table"), false)
  assert.equal(readChoice(null, "a"), null)
  const s = memory()
  s.setItem(storageKey("a"), "pie")
  assert.equal(readChoice(s, "a"), null)
  assert.equal(writeChoice(s, "a", "pie"), false)
})

test("applyView sets data-view and aria-pressed together", () => {
  const r = root()
  applyView(r, "table")
  assert.equal(r.attrs["data-view"], "table")
  assert.deepEqual(r.buttons.map((b) => b.a["aria-pressed"]), ["false", "true"])
  applyView(r, "bogus")
  assert.equal(r.attrs["data-view"], "table")
})

function measureRoot(withMeasure = true) {
  const attrs = withMeasure ? {"data-measure": "cost"} : {}
  const button = (m) => {
    const a = {"data-measure-set": m}
    return {a, getAttribute: (n) => a[n], setAttribute: (n, v) => { a[n] = v }}
  }
  const buttons = [button("cost"), button("tokens")]
  return {
    attrs, buttons,
    hasAttribute: (n) => n in attrs,
    setAttribute: (n, v) => { attrs[n] = v },
    querySelectorAll: () => buttons,
  }
}

test("the measure is one remembered value, not one per viz", () => {
  const s = memory()
  assert.equal(readMeasure(s), null)
  assert.equal(writeMeasure(s, "tokens"), true)
  assert.equal(readMeasure(s), "tokens")
  assert.equal(measureKey, "ixway:measure")
  assert.equal(writeMeasure(s, "euros"), false)
  assert.equal(readMeasure(s), "tokens")
})

test("unavailable storage and junk measures leave the server's cost", () => {
  assert.equal(readMeasure(throwing), null)
  assert.equal(writeMeasure(throwing, "tokens"), false)
  assert.equal(readMeasure(null), null)
  const s = memory()
  s.setItem(measureKey, "euros")
  assert.equal(readMeasure(s), null)
})

test("applyMeasure sets data-measure and aria-pressed together, only on a viz that has the switch", () => {
  const r = measureRoot()
  applyMeasure(r, "tokens")
  assert.equal(r.attrs["data-measure"], "tokens")
  assert.deepEqual(r.buttons.map((b) => b.a["aria-pressed"]), ["false", "true"])
  applyMeasure(r, "bogus")
  assert.equal(r.attrs["data-measure"], "tokens")
  const plain = measureRoot(false)
  applyMeasure(plain, "tokens")
  assert.equal("data-measure" in plain.attrs, false)
})
