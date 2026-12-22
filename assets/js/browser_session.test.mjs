import assert from "node:assert/strict"
import {test} from "node:test"
import syncBrowserSession, {browserActivity, BrowserActivity} from "./browser_session.js"

function fixture(marker, stored = marker, recoveryPath) {
  const listeners = new Map()
  const values = new Map([["ixway.browser-session", stored]])
  let disconnects = 0
  let reloads = 0
  const visits = []
  const browser = {
    localStorage: {getItem: key => values.get(key), setItem: (key, value) => values.set(key, value)},
    addEventListener: (name, callback) => listeners.set(name, callback),
    location: {reload: () => reloads++, assign: path => visits.push(path)},
  }
  syncBrowserSession({disconnect: () => disconnects++}, marker, browser, recoveryPath)
  return {listeners, values, visits, counts: () => ({disconnects, reloads})}
}

test("a newly authenticated page publishes its session without reloading itself", () => {
  const f = fixture("fresh-session", "expired-session")
  assert.equal(f.values.get("ixway.browser-session"), "fresh-session")
  assert.deepEqual(f.counts(), {disconnects: 0, reloads: 0})
})

test("an old settings tab reloads with the new cookie after login in another tab", () => {
  const f = fixture("expired-session")
  f.values.set("ixway.browser-session", "fresh-session")
  f.listeners.get("storage")({key: "ixway.browser-session", newValue: "fresh-session"})
  f.listeners.get("focus")()
  assert.deepEqual(f.counts(), {disconnects: 1, reloads: 1})
})

test("returning to a suspended tab checks for a missed login or logout", () => {
  for (const marker of ["fresh-session", "anonymous"]) {
    const f = fixture("old-session")
    f.values.set("ixway.browser-session", marker)
    f.listeners.get("focus")()
    assert.deepEqual(f.counts(), {disconnects: 1, reloads: 1})
  }
})

test("same-session and unrelated storage changes preserve the page", () => {
  const f = fixture("same-session")
  f.listeners.get("storage")({key: "ixway.browser-session", newValue: "same-session"})
  f.listeners.get("storage")({key: "phx:theme", newValue: "dark"})
  f.listeners.get("storage")({key: "ixway.browser-session", newValue: null})
  f.listeners.get("focus")()
  assert.deepEqual(f.counts(), {disconnects: 0, reloads: 0})
})

test("a timeout tab keeps its recovery path and listens without publishing", () => {
  const key = "ixway.browser-session"
  const recoveryPath = "/users/log-in?resume=server-ticket"
  const f = fixture(undefined, "expired-session", recoveryPath)
  assert.equal(f.values.get(key), "expired-session")
  f.listeners.get("focus")()
  f.listeners.get("storage")({key, newValue: "anonymous"})
  assert.deepEqual(f.visits, [])

  f.values.set(key, "fresh-session")
  f.listeners.get("focus")()
  f.listeners.get("storage")({key, newValue: "fresh-session"})
  assert.deepEqual(f.visits, [recoveryPath])
  assert.deepEqual(f.counts(), {disconnects: 1, reloads: 0})
})

test("unavailable browser storage does not interrupt authentication or socket startup", () => {
  const browser = {get localStorage() {throw new Error("storage disabled")}}
  assert.doesNotThrow(() => syncBrowserSession({}, "current-session", browser))
})

test("only trusted foreground input on a connected root sends activity once per interval", () => {
  const listeners = new Map()
  const page = {
    visibilityState: "visible",
    focused: true,
    hasFocus() { return this.focused },
    addEventListener: (name, callback) => listeners.set(name, callback),
    removeEventListener: name => listeners.delete(name),
  }
  const originalDocument = globalThis.document
  const originalPerformance = globalThis.performance
  let time = 0
  globalThis.document = page
  globalThis.performance = {now: () => time}
  const signals = []
  const hook = {...BrowserActivity, pushEvent: (...args) => { signals.push(args); return Promise.resolve() }}

  try {
    hook.mounted()
    hook.disconnected()
    listeners.get("pointerdown")({isTrusted: true})
    hook.reconnected()
    page.visibilityState = "hidden"
    listeners.get("pointerdown")({isTrusted: true})
    page.visibilityState = "visible"
    page.focused = false
    listeners.get("pointerdown")({isTrusted: true})
    page.focused = true
    listeners.get("click")({isTrusted: false})
    listeners.get("keydown")({isTrusted: true, repeat: true})
    assert.deepEqual(signals, [])
    assert.equal(listeners.has("focus"), false)
    assert.equal(listeners.has("mousemove"), false)
    assert.equal(listeners.has("phx:navigate"), false)

    listeners.get("input")({isTrusted: true})
    listeners.get("pointerdown")({isTrusted: true})
    assert.deepEqual(signals, [["browser_activity", {}]])
    hook.destroyed()
    assert.equal(listeners.size, 0)

    const follow = browserActivity(() => { signals.push("follow-up"); return true }, page, () => time)
    time = 59_999
    listeners.get("keydown")({isTrusted: true})
    assert.equal(signals.length, 1)
    time = 60_000
    listeners.get("keydown")({isTrusted: true})
    assert.deepEqual(signals, [["browser_activity", {}], "follow-up"])
    follow()
  } finally {
    if (originalDocument === undefined) delete globalThis.document
    else globalThis.document = originalDocument
    globalThis.performance = originalPerformance
  }
})
