import assert from "node:assert/strict"
import {test} from "node:test"
import {KEY, MAX_PROFILES, PARAM, installFlowLayout, layoutParams, readLayouts, writeLayout} from "./flow_layout.js"

function browser(initial) {
  const values = new Map(initial === undefined ? [] : [[KEY, initial]])
  const listeners = new Map()
  return {
    values,
    listeners,
    localStorage: {
      getItem: key => (values.has(key) ? values.get(key) : null),
      setItem: (key, value) => values.set(key, value),
      removeItem: key => values.delete(key),
    },
    addEventListener: (name, callback) => listeners.set(name, callback),
  }
}

test("a move is kept per profile and sent back as a connect param", () => {
  const b = browser()
  writeLayout(b, {profile: "ixway/test", nodes: {"lane-0": [400, 120]}})
  writeLayout(b, {profile: "new", nodes: {end: [900, 10.5]}})
  assert.deepEqual(readLayouts(b), {"ixway/test": {"lane-0": [400, 120]}, new: {end: [900, 10.5]}})
  assert.deepEqual(layoutParams(b), {[PARAM]: readLayouts(b)})
})

test("Reset layout forgets one profile's places, and nothing is sent when none are kept", () => {
  const b = browser(JSON.stringify({"ixway/test": {"lane-0": [1, 2]}}))
  writeLayout(b, {profile: "ixway/test", nodes: {}})
  assert.equal(b.values.has(KEY), false)
  assert.deepEqual(layoutParams(b), {})
})

test("the oldest profiles go first beyond the limit", () => {
  const b = browser()
  for (let i = 0; i <= MAX_PROFILES; i++) writeLayout(b, {profile: `p${i}`, nodes: {end: [i, i]}})
  const kept = Object.keys(readLayouts(b))
  assert.equal(kept.length, MAX_PROFILES)
  assert.equal(kept.includes("p0"), false)
  assert.equal(kept.at(-1), `p${MAX_PROFILES}`)
})

test("unreadable or refused storage keeps nothing and never throws", () => {
  assert.deepEqual(readLayouts(browser("not json")), {})
  assert.deepEqual(readLayouts(browser("[1, 2]")), {})
  const refusing = {
    get localStorage() {
      throw new Error("SecurityError")
    },
  }
  assert.deepEqual(layoutParams(refusing), {})
  assert.doesNotThrow(() => writeLayout(refusing, {profile: "p", nodes: {end: [0, 0]}}))
  const full = browser()
  full.localStorage.setItem = () => {
    throw new Error("QuotaExceededError")
  }
  assert.doesNotThrow(() => writeLayout(full, {profile: "p", nodes: {end: [0, 0]}}))
})

test("the page writes what the server pushes", () => {
  const b = browser()
  installFlowLayout(b)
  b.listeners.get("phx:routing-flow-layout")({detail: {profile: "ixway/test", nodes: {start: [0, -40]}}})
  assert.deepEqual(readLayouts(b), {"ixway/test": {start: [0, -40]}})
  b.listeners.get("phx:routing-flow-layout")({detail: {profile: ""}})
  assert.deepEqual(readLayouts(b), {"ixway/test": {start: [0, -40]}})
})
