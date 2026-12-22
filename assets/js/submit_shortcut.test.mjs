import assert from "node:assert/strict"
import {test} from "node:test"
import SubmitShortcut, {isSubmitShortcut} from "./submit_shortcut.js"

const key = (overrides = {}) => ({key: "Enter", metaKey: false, ctrlKey: false, shiftKey: false, altKey: false, isComposing: false, ...overrides})

test("Cmd+Enter and Ctrl+Enter send; a plain Enter is a new line", () => {
  assert.equal(isSubmitShortcut(key({metaKey: true})), true)
  assert.equal(isSubmitShortcut(key({ctrlKey: true})), true)
  assert.equal(isSubmitShortcut(key()), false)
  assert.equal(isSubmitShortcut(key({shiftKey: true})), false)
})

test("other keys, extra modifiers and a composing input method do not send", () => {
  assert.equal(isSubmitShortcut(key({key: "a", metaKey: true})), false)
  assert.equal(isSubmitShortcut(key({metaKey: true, shiftKey: true})), false)
  assert.equal(isSubmitShortcut(key({metaKey: true, altKey: true})), false)
  assert.equal(isSubmitShortcut(key({metaKey: true, isComposing: true})), false)
  assert.equal(isSubmitShortcut(key({metaKey: true, keyCode: 229})), false)
  assert.equal(isSubmitShortcut(null), false)
})

function mount({disabled = false, form = true} = {}) {
  let listener = null
  let submitted = 0
  const el = {
    disabled,
    form: form ? {requestSubmit: () => submitted++} : null,
    addEventListener: (type, fn) => {
      if (type === "keydown") listener = fn
    },
  }
  const hook = Object.create(SubmitShortcut)
  hook.el = el
  hook.mounted()
  const press = overrides => {
    let prevented = false
    listener({...key(overrides), preventDefault: () => (prevented = true)})
    return prevented
  }
  return {press, submitted: () => submitted}
}

test("the hook submits the textarea's form on the shortcut, and only then", () => {
  const box = mount()
  assert.equal(box.press({}), false)
  assert.equal(box.submitted(), 0)
  assert.equal(box.press({metaKey: true}), true)
  assert.equal(box.submitted(), 1)
})

test("a disabled textarea, or one outside a form, does not submit", () => {
  const disabled = mount({disabled: true})
  assert.equal(disabled.press({metaKey: true}), false)
  assert.equal(disabled.submitted(), 0)

  const loose = mount({form: false})
  assert.equal(loose.press({ctrlKey: true}), false)
})
