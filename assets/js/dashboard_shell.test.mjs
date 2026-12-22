import test from "node:test"
import assert from "node:assert/strict"
import {dashboardShell, installToasts} from "./dashboard_shell.js"

function main(id = "page", landmarks = []) {
  return {
    id, isConnected: true, landmarks,
    hasAttribute: name => name === "data-phx-main",
    querySelector() { return this.landmarks[0] },
    querySelectorAll() { return this.landmarks },
    appendChild(node) { this.landmarks.push(node) }
  }
}

test("live navigation gives the destination its existing landmarks once, with fresh page-owned controls", () => {
  const component = {remove() { this.removed = true }}
  const trigger = {parentElement: {replaceWith(node) { this.replacement = node }}}
  const menu = {open: true}
  const header = {
    querySelector: selector => selector === "#notifications-bell > #product-news-open" ? trigger : null,
    querySelectorAll: selector => selector.includes("[data-phx-component]") ? [component] : [menu]
  }
  const sidebar = {querySelector: () => null, querySelectorAll: () => []}
  const old = main("page", [header, sidebar])
  const next = main()
  const dom = dashboardShell()
  dom.onPatchStart(old)
  dom.onPatchStart(old)
  assert.equal(menu.open, true)
  assert.equal(component.removed, undefined)

  old.isConnected = false
  dom.onPatchStart({hasAttribute: () => false})
  dom.onPatchStart(next)
  dom.onPatchStart(next)
  assert.deepEqual(next.landmarks, [header, sidebar])
  assert.equal(menu.open, false)
  assert.equal(component.removed, true)
  assert.equal(trigger.parentElement.replacement, trigger)
})

test("a different main ID or an already-rendered destination keeps its own shell", () => {
  const old = main("page", [{}])
  for (const next of [main("other"), main("page", [{}])]) {
    const original = [...next.landmarks]
    const dom = dashboardShell()
    dom.onPatchStart(old)
    old.isConnected = false
    dom.onPatchStart(next)
    assert.deepEqual(next.landmarks, original)
  }
})

test("toasts animate both directions and commit dismissal after the exit", async () => {
  let Toast
  const timers = new Map()
  const motions = []
  let reduced = false
  const window = {
    HTMLElement: class extends EventTarget {},
    customElements: {define(_name, type) { Toast = type }},
    matchMedia: () => ({matches: reduced}),
    clearTimeout: id => timers.delete(id),
    setTimeout(callback, delay) {
      const id = Symbol()
      timers.set(id, {callback, delay})
      return id
    }
  }
  installToasts(window)
  const toast = new Toast()
  const button = {click() { dismissed++ }}
  let dismissed = 0
  toast.isConnected = true
  toast.querySelector = () => button
  toast.animate = (frames, options) => {
    const {promise, resolve, reject} = Promise.withResolvers()
    const motion = {frames, options, finished: promise, finish: resolve, cancel: reject}
    // Entry animations have no consumer for finished.
    promise.catch(() => {})
    motions.push(motion)
    return motion
  }
  toast.attributeChangedCallback("data-toast-message", null, "First")
  toast.connectedCallback()
  assert.equal(motions.length, 1)
  assert.deepEqual(motions[0].frames.map(f => f.opacity), [0, 1])
  const first = timers.get(toast.timer)
  first.callback()
  assert.equal(dismissed, 0)
  assert.equal(first.delay + motions[1].options.duration, 4500)
  assert.deepEqual(motions[1].frames, [...motions[0].frames].reverse())

  // A fresh message supersedes even a dismissal that is already animating.
  toast.attributeChangedCallback("data-toast-message", "First", "Second")
  await Promise.resolve()
  assert.equal(dismissed, 0)
  const click = {type: "click", target: {closest: () => button}, stopPropagation() {}}
  toast.handleEvent(click)
  toast.handleEvent(click)
  assert.equal(motions.length, 4)
  motions.at(-1).finish()
  await Promise.resolve()
  assert.equal(toast.hidden, true)
  assert.equal(dismissed, 1)

  reduced = true
  toast.hidden = false
  toast.attributeChangedCallback("hidden", "", null)
  assert.equal(timers.get(toast.timer).delay, 4500)
  timers.get(toast.timer).callback()
  assert.equal(dismissed, 2)
  assert.equal(toast.hidden, true)
  assert.equal(motions.length, 4)
  toast.disconnectedCallback()
  assert.equal(timers.size, 0)
})
