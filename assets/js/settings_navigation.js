// Deep links must reveal closed advanced controls before scrolling to them.
// No settings are saved here, and a row's unsaved state is the server's: it
// renders `data-dirty` on a row its draft holds (IxwayWeb.Configure.Review).
//
// The control a link landed on is marked `data-sought` for a moment, so the
// eye finds it (a readiness checklist's fix links here). The mark is a static
// outline that CSS fades only where motion is allowed.
const SOUGHT_MS = 2400

export default {
  mounted() {
    this.reveal = () => {
      let id
      try { id = decodeURIComponent(window.location.hash.slice(1)) } catch { return }
      const target = id && document.getElementById(id)
      if (!target || target.closest?.("[data-settings-panel][hidden]")) {
        const destination = JSON.parse(this.el.dataset.settingsLocations || "{}")[id]
        if (destination && new URL(destination, window.location.href).href !== window.location.href) {
          window.location.replace(destination)
        }
        return
      }
      if (!this.el.contains(target)) return
      for (let parent = target; parent && parent !== this.el; parent = parent.parentElement) {
        if (parent.tagName === "DETAILS") parent.open = true
      }
      requestAnimationFrame(() => {
        target.scrollIntoView({block: "center"})
        target.setAttribute?.("data-sought", "")
        clearTimeout(this.unmark)
        this.unmark = setTimeout(() => target.removeAttribute?.("data-sought"), SOUGHT_MS)
        target.querySelector("input:not([type=hidden]):not(:disabled), select:not(:disabled), textarea:not(:disabled), button:not(:disabled)")?.focus({preventScroll: true})
      })
    }
    // Both Optimization panels are mounted. Show the destination when LiveView
    // starts its patch; the normal route still owns history and authorization.
    this.previewPanel = ({detail}) => {
      if (detail.kind !== "patch") return
      const links = this.el.querySelectorAll("#settings-sections a[data-phx-link=patch][aria-controls]")
      const next = Array.from(links).find(link => link.href === detail.to)
      if (!next) return
      for (const link of links) {
        const panel = document.getElementById(link.getAttribute("aria-controls"))
        if (!panel) continue
        panel.hidden = link !== next
        if (link === next) link.setAttribute("aria-current", "page")
        else link.removeAttribute("aria-current")
      }
    }
    window.addEventListener("phx:page-loading-start", this.previewPanel)
    window.addEventListener("hashchange", this.reveal)
    window.addEventListener("phx:page-loading-stop", this.reveal)
    this.reveal()
  },
  destroyed() {
    clearTimeout(this.unmark)
    window.removeEventListener("phx:page-loading-start", this.previewPanel)
    window.removeEventListener("hashchange", this.reveal)
    window.removeEventListener("phx:page-loading-stop", this.reveal)
  },
}
