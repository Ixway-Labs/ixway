// Native dialogs provide top-layer placement and keyboard focus containment.
// LiveView owns closing: failed saves and background patches keep the draft open.
export default {
  mounted() {
    this.pageOverflow = document.documentElement.style.overflow
    document.documentElement.style.overflow = "hidden"
    this.returnFocus = (this.el.dataset?.editorTrigger && document.getElementById(this.el.dataset.editorTrigger)) || document.activeElement
    this.returnFocusId = this.returnFocus?.id
    this.dirty = this.el.dataset?.editorStaged === "true"
    this.discard = this.el.querySelector("[data-editor-discard]")
    this.keepEditing = () => {
      this.discard.hidden = true
      const focus = this.lastField?.isConnected ? this.lastField : this.el.querySelector("h2")
      focus.focus({preventScroll: true})
    }
    // An unguarded dialog stages each change as it is made, so closing loses nothing.
    this.guarded = this.el.dataset?.editorUnguarded !== "true"
    this.onInput = event => {
      if (!this.guarded) return
      this.dirty = true
      this.lastField = event.target
    }
    this.onCancelClick = event => {
      if (event.target.closest("[data-editor-keep]")) {
        this.keepEditing()
        return
      }
      if (!event.target.closest("[data-editor-cancel]") || !this.dirty) return
      event.preventDefault()
      event.stopImmediatePropagation()
      this.discard.hidden = false
      this.discard.querySelector("[data-editor-keep]").focus({preventScroll: true})
    }
    this.onEscape = event => {
      event.preventDefault()
      if (!this.discard.hidden) this.keepEditing()
      else this.el.querySelector("[data-editor-cancel]").click()
    }
    this.el.addEventListener("input", this.onInput)
    this.el.addEventListener("change", this.onInput)
    this.el.addEventListener("click", this.onCancelClick, true)
    this.el.addEventListener("cancel", this.onEscape)
    this.el.showModal()
    this.el.querySelector("h2").focus({preventScroll: true})
  },
  updated() {
    // `open` alone does not mean top-layer modal: a DOM patch can close the
    // native dialog and restore the attribute as a nonmodal open dialog.
    // showModal() refuses that state, so close it before restoring modality.
    if (!this.el.matches(":modal")) {
      const focused = document.activeElement
      const scrollTop = this.el.scrollTop
      if (this.el.open) this.el.close()
      this.el.showModal()
      this.el.scrollTop = scrollTop
      if (focused?.isConnected && this.el.contains(focused)) {
        focused.focus({preventScroll: true})
      }
    }
    const error = this.el.querySelector("[data-editor-error]")
    if (error && error.textContent !== this.errorMessage) {
      error.scrollIntoView({block: "center"})
      error.focus({preventScroll: true})
    }
    this.errorMessage = error?.textContent
  },
  destroyed() {
    this.el.removeEventListener("input", this.onInput)
    this.el.removeEventListener("change", this.onInput)
    this.el.removeEventListener("click", this.onCancelClick, true)
    this.el.removeEventListener("cancel", this.onEscape)
    this.el.close()
    document.documentElement.style.overflow = this.pageOverflow
    const trigger = this.returnFocus?.isConnected ? this.returnFocus :
      document.getElementById(this.returnFocusId)
    trigger?.focus({preventScroll: true})
  },
}

// Keep the browser-owned modal state during LiveView patches. Removing `open`
// would close the top-layer dialog and reset focus on every form change.
export function editDialogState(dom) {
  return {
    ...dom,
    onBeforeElUpdated(from, to) {
      dom.onBeforeElUpdated?.(from, to)
      if (from.tagName === "DIALOG" && to.tagName === "DIALOG" &&
          from.getAttribute("phx-hook") === "EditDialog" && from.open) {
        to.setAttribute("open", "")
      }
    },
  }
}
