import assert from "node:assert/strict"
import {afterEach, test} from "node:test"
import SettingsNavigation from "./settings_navigation.js"

const globals = ["window", "document", "requestAnimationFrame"]
const originals = Object.fromEntries(globals.map(name => [name, globalThis[name]]))
afterEach(() => {
  for (const name of globals) {
    if (originals[name] === undefined) delete globalThis[name]
    else globalThis[name] = originals[name]
  }
})

function fixture({hash = "", locations = {}} = {}) {
  const elements = new Map()
  const events = new Map()
  const windowEvents = new Map()
  const serverEvents = new Map()
  const redirects = []
  const root = {
    dataset: {settingsLocations: JSON.stringify(locations)},
    contains: target => [...elements.values()].includes(target),
    addEventListener: (name, callback) => events.set(name, callback),
    removeEventListener: name => events.delete(name),
  }
  globalThis.document = {getElementById: id => elements.get(id)}
  globalThis.window = {
    location: {hash, href: `https://ixway.test/settings${hash}`, replace: path => redirects.push(path)},
    addEventListener: (name, callback) => windowEvents.set(name, callback),
    removeEventListener: name => windowEvents.delete(name),
  }
  globalThis.requestAnimationFrame = callback => callback()
  const hook = {
    ...SettingsNavigation, el: root,
    handleEvent: (name, callback) => serverEvents.set(name, callback),
  }
  return {hook, root, elements, events, windowEvents, serverEvents, redirects}
}

test("deep links open every containing disclosure and focus the control", () => {
  const f = fixture({hash: "#setting-intel-bits"})
  const group = {tagName: "DETAILS", open: false, parentElement: f.root}
  const advanced = {tagName: "DETAILS", open: false, parentElement: group}
  let scrolled = false
  let focused = false
  f.elements.set("setting-intel-bits", {
    tagName: "FORM", parentElement: advanced,
    scrollIntoView: () => { scrolled = true },
    querySelector: () => ({focus: () => { focused = true }}),
  })
  f.hook.mounted()
  assert.equal(group.open, true)
  assert.equal(advanced.open, true)
  assert.equal(scrolled, true)
  assert.equal(focused, true)
  f.hook.destroyed()
  assert.equal(f.events.size, 0)
  assert.equal(f.windowEvents.size, 0)
})

test("old anchors redirect to their canonical section and malformed anchors are harmless", () => {
  const destination = "/settings?section=insights#setting-intel-bits"
  const f = fixture({hash: "#setting-intel-bits", locations: {"setting-intel-bits": destination}})
  f.hook.mounted()
  assert.deepEqual(f.redirects, [destination])
  window.location.href = `https://ixway.test${destination}`
  f.hook.reveal()
  assert.deepEqual(f.redirects, [destination], "an absent conditional target must not loop on its destination")
  window.location.hash = "#%zz"
  assert.doesNotThrow(() => f.hook.reveal())
})

test("the control a link landed on is marked for a moment, then unmarked", async () => {
  const f = fixture({hash: "#setting-extract-model"})
  const attributes = new Set()
  f.elements.set("setting-extract-model", {
    tagName: "FORM", parentElement: f.root,
    scrollIntoView: () => {},
    querySelector: () => null,
    setAttribute: name => attributes.add(name),
    removeAttribute: name => attributes.delete(name),
  })
  const timers = []
  const realSetTimeout = globalThis.setTimeout
  globalThis.setTimeout = (callback, ms) => { timers.push({callback, ms}); return timers.length }
  try {
    f.hook.mounted()
    assert.ok(attributes.has("data-sought"))
    assert.equal(timers.length, 1)
    assert.ok(timers[0].ms > 0)
    timers[0].callback()
    assert.ok(!attributes.has("data-sought"))
  } finally {
    globalThis.setTimeout = realSetTimeout
    f.hook.destroyed()
  }
})

test("the destination panel is visible before the patch replies and a second click wins", () => {
  const f = fixture()
  const links = ["shaping", "caching"].map(id => {
    const panel = {hidden: id === "caching"}
    f.elements.set(id, panel)
    return {
      href: `https://ixway.test/configure/optimization?tab=${id}`, current: !panel.hidden,
      getAttribute: () => id,
      setAttribute() { this.current = true },
      removeAttribute() { this.current = false },
    }
  })
  f.root.querySelectorAll = () => links
  f.hook.mounted()
  const start = f.windowEvents.get("phx:page-loading-start")
  for (const next of [links[1], links[0]]) {
    start({detail: {kind: "patch", to: next.href}})
    for (const link of links) {
      assert.equal(link.current, link === next)
      assert.equal(f.elements.get(link.getAttribute()).hidden, link !== next)
    }
  }
  f.hook.destroyed()
})

test("an anchor in the hidden sibling panel opens its canonical tab", () => {
  const id = "setting-semantic_cache-enabled"
  const destination = `/configure/optimization?tab=caching#${id}`
  const f = fixture({hash: `#${id}`, locations: {[id]: destination}})
  f.elements.set(id, {closest: () => ({hidden: true})})
  f.hook.mounted()
  assert.deepEqual(f.redirects, [destination])
  f.hook.destroyed()
})
