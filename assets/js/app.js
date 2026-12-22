// If you want to use Phoenix channels, run `mix help phx.gen.channel`
// to get started and then uncomment the line below.
// import "./user_socket.js"

// You can include dependencies in two ways.
//
// The simplest option is to put them in assets/vendor and
// import them using relative paths:
//
//     import "../vendor/some-package.js"
//
// Alternatively, you can `npm install some-package --prefix assets` and import
// them using a path starting with the package name:
//
//     import "some-package"
//
// If you have dependencies that try to import CSS, esbuild will generate a separate `app.css` file.
// To load it, simply add a second `<link>` to your `root.html.heex` file.

// Include phoenix_html to handle method=PUT/DELETE in forms and buttons.
import "phoenix_html"
// Establish Phoenix Socket and LiveView configuration.
import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"
import {AuthenticationHook, RegistrationHook} from "webauthn_components/priv/static/webauthn_hooks.js"
import {hooks as colocatedHooks} from "phoenix-colocated/ixway"
import {dashboardShell, Feedback, lastSpace, installToasts} from "./dashboard_shell"
import FlameTip from "./flame_tip"
import ChartToggle from "./chart_toggle"
import ValuePulse from "./value_pulse"
import SessionReplay from "./session_replay"
import SettingsNavigation from "./settings_navigation"
import ReviewGuard from "./review_guard"
import SubmitShortcut from "./submit_shortcut"
import EditDialog, {editDialogState} from "./edit_dialog"
import CredentialReceipt from "./credential_receipt"
import FlowMark from "./flow_mark"
import FlowDrop from "./flow_drop"
import FlowPalette from "./flow_palette"
import FlowField from "./flow_field"
import FlowToggle from "./flow_toggle"
import {Hakushi} from "./canvas"
import {IxwayPicker} from "./picker"
import {Erabi} from "erabi"
import {Koyomi} from "./calendar"
import {Jumon} from "jumon"
import {Masu} from "masu"
import {Narabe} from "narabe"
import {Fude} from "fude"
import {Tayori as TayoriHook} from "tayori"

// Classify links against the browser origin, including the installation's port.
function notificationLinks(root) {
  for (const link of root.querySelectorAll(".tayori-entry-body a[href]")) {
    if (["https:", "http:"].includes(link.protocol) && link.origin !== location.origin) {
      link.target = "_blank"
      link.relList.add("noopener", "noreferrer")
    } else if (link.origin === location.origin) {
      link.removeAttribute("target")
    }
  }
}

const Tayori = {
  ...TayoriHook,
  mounted() {
    TayoriHook.mounted?.call(this)
    notificationLinks(this.el)
  },
  updated() {
    TayoriHook.updated?.call(this)
    notificationLinks(this.el)
  },
}
import syncBrowserSession, {BrowserActivity} from "./browser_session"
import {installFlowLayout, layoutParams} from "./flow_layout"
import {installDisclosures, keepDisclosure, rememberDisclosure} from "./disclosures"
import {keepPicker} from "./picker_state"
import {installTablePagination, keepTablePage} from "./table_pagination"
import {installRowLinks} from "./row_links"
import {installReturnLinks} from "./return_links"
import {installPopovers, keepFloat, keepPopover} from "./popovers"
import {installControls} from "./controls"
import {installPlatformUsage, privacyOptOut} from "./platform_usage"
import {keepLocalTime, localizeTimes, refreshLocalTimes} from "./local_time"
import topbar from "../vendor/topbar"

const csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content")
// `← Origin` links lead back to the address the reader left (return_links.js).
const returnLinks = installReturnLinks(window, document)

const liveSocket = new LiveSocket("/live", Socket, {
  longPollFallbackMs: 2500,
  params: () => {
    const path = document.getElementById("browser-session") ? location.pathname + location.search : ""
    return {
      _csrf_token: csrfToken,
      browser_path: path.length <= 4096 ? path : undefined,
      analytics_opt_out: privacyOptOut(navigator),
      compact_viewport: window.matchMedia("(max-width: 639px)").matches,
      last_space: lastSpace(),
      ...layoutParams(window)
    }
  },
  hooks: {...colocatedHooks, AuthenticationHook, RegistrationHook, BrowserActivity, Feedback, FlameTip, ChartToggle, ValuePulse, SettingsNavigation, ReviewGuard, SubmitShortcut, EditDialog, CredentialReceipt, SessionReplay, FlowMark, FlowDrop, FlowPalette, FlowField, FlowToggle, Hakushi, Erabi, IxwayPicker, Koyomi, Jumon, Masu, Narabe, Fude, Tayori},
  dom: editDialogState({
    ...dashboardShell(),
    onNodeAdded(node) {
      rememberDisclosure(node)
      localizeTimes(node)
      returnLinks.added(node)
    },
    onBeforeElUpdated(from, to) {
      keepPicker(from, to)
      keepTablePage(from, to)
      keepDisclosure(from, to)
      keepLocalTime(from, to)
      keepPopover(from, to)
      keepFloat(from, to)
      returnLinks.keep(to)
    },
  }),
})

localizeTimes(document)
installDisclosures()
window.addEventListener("phx:page-loading-stop", lastSpace)
installRowLinks()
installTablePagination()
installPopovers()
installControls()
document.addEventListener("visibilitychange", () => {
  if (!document.hidden) refreshLocalTimes(document)
})

// Show progress bar on live navigation and form submits
topbar.config({barColors: {0: "#c8f031"}, shadowColor: "rgba(0, 0, 0, .3)"})
window.addEventListener("phx:page-loading-start", _info => topbar.show(300))
window.addEventListener("phx:page-loading-stop", _info => topbar.hide())

// Query definitions can include private names and filters. A logout ends
// their browser lifetime even if the next login is the same account.
const clearExploreRecents = () => {
  returnLinks.forget()
  try {
    localStorage.removeItem("ixway.explore.recents")
    for (const key of Object.keys(sessionStorage)) {
      if (key.startsWith("ixway.explore.recents.v2:")) sessionStorage.removeItem(key)
    }
  } catch (_) {}
}
document.addEventListener("click", event => {
  const link = event.target.closest?.("a[href]")
  if (link && new URL(link.href, window.location.href).pathname === "/users/log-out") {
    clearExploreRecents()
  }
}, true)
document.addEventListener("submit", event => {
  if (new URL(event.target.action, window.location.href).pathname === "/users/log-out") {
    clearExploreRecents()
  }
}, true)
window.addEventListener("phx:access_revoked", () => {
  clearExploreRecents()
  // Clear displayed results while the server's access-change redirect loads.
  document.querySelectorAll("#main-content, #ask-drawer, [data-dashboard-landmark]").forEach(el => el.replaceChildren())
})

// A server-side scroll: the session timeline pages its ledger to a turn and
// then asks for the row, which exists only once the patch has rendered it.
window.addEventListener("phx:scroll_to", ({detail}) => {
  document.getElementById(detail.id)?.scrollIntoView({block: "center", behavior: "smooth"})
})

// The theme toggle's pressed state. The theme is the browser's own
// (localStorage, applied by theme.js before first paint), so the server can
// only guess which button is pressed; this corrects the guess on load, after
// every change (theme.js's listener was registered first, so the choice is
// already stored when this one runs), when another tab changes it, and after
// a live navigation renders the header again. The toggle is phx-update=ignore,
// so a patch does not undo it.
const syncThemeToggle = () => {
  const current = localStorage.getItem("phx:theme") || "system"
  document.querySelectorAll("[data-phx-theme]").forEach(button => {
    const pressed = String(button.dataset.phxTheme === current)
    if (button.getAttribute("aria-pressed") !== pressed) button.setAttribute("aria-pressed", pressed)
  })
}
window.addEventListener("phx:set-theme", syncThemeToggle)
window.addEventListener("storage", e => e.key === "phx:theme" && syncThemeToggle())
window.addEventListener("phx:page-loading-stop", syncThemeToggle)
syncThemeToggle()
installPlatformUsage({window, document, navigator, fetch: window.fetch.bind(window)})

// Closes a <details> menu (Layouts' user menu) on a click elsewhere or Escape.
// A plain event rather than JS.remove_attribute, because LiveView re-applies a
// JS command's attribute changes on every later patch: the menu would shut
// itself the next time it was opened on a page that updates live.
window.addEventListener("ixway:close-menu", e => e.target.removeAttribute("open"))

// Where a person moved the routing flow's nodes, kept in this browser.
installFlowLayout(window)

installToasts(window)

// connect if there are any LiveViews on the page
syncBrowserSession(
  liveSocket,
  document.querySelector("meta[name='ixway-session']")?.content,
  window,
  document.querySelector("meta[name='ixway-session-recovery']")?.content
)
liveSocket.connect()

// expose liveSocket on window for web console debug logs and latency simulation:
// >> liveSocket.enableDebug()
// >> liveSocket.enableLatencySim(1000)  // enabled for duration of browser session
// >> liveSocket.disableLatencySim()
window.liveSocket = liveSocket

// The lines below enable quality of life phoenix_live_reload
// development features:
//
//     1. stream server logs to the browser console
//     2. click on elements to jump to their definitions in your code editor
//
if (process.env.NODE_ENV === "development") {
  // Tidewave mounts its toolbar directly under body, outside the app landmarks.
  if (document.querySelector('meta[name="tidewave:config"]')) {
    const labelToolbar = () => {
      const toolbar = document.querySelector("[data-tidewave-toolbar-root]")
      if (!toolbar) return
      if (!toolbar.hasAttribute("role")) {
        toolbar.setAttribute("role", "region")
        toolbar.setAttribute("aria-label", "Tidewave developer tools")
      }
      observer.disconnect()
    }
    const observer = new MutationObserver(labelToolbar)
    observer.observe(document.body, {childList: true})
    labelToolbar()
  }

  window.addEventListener("phx:live_reload:attached", ({detail: reloader}) => {
    // Enable server log streaming to client.
    // Disable with reloader.disableServerLogs()
    reloader.enableServerLogs()

    // Open configured PLUG_EDITOR at file:line of the clicked element's HEEx component
    //
    //   * click with "c" key pressed to open at caller location
    //   * click with "d" key pressed to open at function component definition location
    let keyDown
    window.addEventListener("keydown", e => keyDown = e.key)
    window.addEventListener("keyup", _e => keyDown = null)
    window.addEventListener("click", e => {
      if(keyDown === "c"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtCaller(e.target)
      } else if(keyDown === "d"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtDef(e.target)
      }
    }, true)

    window.liveReloader = reloader
  })
}
