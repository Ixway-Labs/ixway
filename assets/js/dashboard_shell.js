// Live navigation gives the incoming page a new main element. Seed its
// first patch with the outgoing shell's keyed landmarks so Phoenix can
// reconcile their links and ARIA against the new, authorized render.
const landmarks = "[data-dashboard-landmark]"
const pageOwned = [
  "form", "template", "[phx-hook]", "[data-phx-hook]", "[phx-mounted]", "[phx-remove]",
  "[phx-update]:not(#theme-toggle)", "[data-phx-session]", "[data-phx-component]",
  "[data-phx-ref-src]", "[data-shell-remount]"
].join(",")

export function dashboardShell() {
  let main

  return {
    onPatchStart(root) {
      if (!root.hasAttribute("data-phx-main") || main === root) return
      const outgoing = main
      main = root
      if (!outgoing || outgoing.isConnected || outgoing.id !== root.id || root.querySelector(landmarks)) return

      for (const landmark of outgoing.querySelectorAll(landmarks)) {
        // Hooks and components mount with the destination's owner. The theme
        // toggle holds only the browser preference. Ordinary links and the
        // disclosure groups can be reconciled in place.
        // Keep the plain header trigger. Its new component owns the panel,
        // review timers and event handling after the destination mounts.
        const bell = landmark.querySelector("#notifications-bell > #product-news-open")
        if (bell) bell.parentElement.replaceWith(bell)
        landmark.querySelectorAll(pageOwned).forEach(node => node.remove())
        landmark.querySelectorAll("details.dropdown[open]").forEach(menu => menu.open = false)
        root.appendChild(landmark)
      }
    }
  }
}

// A tab remembers the last space visited by this account. The server still
// resolves the space against the current reader's permitted navigation.
export function lastSpace() {
  const nav = document.getElementById("nav-sidebar")
  if (!nav) return null
  const key = "ixway:last-space:" + nav.dataset.account
  const current = nav.dataset.pageSpace
  try {
    if (current) sessionStorage.setItem(key, current)
    return current || sessionStorage.getItem(key)
  } catch {
    return current || null
  }
}

// A custom element also runs on controller pages and during socket disconnects.
export function installToasts(window) {
  class TimedToast extends window.HTMLElement {
    static observedAttributes = ["hidden", "data-toast-message"]

    connectedCallback() {
      this.mounted = true
      this.addEventListener("click", this)
      this.addEventListener("ixway:toast-close", this)
      this.present()
    }

    disconnectedCallback() {
      this.mounted = false
      this.removeEventListener("click", this)
      this.removeEventListener("ixway:toast-close", this)
      this.reset()
    }

    attributeChangedCallback(name, previous, value) {
      if (!this.mounted || previous === value) return
      if (name === "data-toast-message" && this.expired && this.hidden) {
        this.hidden = false
      } else {
        this.present()
      }
    }

    handleEvent(event) {
      if (event.type === "ixway:toast-close") return this.dismiss()
      if (this.committing) return
      const button = event.target.closest("[data-toast-dismiss]")
      if (!button && !this.hasAttribute("phx-click")) return
      event.stopPropagation()
      this.dismiss(button || this)
    }

    reset() {
      window.clearTimeout(this.timer)
      this.motion?.cancel()
      this.motion = null
      this.closing = false
    }

    animateToast(leaving, visible = {opacity: 1, translate: "0 0"}) {
      if (window.matchMedia("(prefers-reduced-motion: reduce)").matches) return null
      const frames = [{opacity: 0, translate: "24px 0"}, visible]
      return this.animate(leaving ? frames.reverse() : frames, {
        duration: leaving ? 160 : 200,
        easing: leaving ? "ease-in" : "ease-out"
      })
    }

    present() {
      this.reset()
      if (this.hidden) return
      this.expired = false
      this.motion = this.animateToast(false)
      this.timer = window.setTimeout(() => {
        this.dismiss(this.querySelector("[data-toast-dismiss]"))
      }, this.motion ? 4500 - 160 : 4500)
    }

    dismiss(action) {
      if (this.hidden || this.closing) return
      // A quick dismissal can reverse an entrance while it is still moving.
      const style = this.motion?.playState === "running" && window.getComputedStyle(this)
      const visible = style ? {opacity: style.opacity, translate: style.translate} : undefined
      this.reset()
      this.closing = true
      const motion = this.motion = this.animateToast(true, visible)
      const finish = () => {
        if (!this.closing || this.motion !== motion) return
        this.expired = true
        this.hidden = true
        // Run the original LiveView action once the outgoing toast is hidden.
        this.committing = true
        try { action?.click() } finally { this.committing = false }
      }
      if (motion) motion.finished.then(finish, () => {})
      else finish()
    }
  }
  window.customElements.define("ix-toast", TimedToast)
}

// Keep bounded counts for this tab. Exception text, stacks, URLs and rejected
// values never enter this buffer, even when the browser provides them.
const errorBuckets = new Map()
function browserErrors(now, category) {
  const minute = Math.floor(now / 60000)
  for (const key of errorBuckets.keys()) {
    if (key <= minute - 15 || key > minute) errorBuckets.delete(key)
  }
  if (category) {
    const bucket = errorBuckets.get(minute) || {}
    bucket[category] = (bucket[category] || 0) + 1
    errorBuckets.set(minute, bucket)
  }
  const events = []
  for (const [time, bucket] of Array.from(errorBuckets).reverse()) {
    for (const [category, count] of Object.entries(bucket)) {
      events.push({minutes_ago: minute - time, category, count})
    }
  }
  return {window_minutes: 15, events}
}

if (typeof window !== "undefined") {
  window.addEventListener("error", event => {
    browserErrors(Date.now(), event.target === window ? "script" : "resource")
  }, true)
  window.addEventListener("unhandledrejection", () => browserErrors(Date.now(), "unhandled_rejection"))
}

// The server relays a report (see Ixway.Feedback), so this page never posts
// off-origin. An instance that does not send offers only the copy.
export const Feedback = {
  mounted() {
    const dialog = this.el.querySelector("dialog")
    const form = dialog.querySelector("form")
    const preview = form.querySelector("details")
    const code = preview.querySelector("code")
    const toast = this.el.querySelector("[role=status]")
    const toastText = toast.querySelector("[data-feedback-toast]")
    const error = form.querySelector("[role=alert]")
    const copyButton = form.querySelector("[data-feedback-copy]")
    const submitButton = form.querySelector("button[value=submit]")
    const cancelButton = form.querySelector("button[value=cancel]")
    const sends = this.el.dataset.sends === "true"
    let generation = 0
    let sending = false
    let bugContext
    const render = () => {
      const type = form.elements.type.value
      this.payload = {
        type, details: form.elements.details.value,
        context: {
          version: this.el.dataset.version,
          page: document.querySelector("#main-content")?.dataset.analyticsFeature || "dashboard",
          ...(type === "bug" ? bugContext : {})
        }
      }
      code.textContent = JSON.stringify(this.payload, null, 2)
    }
    const changeType = () => {
      const token = ++generation
      bugContext = undefined
      if (form.elements.type.value === "bug") {
        bugContext = {
          theme: document.documentElement.dataset.theme === "dark" ? "dark" : "light",
          layout: window.matchMedia("(min-width: 1024px)").matches ? "desktop" : "compact",
          browser_errors: browserErrors(Date.now())
        }
        if (this.el.dataset.diagnostics === "true") {
          this.pushEvent("feedback_diagnostics", {}, reply => {
            if (token !== generation || !dialog.open || !reply?.gateway_errors) return
            bugContext.gateway_errors = reply.gateway_errors
            render()
          })
        }
      }
      render()
    }
    const showError = message => {
      error.textContent = message
      error.hidden = !message
    }
    const setSending = value => {
      sending = value
      cancelButton.disabled = value
      if (submitButton) {
        submitButton.disabled = value
        submitButton.textContent = value ? "Sending…" : "Submit"
      }
    }
    const finish = message => {
      toastText.textContent = message
      dialog.close("done")
    }
    const copy = async () => {
      render()
      try {
        await navigator.clipboard.writeText(code.textContent)
        finish("Report copied. Paste it into an issue.")
      } catch {
        // Clipboard access can be refused, for example on a plain-HTTP origin.
        preview.open = true
        const range = document.createRange()
        range.selectNodeContents(code)
        const selection = window.getSelection()
        selection.removeAllRanges()
        selection.addRange(range)
        showError("Copy the selected report from the preview.")
      }
    }
    this.el.addEventListener("ixway:feedback-open", () => {
      toast.hidden = true
      form.reset()
      preview.open = false
      showError("")
      copyButton.hidden = sends
      dialog.returnValue = ""
      dialog.showModal()
      changeType()
    })
    form.elements.type.addEventListener("change", changeType)
    form.elements.details.addEventListener("input", render)
    form.addEventListener("submit", event => {
      const action = event.submitter?.value
      if (action === "cancel") return
      event.preventDefault()
      if (sending) return
      showError("")
      if (action === "copy") return copy()
      if (action !== "submit" || !sends) return
      render()
      setSending(true)
      this.pushEvent("feedback_submit", this.payload)
    })
    // The server answers the latest submission only; a closed dialog ignores it.
    this.handleEvent("feedback:result", reply => {
      if (!sending || !dialog.open) return
      setSending(false)
      if (reply.ok) return finish("Thanks. Your feedback was sent.")
      showError(reply.message)
      copyButton.hidden = false
    })
    dialog.addEventListener("cancel", event => {
      if (sending) event.preventDefault()
    })
    dialog.addEventListener("close", () => {
      generation++
      setSending(false)
      if (dialog.returnValue === "done") {
        toast.hidden = false
      }
      form.reset()
      code.textContent = ""
      this.payload = null
      bugContext = undefined
    })
  }
}
