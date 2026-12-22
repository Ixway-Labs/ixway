// LiveViews retain the session from their original HTTP mount. A login in
// another tab changes the cookie, but cannot replace that mounted session.
// Share only an opaque reference; reloading makes the server authenticate the
// current cookie and recheck permissions rather than trusting browser state.
export default function syncBrowserSession(liveSocket, marker, browser = window, recoveryPath) {
  if (!marker && !recoveryPath) return
  const key = "ixway.browser-session"
  let reloading = false
  const refresh = () => {
    if (reloading) return
    reloading = true
    liveSocket.disconnect()
    if (recoveryPath) browser.location.assign(recoveryPath)
    else browser.location.reload()
  }

  try {
    const storage = browser.localStorage
    const previous = recoveryPath ? storage.getItem(key) : marker
    if (!recoveryPath) storage.setItem(key, marker)

    const refreshOnChange = latest => {
      if (typeof latest !== "string" || !latest || latest === previous) return
      if (recoveryPath && latest === "anonymous") return
      refresh()
    }

    browser.addEventListener("storage", event => {
      if (event.key === key) refreshOnChange(event.newValue)
    })
    browser.addEventListener("focus", () => {
      try { refreshOnChange(storage.getItem(key)) } catch (_) {}
    })
  } catch (_) {}
}


// The dashboard root owns this signal, including input inside its nested
// views. Keep the throttle across live navigation within the same document.
const activityEvents = ["pointerdown", "keydown", "wheel", "input", "click"]
const activityInterval = 60_000
let lastActivity = -Infinity

export function browserActivity(send, page = document, now = () => performance.now()) {
  const onInput = event => {
    if (!event.isTrusted || event.repeat || page.visibilityState !== "visible" || !page.hasFocus()) return
    const at = now()
    if (at - lastActivity < activityInterval) return
    if (send()) lastActivity = at
  }

  for (const event of activityEvents) page.addEventListener(event, onInput, {capture: true, passive: true})
  return () => {
    for (const event of activityEvents) page.removeEventListener(event, onInput, true)
  }
}

export const BrowserActivity = {
  mounted() {
    this.online = true
    this.stopActivity = browserActivity(() => {
      if (!this.online) return false
      this.pushEvent("browser_activity", {}).catch(() => {})
      return true
    })
  },
  disconnected() { this.online = false },
  reconnected() { this.online = true },
  destroyed() { this.stopActivity() },
}
