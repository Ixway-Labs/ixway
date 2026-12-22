// A text field inside a node of the routing flow's canvas
// (IxwayWeb.RoutingFlowComponents): a task's name or definition, or the name
// of a new task. It sends "profile_task" with the field's op only when the
// person is done typing — Enter, or leaving the field (Add task: Enter or
// its button) — never on each keystroke, so a re-render of the node while
// someone types never fights the caret, and every value the server sees
// was meant. Escape puts the saved value back. The server owns the name:
// it makes "UI work" into ui_work, or refuses it and says why beside the
// field. After the server answers, a field no longer focused shows the
// value the server rendered; the Add task field is emptied unless the name
// was refused (aria-invalid), so it can be corrected.
//
// A field that wraps (a definition, a new profile's name) is a <textarea>
// that grows with its text (CSS field-sizing, or its scroll height where a
// browser has no field-sizing); it holds one line all the same: Enter
// commits, and a line break pasted in is sent as a space. Enter that picks
// an input method's candidate is the input method's, not a commit. While
// an Add is on its way, another Enter or press of Add sends nothing.
//
// Keys typed here stay here: Hakushi's canvas has its own keyboard.

// A new profile's name on Start is the one field that is not a task's: it is
// sent as "profile_change" with the list's own name fields (its fixed prefix
// in data-prefix, then the rest typed).

// The event to send for the element's data.
export const eventOf = dataset => dataset.event || "profile_task"

// What to send for `value`, given the element's data (event, op, task, field,
// prefix) and the value the server last rendered, or null when there is
// nothing to send.
export function payload(dataset, value, original) {
  const typed = String(value ?? "").replace(/\s*[\r\n]+\s*/g, " ")
  const add = dataset.op === "add"
  if (add ? typed.trim() === "" : typed.trim() === String(original ?? "").trim()) return null
  if (eventOf(dataset) === "profile_change") return {profile: {name_prefix: dataset.prefix, name_suffix: typed}}
  const sent = {op: dataset.op, [dataset.field]: typed}
  if (dataset.task !== undefined) sent.task = dataset.task
  return sent
}

// The value the server last rendered for a field: its data-value when it
// carries one, else the input's default value.
export const originalOf = (dataset, input) => dataset.value ?? input.defaultValue ?? ""

// Whether a keydown belongs to an input method's composition (Safari sends
// the Enter that ends one as keyCode 229 after compositionend).
export const composing = event => event.isComposing === true || event.keyCode === 229

// Grows a <textarea> to its text where CSS field-sizing is not supported.
export function fit(input, css = globalThis.CSS) {
  if (input?.tagName !== "TEXTAREA" || css?.supports?.("field-sizing", "content")) return
  input.style.height = "auto"
  input.style.height = `${input.scrollHeight}px`
}

export default {
  mounted() {
    this.input = this.el.querySelector("input, textarea")
    this.add = this.el.dataset.op === "add"
    // The value the server last rendered: the field's data-value, which a
    // patch always updates. (A <textarea> rendered empty has no text node,
    // so a patch never updates its defaultValue: reading that put a name
    // just committed back to empty.)
    this.original = () => originalOf(this.el.dataset, this.input)
    this.settle = () => {
      if (this.add) {
        if (this.input.getAttribute("aria-invalid") !== "true") this.input.value = ""
      } else if (document.activeElement !== this.input) {
        this.input.value = this.original()
      }
    }
    this.commit = () => {
      if (this.pending) return
      const sent = payload(this.el.dataset, this.input.value, this.original())
      if (!sent) return
      this.pending = this.add
      this.pushEvent(eventOf(this.el.dataset), sent, () => {
        this.pending = false
        this.settle()
      })
    }
    this.onInput = () => fit(this.input)
    this.onKey = event => {
      event.stopPropagation()
      if (composing(event)) return
      if (event.key === "Enter") {
        event.preventDefault()
        if (this.add) this.commit()
        else this.input.blur()
      } else if (event.key === "Escape") {
        event.preventDefault()
        this.input.value = this.add ? "" : this.original()
        this.input.blur()
      }
    }
    this.onBlur = () => {
      if (!this.add) this.commit()
    }
    this.onClick = event => {
      if (event.target.closest?.("[data-commit]")) this.commit()
    }
    this.input.addEventListener("keydown", this.onKey)
    this.input.addEventListener("blur", this.onBlur)
    this.input.addEventListener("input", this.onInput)
    this.el.addEventListener("click", this.onClick)
    fit(this.input)
  },
  updated() {
    fit(this.input)
  },
  destroyed() {
    this.input.removeEventListener("input", this.onInput)
    this.input.removeEventListener("keydown", this.onKey)
    this.input.removeEventListener("blur", this.onBlur)
    this.el.removeEventListener("click", this.onClick)
  },
}
