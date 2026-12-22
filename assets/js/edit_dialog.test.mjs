import assert from "node:assert/strict"
import {test} from "node:test"
import EditDialog, {editDialogState} from "./edit_dialog.js"

function fixture(dataset = {}) {
  const events = new Map()
  const state = {cancelClicks: 0, titleFocus: 0, fieldFocus: 0, keepFocus: 0, restored: 0, opens: 0, closes: 0}
  const trigger = {isConnected: true, focus: () => state.restored++}
  globalThis.document = {activeElement: trigger, documentElement: {style: {overflow: "auto"}}}
  const field = {isConnected: true, focus: () => state.fieldFocus++}
  const discard = {hidden: true, querySelector: () => ({focus: () => state.keepFocus++})}
  const el = {
    dataset,
    open: false,
    modal: false,
    scrollTop: 0,
    matches: selector => selector === ":modal" && el.modal,
    contains: node => node === field,
    addEventListener: (name, fn) => events.set(name, fn),
    removeEventListener: name => events.delete(name),
    querySelector: selector => selector === "h2" ? {focus: () => state.titleFocus++} :
      selector === "[data-editor-discard]" ? discard :
      selector === "[data-editor-error]" ? null : {click: () => state.cancelClicks++},
    showModal() {
      if (this.open && !this.modal) throw new Error("InvalidStateError")
      this.open = true
      this.modal = true
      this.scrollTop = 0
      state.opens++
    },
    close() { this.open = false; this.modal = false; state.closes++ },
  }
  const hook = {...EditDialog, el}
  hook.mounted()
  return {hook, events, state, discard, field}
}

const click = marker => ({target: {closest: selector => selector === marker ? {} : null},
  preventDefault() { this.prevented = true },
  stopImmediatePropagation() { this.stopped = true }})

test("opens in the top layer and retains dirty state and focus on patches", () => {
  const {hook, events, state, field} = fixture()
  assert.equal(hook.el.open, true)
  assert.equal(document.documentElement.style.overflow, "hidden")
  events.get("input")({target: field})
  hook.updated()
  assert.equal(hook.dirty, true)
  assert.equal(state.titleFocus, 1)
  assert.equal(state.opens, 1)
  hook.destroyed()
  assert.equal(hook.el.open, false)
  assert.equal(document.documentElement.style.overflow, "auto")
  assert.equal(state.restored, 1)
  assert.equal(events.size, 0)
})

test("returning from review protects changes already staged on the server", () => {
  const {events, discard} = fixture({editorStaged: "true"})
  const cancel = click("[data-editor-cancel]")
  events.get("click")(cancel)
  assert.equal(cancel.prevented, true)
  assert.equal(discard.hidden, false)
})

test("an unguarded dialog closes over staged edits without asking", () => {
  const {events, state, field, discard, hook} = fixture({editorUnguarded: "true"})
  events.get("change")({target: field})
  const cancel = click("[data-editor-cancel]")
  events.get("click")(cancel)
  assert.equal(hook.dirty, false)
  assert.equal(cancel.prevented, undefined)
  assert.equal(discard.hidden, true)
  events.get("cancel")({preventDefault() {}})
  assert.equal(state.cancelClicks, 1)
})

test("dirty cancellation requires an inline choice and keep editing preserves the draft", () => {
  const {events, state, field, discard, hook} = fixture()
  events.get("change")({target: field})
  const cancel = click("[data-editor-cancel]")
  events.get("click")(cancel)
  assert.equal(cancel.prevented, true)
  assert.equal(cancel.stopped, true)
  assert.equal(discard.hidden, false)
  assert.equal(state.keepFocus, 1)
  events.get("click")(click("[data-editor-keep]"))
  assert.equal(discard.hidden, true)
  assert.equal(state.fieldFocus, 1)
  assert.equal(hook.dirty, true)
})

test("Escape uses server cancellation, or backs out of the discard choice", () => {
  const {events, state, discard, hook} = fixture()
  const escape = {preventDefault() { this.prevented = true }}
  events.get("cancel")(escape)
  assert.equal(escape.prevented, true)
  assert.equal(state.cancelClicks, 1)
  assert.equal(hook.el.open, true)
  discard.hidden = false
  events.get("cancel")(escape)
  assert.equal(state.cancelClicks, 1)
  assert.equal(discard.hidden, true)
})

test("clean Cancel and explicit Discard allow the LiveView command through", () => {
  const {events, field} = fixture()
  const clean = click("[data-editor-cancel]")
  events.get("click")(clean)
  assert.equal(clean.prevented, undefined)
  events.get("input")({target: field})
  const confirmed = click("[data-editor-confirm]")
  events.get("click")(confirmed)
  assert.equal(confirmed.prevented, undefined)
})

test("patches preserve native modal state while still running disclosure handling", () => {
  let delegated = false
  let keptOpen = false
  const dom = editDialogState({onBeforeElUpdated: () => { delegated = true }})
  const from = {tagName: "DIALOG", open: true, getAttribute: () => "EditDialog"}
  const to = {tagName: "DIALOG", setAttribute: name => { keptOpen = name === "open" }}
  dom.onBeforeElUpdated(from, to)
  assert.equal(delegated, true)
  assert.equal(keptOpen, true)
  keptOpen = false
  dom.onBeforeElUpdated(from, {...to, tagName: "DETAILS"})
  assert.equal(keptOpen, false)
})

test("a new save error is brought into view once, without stealing focus on later patches", () => {
  const {hook} = fixture()
  let scrolled = 0
  let focused = 0
  const error = {textContent: "Could not save", scrollIntoView: () => scrolled++, focus: () => focused++}
  const originalQuery = hook.el.querySelector
  hook.el.querySelector = selector => selector === "[data-editor-error]" ? error : originalQuery(selector)
  hook.updated()
  hook.updated()
  assert.equal(scrolled, 1)
  assert.equal(focused, 1)
})

test("an open dialog demoted by a patch regains native modality and the active draft field", () => {
  const {hook, events, state, field} = fixture()
  events.get("input")({target: field})
  document.activeElement = field
  // Model the failed-save browser state:
  // the attribute is open, but the dialog no longer belongs to the top layer.
  hook.el.modal = false
  hook.el.scrollTop = 240
  hook.updated()
  assert.equal(hook.el.matches(":modal"), true)
  assert.equal(hook.el.open, true)
  assert.equal(hook.el.scrollTop, 240)
  assert.equal(state.closes, 1)
  assert.equal(state.opens, 2)
  assert.equal(state.fieldFocus, 1)
  assert.equal(hook.dirty, true)
  hook.updated()
  assert.equal(state.closes, 1)
  assert.equal(state.opens, 2)
  assert.equal(state.fieldFocus, 1)
})

test("a closed patched dialog reopens without moving focus outside the editor", () => {
  const {hook, state} = fixture()
  hook.el.open = false
  hook.el.modal = false
  hook.updated()
  assert.equal(hook.el.matches(":modal"), true)
  assert.equal(state.closes, 0)
  assert.equal(state.opens, 2)
  assert.equal(state.restored, 0)
})
