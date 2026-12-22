import assert from "node:assert/strict"
import {test} from "node:test"
import FlowField, {composing, fit, originalOf, payload} from "./flow_field.js"

// The page's focus, enough for the hook to tell whether its field still has it.
globalThis.document = {activeElement: null}

test("a rename or a definition is sent only when it differs from what the server rendered", () => {
  const rename = {op: "rename", task: "2", field: "name"}
  assert.deepEqual(payload(rename, "UI work", "task_3"), {op: "rename", task: "2", name: "UI work"})
  assert.equal(payload(rename, "task_3", "task_3"), null)
  assert.equal(payload(rename, " task_3 ", "task_3"), null)

  // A definition may be emptied: blank removes it on the server.
  const define = {op: "define", task: "0", field: "definition"}
  assert.deepEqual(payload(define, "", "Screens."), {op: "define", task: "0", definition: ""})
  assert.equal(payload(define, "", null), null)
})

test("a field that wraps holds one line: a line break pasted in is sent as a space", () => {
  const define = {op: "define", task: "0", field: "definition"}
  assert.deepEqual(payload(define, "Screens\n and  components", "Screens."), {
    op: "define",
    task: "0",
    definition: "Screens and  components",
  })
  assert.equal(payload(define, "Screens.\n", "Screens."), null)
})

test("a new task is sent with the name as typed, never empty, and names no task", () => {
  const add = {op: "add", field: "name"}
  assert.deepEqual(payload(add, "architecture work", ""), {op: "add", name: "architecture work"})
  assert.equal(payload(add, "   ", ""), null)
})

function field(dataset, rendered, invalid = false) {
  const listeners = {}
  const input = {
    value: rendered,
    listeners,
    attrs: {value: rendered, "aria-invalid": invalid ? "true" : null},
    getAttribute(name) {
      return this.attrs[name] ?? null
    },
    // An input's value attribute, or a textarea's text: what the server rendered.
    get defaultValue() {
      return this.attrs.value
    },
    addEventListener: (name, fn) => (listeners[name] = fn),
    removeEventListener: name => delete listeners[name],
    blur() {
      if (document.activeElement === input) document.activeElement = null
      listeners.blur?.()
    },
  }
  const own = {}
  const el = {
    dataset,
    querySelector: () => input,
    addEventListener: (name, fn) => (own[name] = fn),
    removeEventListener: name => delete own[name],
  }
  return {el, input, own}
}

function key(name) {
  return {
    key: name,
    stopped: false,
    prevented: false,
    stopPropagation() {
      this.stopped = true
    },
    preventDefault() {
      this.prevented = true
    },
  }
}

test("typing sends nothing; Enter leaves the field, which commits once, and the server's name shows", () => {
  const {el, input, own} = field({op: "rename", task: "0", field: "name"}, "task_1")
  const pushed = []
  const hook = {
    ...FlowField,
    el,
    pushEvent: (name, value, reply) => {
      pushed.push([name, value])
      // The server renamed it; its render arrives before the reply.
      input.attrs.value = "ui_work"
      reply()
    },
  }
  hook.mounted()
  document.activeElement = input

  input.value = "UI work"
  const typed = key("w")
  input.listeners.keydown(typed)
  assert.equal(typed.stopped, true, "Hakushi's keyboard does not see the keys")
  assert.equal(pushed.length, 0)

  const enter = key("Enter")
  input.listeners.keydown(enter)
  assert.equal(enter.prevented, true)
  assert.deepEqual(pushed, [["profile_task", {op: "rename", task: "0", name: "UI work"}]])
  assert.equal(input.value, "ui_work")

  // Leaving again with nothing new sends nothing.
  input.listeners.blur()
  assert.equal(pushed.length, 1)

  hook.destroyed()
  assert.deepEqual(Object.keys(input.listeners), [])
  assert.deepEqual(Object.keys(own), [])
})

test("Escape puts the saved value back and sends nothing", () => {
  const {el, input} = field({op: "define", task: "1", field: "definition"}, "Screens.")
  const pushed = []
  const hook = {...FlowField, el, pushEvent: (...args) => pushed.push(args)}
  hook.mounted()
  document.activeElement = input

  input.value = "Something else"
  input.listeners.keydown(key("Escape"))
  assert.equal(input.value, "Screens.")
  assert.equal(pushed.length, 0)
  hook.destroyed()
})

test("Add task sends on Enter or its button, keeps focus, and empties only when accepted", () => {
  const {el, input, own} = field({op: "add", field: "name"}, "")
  const pushed = []
  let refuse = false
  const hook = {
    ...FlowField,
    el,
    pushEvent: (name, value, reply) => {
      pushed.push([name, value])
      input.attrs["aria-invalid"] = refuse ? "true" : null
      reply()
    },
  }
  hook.mounted()
  document.activeElement = input

  input.value = "UI work"
  input.listeners.keydown(key("Enter"))
  assert.deepEqual(pushed, [["profile_task", {op: "add", name: "UI work"}]])
  assert.equal(input.value, "", "emptied for the next one")
  assert.equal(document.activeElement, input, "focus stays to type the next")

  // Leaving the field sends nothing: only Enter or the button add a task.
  input.value = "half typed"
  input.listeners.blur()
  assert.equal(pushed.length, 1)

  // The button; a refused name stays so it can be corrected.
  refuse = true
  input.value = "Other"
  own.click({target: {closest: selector => (selector === "[data-commit]" ? {} : null)}})
  assert.deepEqual(pushed[1], ["profile_task", {op: "add", name: "Other"}])
  assert.equal(input.value, "Other")

  // A click elsewhere in the field is not the button.
  own.click({target: {closest: () => null}})
  assert.equal(pushed.length, 2)
  hook.destroyed()
})

test("a name committed in a field the server rendered empty stays shown", () => {
  // A <textarea> rendered empty has no text node, so a patch sets its value
  // but never its defaultValue: the server's value is read from data-value.
  const {el, input} = field({event: "profile_change", op: "name", field: "name", prefix: "ixway/", value: ""}, "")
  const pushed = []
  const hook = {
    ...FlowField,
    el,
    pushEvent: (name, value, reply) => {
      pushed.push([name, value])
      el.dataset.value = "test"
      reply()
    },
  }
  hook.mounted()
  document.activeElement = input
  input.value = "test"
  input.listeners.keydown(key("Enter"))
  assert.deepEqual(pushed, [["profile_change", {profile: {name_prefix: "ixway/", name_suffix: "test"}}]])
  assert.equal(input.attrs.value, "", "the textarea's default value was never updated")
  assert.equal(input.value, "test")
  hook.destroyed()
})

test("the server's value is its data-value, else the input's default", () => {
  assert.equal(originalOf({value: "ui"}, {defaultValue: ""}), "ui")
  assert.equal(originalOf({}, {defaultValue: "docs"}), "docs")
  assert.equal(originalOf({}, {}), "")
})

test("Enter that picks an input method's candidate is not a commit", () => {
  assert.equal(composing({isComposing: true, keyCode: 13}), true)
  assert.equal(composing({isComposing: false, keyCode: 229}), true, "Safari's Enter after compositionend")
  assert.equal(composing({isComposing: false, keyCode: 13}), false)

  const {el, input} = field({op: "define", task: "0", field: "definition"}, "")
  const pushed = []
  const hook = {...FlowField, el, pushEvent: (...args) => pushed.push(args)}
  hook.mounted()
  document.activeElement = input
  input.value = "漢字"
  const enter = {...key("Enter"), isComposing: true}
  input.listeners.keydown(enter)
  assert.equal(enter.prevented, false)
  assert.equal(pushed.length, 0)
  hook.destroyed()
})

test("a second Enter or Add while an Add is on its way sends nothing", () => {
  const {el, input, own} = field({op: "add", field: "name"}, "")
  const pushed = []
  let reply
  const hook = {...FlowField, el, pushEvent: (name, value, done) => { pushed.push([name, value]); reply = done }}
  hook.mounted()
  document.activeElement = input
  input.value = "review"
  input.listeners.keydown(key("Enter"))
  input.listeners.keydown(key("Enter"))
  own.click({target: {closest: selector => (selector === "[data-commit]" ? {} : null)}})
  assert.equal(pushed.length, 1)
  reply()
  input.value = "docs"
  input.listeners.keydown(key("Enter"))
  assert.equal(pushed.length, 2, "once answered, the next is sent")
  hook.destroyed()
})

test("a textarea grows to its text only where CSS field-sizing is missing", () => {
  const area = () => ({tagName: "TEXTAREA", scrollHeight: 54, style: {}})
  const sized = area()
  fit(sized, {supports: () => true})
  assert.equal(sized.style.height, undefined)
  const grown = area()
  fit(grown, {supports: () => false})
  assert.equal(grown.style.height, "54px")
  const input = {tagName: "INPUT", scrollHeight: 54, style: {}}
  fit(input, {supports: () => false})
  assert.equal(input.style.height, undefined)
})
