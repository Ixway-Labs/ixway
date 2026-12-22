// The `← Origin` link returns to the place the reader left, not to a blank
// copy of the page.
//
// A drill carries only the origin's nav id (`via=`) and window, so the
// server can draw the link to the origin's *page* but not to where the reader
// was on it: their filters, sort and page. The browser knows that. Every
// live navigation records the address it is leaving, keyed by path, in this
// tab's sessionStorage; a link marked `data-return-to="/sessions"` then
// points at the last `/sessions…` address this tab showed. With nothing
// recorded — a fresh tab, a link opened elsewhere, storage blocked — the
// link keeps the server's href, which is today's behaviour.
//
// sessionStorage, not localStorage: a place is this tab's history, and the
// addresses can carry filter values, so they end with the tab and on logout.

export const PREFIX = "ixway.place:"

const storageOf = win => {
  try {
    return win.sessionStorage
  } catch (_) {
    return null
  }
}

export function rememberPlace(loc, storage) {
  if (!storage) return
  try {
    storage.setItem(PREFIX + loc.pathname, loc.pathname + loc.search)
  } catch (_) {}
}

// The recorded address for a path, only if it is still that path: a key
// written under another path never leads a link somewhere it does not name.
export function placeFor(path, storage) {
  if (!storage || !path) return null
  try {
    const place = storage.getItem(PREFIX + path)
    if (!place) return null
    const rest = place.slice(path.length)
    return place.startsWith(path) && (rest === "" || rest.startsWith("?")) ? place : null
  } catch (_) {
    return null
  }
}

export function applyReturnLink(el, storage) {
  if (el?.tagName !== "A") return
  const place = placeFor(el.getAttribute("data-return-to"), storage)
  if (place) el.setAttribute("href", place)
}

// A patch redraws the link with the server's href; keep the recorded one.
export function keepReturnLink(to, storage) {
  if (to?.tagName === "A" && to.hasAttribute?.("data-return-to")) applyReturnLink(to, storage)
}

export function forgetPlaces(storage) {
  if (!storage) return
  try {
    for (const key of Object.keys(storage)) {
      if (key.startsWith(PREFIX)) storage.removeItem(key)
    }
  } catch (_) {}
}

export function installReturnLinks(win = window, doc = document) {
  const storage = storageOf(win)
  const remember = () => rememberPlace(win.location, storage)
  const applyAll = () =>
    doc.querySelectorAll("a[data-return-to]").forEach(el => applyReturnLink(el, storage))

  // At loading-start the address is still the one being left; at stop it is
  // the one arrived at, so a patched sort or page is recorded too.
  win.addEventListener("phx:page-loading-start", remember)
  win.addEventListener("phx:page-loading-stop", () => {
    remember()
    applyAll()
  })

  remember()
  applyAll()

  return {
    keep: to => keepReturnLink(to, storage),
    added: node => keepReturnLink(node, storage),
    forget: () => forgetPlaces(storage),
  }
}
