import assert from "node:assert/strict"
import {afterEach, test} from "node:test"
import ReviewGuard, {leaves, prompt} from "./review_guard.js"

const location = {href: "https://ixway.test/configure/data?tab=x", origin: "https://ixway.test", pathname: "/configure/data", search: "?tab=x"}

function link(href, {phxLink, target, download = false, verify = false} = {}) {
  return {
    dataset: phxLink ? {phxLink} : {},
    target: target ?? "",
    getAttribute: name => (name === "href" ? href : null),
    hasAttribute: name => name === "download" && download,
    closest: selector => (selector === "[data-review-verify]" && verify ? {} : null),
  }
}

test("a patch, a fragment, a new tab, a download and verification stay; a navigation leaves", () => {
  assert.equal(leaves(link("/configure/data?tab=y", {phxLink: "patch"}), location), false)
  assert.equal(leaves(link("#setting-x"), location), false)
  assert.equal(leaves(link("/configure/data?tab=x#setting-x"), location), false)
  assert.equal(leaves(link("/requests", {target: "_blank"}), location), false)
  assert.equal(leaves(link("/export.csv", {download: true}), location), false)
  assert.equal(leaves(link("/users/log-in", {verify: true}), location), false)
  assert.equal(leaves(link("/configure/routing", {phxLink: "redirect"}), location), true)
  assert.equal(leaves(link("https://example.com/"), location), true)
  assert.equal(leaves(null, location), false)
})

test("the question names how many changes would be lost", () => {
  assert.equal(prompt("1"), "You have 1 unsaved change on this page. Leave and discard them?")
  assert.equal(prompt(3), "You have 3 unsaved changes on this page. Leave and discard them?")
})

const globals = ["window", "document"]
const originals = Object.fromEntries(globals.map(name => [name, globalThis[name]]))
afterEach(() => {
  for (const name of globals) {
    if (originals[name] === undefined) delete globalThis[name]
    else globalThis[name] = originals[name]
  }
})

function mount(confirmAnswer) {
  const windowEvents = new Map()
  const documentEvents = new Map()
  const asked = []
  globalThis.window = {
    location,
    confirm: question => { asked.push(question); return confirmAnswer },
    addEventListener: (name, fn) => windowEvents.set(name, fn),
    removeEventListener: name => windowEvents.delete(name),
  }
  globalThis.document = {
    addEventListener: (name, fn) => documentEvents.set(name, fn),
    removeEventListener: name => documentEvents.delete(name),
  }
  const hook = {...ReviewGuard, el: {dataset: {count: "2"}}}
  hook.mounted()
  return {hook, windowEvents, documentEvents, asked}
}

function click(target) {
  const event = {
    target: {closest: () => target}, button: 0, defaultPrevented: false,
    prevented: false, stopped: false,
    preventDefault() { this.prevented = true }, stopImmediatePropagation() { this.stopped = true },
  }
  return event
}

test("leaving asks, a refusal keeps the reader on the page, and unmounting removes every listener", () => {
  const f = mount(false)
  const event = click(link("/configure/routing", {phxLink: "redirect"}))
  f.documentEvents.get("click")(event)
  assert.equal(f.asked.length, 1)
  assert.ok(event.prevented && event.stopped)

  const unload = {preventDefault() { this.prevented = true }}
  f.windowEvents.get("beforeunload")(unload)
  assert.ok(unload.prevented)
  assert.match(unload.returnValue, /2 unsaved changes/)

  f.hook.destroyed()
  assert.equal(f.windowEvents.size, 0)
  assert.equal(f.documentEvents.size, 0)
})

test("submitting the verification step leaves without asking", () => {
  const f = mount(false)
  f.documentEvents.get("submit")({target: {closest: selector => (selector === "[data-review-verify]" ? {} : null)}})
  const unload = {preventDefault() { this.prevented = true }}
  f.windowEvents.get("beforeunload")(unload)
  assert.equal(unload.prevented, undefined)
})

test("server-directed loss of access allows the immediate login redirect", () => {
  const f = mount(false)
  f.windowEvents.get("phx:access_revoked")()
  const unload = {preventDefault() { this.prevented = true }}
  f.windowEvents.get("beforeunload")(unload)
  assert.equal(unload.prevented, undefined)
})
