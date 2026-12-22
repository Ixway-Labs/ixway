// Cmd+Enter (Ctrl+Enter off a Mac) in a textarea submits its form, the way a
// chat box does; a plain Enter is still a new line. A key pressed while an
// input method is composing belongs to the composition (keyCode 229 is how
// older browsers say so), not to the form. requestSubmit runs the form's own
// submit event, so LiveView's phx-submit handles it as a click would.

export function isSubmitShortcut(event) {
  if (!event || event.key !== "Enter") return false
  if (event.isComposing || event.keyCode === 229) return false
  if (event.shiftKey || event.altKey) return false
  return event.metaKey === true || event.ctrlKey === true
}

const SubmitShortcut = {
  mounted() {
    this.el.addEventListener("keydown", event => {
      if (!isSubmitShortcut(event) || this.el.disabled || !this.el.form) return
      event.preventDefault()
      this.el.form.requestSubmit()
    })
  },
}

export default SubmitShortcut
