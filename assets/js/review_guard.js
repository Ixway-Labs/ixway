// The review bar's half in the browser (IxwayWeb.Configure.Review). A draft
// lives in the Configure LiveView process, so moving between Configure tabs
// (a LiveView patch) keeps it, but leaving the page does not: closing or
// reloading the tab, or following a link to another page, asks first.
// Verifying a lapsed sign-in leaves on purpose, carrying the draft with it,
// so it never asks.

// Whether following `link` would leave the Configure LiveView. A patch stays
// in it; a fragment on this page, a new tab or a download leaves nothing.
export function leaves(link, location) {
  if (!link || link.hasAttribute("download") || link.closest("[data-review-verify]")) return false
  if (link.target && link.target !== "_self") return false
  if (link.dataset?.phxLink === "patch") return false
  const href = link.getAttribute("href")
  if (!href || href.startsWith("#")) return false
  const to = new URL(href, location.href)
  if (to.origin !== location.origin) return true
  return to.pathname !== location.pathname || to.search !== location.search || !to.hash
}

export function prompt(count) {
  const noun = Number(count) === 1 ? "1 unsaved change" : `${count} unsaved changes`
  return `You have ${noun} on this page. Leave and discard them?`
}

export default {
  mounted() {
    this.leaving = false
    this.onBeforeUnload = event => {
      if (this.leaving) return
      event.preventDefault()
      event.returnValue = prompt(this.el.dataset.count)
      return event.returnValue
    }
    this.onClick = event => {
      if (event.defaultPrevented || event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey) return
      const link = event.target.closest?.("a[href]")
      if (!leaves(link, window.location)) return
      if (window.confirm(prompt(this.el.dataset.count))) {
        this.leaving = true
      } else {
        event.preventDefault()
        event.stopImmediatePropagation()
      }
    }
    this.onSubmit = event => {
      if (event.target.closest?.("[data-review-verify]")) this.leaving = true
    }
    this.onAccessRevoked = () => { this.leaving = true }
    window.addEventListener("phx:access_revoked", this.onAccessRevoked)
    window.addEventListener("beforeunload", this.onBeforeUnload)
    document.addEventListener("click", this.onClick, true)
    document.addEventListener("submit", this.onSubmit, true)
  },
  destroyed() {
    window.removeEventListener("phx:access_revoked", this.onAccessRevoked)
    window.removeEventListener("beforeunload", this.onBeforeUnload)
    document.removeEventListener("click", this.onClick, true)
    document.removeEventListener("submit", this.onSubmit, true)
  },
}
