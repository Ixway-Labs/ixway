// Where a person moved the nodes of a routing profile's flow
// (IxwayWeb.Configure.RoutingFlowLayout): a viewing preference kept in this
// browser, never in the profile. The server pushes a profile's places after
// each move and after Reset layout ("routing-flow-layout", {profile, nodes}
// with nodes {id: [x, y]}, empty to forget them); they are sent back as a
// connect param when a LiveView mounts, so the canvas opens as it was left.
// Storage can be missing or refuse (a private window, blocked site data):
// then nothing is kept and the flow opens at its own layout.

export const KEY = "ixway.routing-flow-layout"
export const PARAM = "routing_flow_layout"
// The most profiles kept; the oldest written goes first.
export const MAX_PROFILES = 32

const storageOf = browser => {
  try {
    return browser.localStorage ?? null
  } catch (_) {
    return null
  }
}

const isPlain = value => value !== null && typeof value === "object" && !Array.isArray(value)

// Every profile's kept places, or {} when there are none or they cannot be read.
export function readLayouts(browser) {
  try {
    const stored = JSON.parse(storageOf(browser)?.getItem(KEY) ?? "{}")
    return isPlain(stored) ? stored : {}
  } catch (_) {
    return {}
  }
}

// Keeps (or, with no nodes, forgets) one profile's places: it becomes the
// newest, and the oldest beyond MAX_PROFILES are dropped.
export function writeLayout(browser, {profile, nodes} = {}) {
  if (typeof profile !== "string" || profile === "") return
  try {
    const storage = storageOf(browser)
    if (!storage) return
    const all = readLayouts(browser)
    delete all[profile]
    if (isPlain(nodes) && Object.keys(nodes).length > 0) all[profile] = nodes
    const profiles = Object.keys(all)
    for (const old of profiles.slice(0, Math.max(0, profiles.length - MAX_PROFILES))) delete all[old]
    if (Object.keys(all).length > 0) storage.setItem(KEY, JSON.stringify(all))
    else storage.removeItem(KEY)
  } catch (_) {}
}

// The connect params that carry the kept places, or none.
export function layoutParams(browser) {
  const layouts = readLayouts(browser)
  return Object.keys(layouts).length > 0 ? {[PARAM]: layouts} : {}
}

export function installFlowLayout(browser) {
  browser.addEventListener("phx:routing-flow-layout", event => writeLayout(browser, event.detail))
}
