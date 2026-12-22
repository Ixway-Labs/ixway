// A <details> element's open state belongs to the reader, not the template.
//
// The browser sets `open` when someone clicks a <summary>; the template that
// rendered the element never wrote it. So any LiveView patch reaching the
// element — a keystroke in a phx-change form, a ticked checkbox, a clock that
// re-renders every second — morphed `open` back to what the template said and
// shut whatever the reader had just opened. That was fixed one disclosure at a
// time, three different ways (`JS.ignore_attributes`, a `.KeepOpen` hook, and
// not using <details> at all), and every new disclosure shipped with the bug.
// These two DOM callbacks fix it for all of them.
//
// The rule: a patch never closes a disclosure the reader has open, and never
// reopens one the reader closed. The template's `open` is still honoured, as a
// request to open, when it changes — `open={@form.errors != []}` opens a form
// whose save was refused — and `data-open-key` lets the template ask again for
// a disclosure it already renders open (the reconnect instructions, when a
// second account asks for them). A template cannot close a disclosure the
// reader has open. That is what makes `open={field != ""}` safe: emptying the
// field no longer shuts the panel the reader is typing in.
//
// What the template last said is kept on the element as `data-rendered-open`,
// because LiveView sometimes patches a copy rather than the element: while a
// form's change event is in flight, the form is locked, patches go to a clone
// of it, and the clone is morphed back over the live form on the reply. A
// `to` element that already carries the attribute is that clone coming back,
// and its attribute is the newest thing the template said.

const RENDERED = "data-rendered-open"
const MEMORY_KEY = "data-disclosure-key"
const memory = new Map()

function rememberOpen(el, doc = el.ownerDocument) {
  const key = el.getAttribute(MEMORY_KEY)
  if (!key) return
  const group = el.getAttribute("data-disclosure-group")
  if (group) {
    const open = Array.from(doc?.querySelectorAll(`details[${MEMORY_KEY}]`) || [])
      .find(item => item.getAttribute("data-disclosure-group") === group && item.open)
    const value = open?.getAttribute(MEMORY_KEY) || (el.open ? key : "")
    memory.set(`group:${group}`, value)
    try { globalThis.sessionStorage?.setItem(`ixway:disclosure-group:${group}`, value) } catch (_) {}
    return
  }
  memory.set(key, el.open)
  try { globalThis.sessionStorage?.setItem(`ixway:disclosure:${key}`, el.open ? "open" : "closed") } catch (_) {}
}

function savedOpen(el) {
  const key = el.getAttribute(MEMORY_KEY)
  if (!key) return undefined
  const group = el.getAttribute("data-disclosure-group")
  if (group) {
    let saved = memory.get(`group:${group}`)
    try { saved = globalThis.sessionStorage?.getItem(`ixway:disclosure-group:${group}`) ?? saved } catch (_) {}
    return saved === undefined ? undefined : saved === key
  }
  try {
    const saved = globalThis.sessionStorage?.getItem(`ixway:disclosure:${key}`)
    if (saved === "open" || saved === "closed") return saved === "open"
  } catch (_) {}
  return memory.get(key)
}

// Opt-in reader preferences survive a new LiveView root or a full navigation.
// Other disclosures keep their existing template/open-key semantics.
export function installDisclosures(doc = document) {
  const details = doc.querySelectorAll(`details[${MEMORY_KEY}]`)
  // Entering a space selects its section. Within that space, later patches
  // respect the reader's choice to collapse it or explore another section.
  let routeKey
  function selectRoute() {
    const section = Array.from(doc.querySelectorAll('details[' + MEMORY_KEY + ']'))
      .find(el => el.hasAttribute("data-route-disclosure"))
    const key = section?.getAttribute(MEMORY_KEY)
    if (key && key !== routeKey) {
      section.open = true
      rememberOpen(section, doc)
    }
    routeKey = key
  }
  selectRoute()
  details.forEach(el => rememberDisclosure(el, doc))
  doc.defaultView?.addEventListener("phx:page-loading-stop", selectRoute)
  doc.addEventListener("submit", event => {
    const form = event.target
    if (form.id !== "sidebar-mode-form" || event.submitter?.value !== "all") return
    const group = form.dataset.disclosureGroup
    const space = form.dataset.currentSpace
    if (!group || !space) return
    const selected = `${group}:${space}`
    memory.set(`group:${group}`, selected)
    try { globalThis.sessionStorage?.setItem(`ixway:disclosure-group:${group}`, selected) } catch (_) {}
  })
  doc.addEventListener("click", event => {
    if (event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return
    const id = event.target.closest?.("a[data-open-disclosure]")?.dataset.openDisclosure
    const details = id && doc.getElementById(id)
    if (details?.tagName === "DETAILS") {
      details.open = true
      rememberOpen(details, doc)
    }
  }, true)
  doc.addEventListener("toggle", event => {
    const el = event.target
    if (el.tagName !== "DETAILS") return
    const key = el.getAttribute(MEMORY_KEY)
    if (!key) return
    rememberOpen(el, doc)
  }, true)
}

// What a server-rendered element says: closed, or open under a key.
const rendered = el =>
  el.hasAttribute("open") ? `open:${el.getAttribute("data-open-key") ?? ""}` : "closed"

export function keepDisclosure(from, to) {
  if (from.tagName !== "DETAILS" || to.tagName !== "DETAILS") return
  const now = to.getAttribute(RENDERED) ?? rendered(to)
  const asked = now !== "closed" && now !== from.getAttribute(RENDERED)
  to.open = savedOpen(from) ?? (asked || from.open)
  to.setAttribute(RENDERED, now)
}

// A disclosure a patch inserts, so its first update knows what it was
// rendered with. One rendered with the page has no record until the join
// patch, which finds it as the template left it.
export function rememberDisclosure(el, doc = el.ownerDocument) {
  if (el.tagName === "DETAILS" && !el.hasAttribute(RENDERED)) {
    el.setAttribute(RENDERED, rendered(el))
    const saved = savedOpen(el)
    if (saved !== undefined) el.open = saved
    else if (el.open) rememberOpen(el, doc)
  }
}
