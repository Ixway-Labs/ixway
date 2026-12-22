// Only this finite feature label crosses the wire. A pathname is used in
// memory to distinguish navigation from patches/reconnects; it is never sent
// or persisted. There is no external script, cookie, storage id or referrer.
export const privacyOptOut = (navigator) =>
  navigator?.doNotTrack === "1" || navigator?.globalPrivacyControl === true

export function installPlatformUsage({window, document, navigator, fetch}) {
  let previous = null
  let enabled = null
  const visit = () => {
    const main = document.querySelector("#main-content")
    const feature = main?.dataset.analyticsFeature
    if (!feature || !(enabled ?? (main.dataset.analyticsEnabled === "true")) || main.dataset.analyticsOptOut === "true" || privacyOptOut(navigator)) return
    const page = `${feature}:${window.location.pathname}`
    if (page === previous) return
    previous = page
    const token = document.querySelector("meta[name='csrf-token']")?.content
    if (!token) return
    fetch("/platform-usage/events", {
      method: "POST", credentials: "same-origin", referrerPolicy: "no-referrer",
      headers: {"content-type": "application/json", "x-csrf-token": token},
      body: JSON.stringify({feature}),
    }).catch(() => {})
  }
  window.addEventListener("phx:page-loading-stop", visit)
  window.addEventListener("phx:platform_usage_policy", ({detail}) => {
    enabled = detail.enabled === true
    if (!enabled) previous = null
    else visit()
  })
  visit()
}
