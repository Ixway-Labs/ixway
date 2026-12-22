// A <.viz> toggles between its chart and its table with JS commands, so the
// server is never asked. This hook only remembers the choice per viewer per
// viz id, and puts it back on mount and after a patch. Storage can throw
// (private windows, blocked site data); then the server's default stands.
//
// A viz with a tokens slot also has a Cost | Tokens switch. That choice is one
// value for the viewer, not one per chart: a deployment without prices picks
// Tokens once and every such chart follows.

const VIEWS = ["chart", "table"]

export const storageKey = (id) => `ixway:viz:${id}`

export function readChoice(storage, id) {
  try {
    const view = storage?.getItem(storageKey(id))
    return VIEWS.includes(view) ? view : null
  } catch (_) {
    return null
  }
}

export function writeChoice(storage, id, view) {
  if (!VIEWS.includes(view)) return false
  try {
    storage.setItem(storageKey(id), view)
    return true
  } catch (_) {
    return false
  }
}

const MEASURES = ["cost", "tokens"]

export const measureKey = "ixway:measure"

export function readMeasure(storage) {
  try {
    const measure = storage?.getItem(measureKey)
    return MEASURES.includes(measure) ? measure : null
  } catch (_) {
    return null
  }
}

export function writeMeasure(storage, measure) {
  if (!MEASURES.includes(measure)) return false
  try {
    storage.setItem(measureKey, measure)
    return true
  } catch (_) {
    return false
  }
}

export function applyMeasure(root, measure) {
  if (!MEASURES.includes(measure) || !root.hasAttribute("data-measure")) return
  root.setAttribute("data-measure", measure)
  for (const button of root.querySelectorAll("[data-measure-set]")) {
    button.setAttribute("aria-pressed", String(button.getAttribute("data-measure-set") === measure))
  }
}

export function applyView(root, view) {
  if (!VIEWS.includes(view)) return
  root.setAttribute("data-view", view)
  const controls = root.ownerDocument?.getElementById(root.id + "-switch") || root
  for (const button of controls.querySelectorAll("[data-view-set]")) {
    button.setAttribute("aria-pressed", String(button.getAttribute("data-view-set") === view))
  }
}

function storage() {
  try {
    return window.localStorage
  } catch (_) {
    return null
  }
}

export default {
  mounted() {
    this.restore()
    this.onView = event => writeChoice(storage(), this.el.dataset.vizId, event.detail.view)
    this.el.addEventListener("ixway:viz-view", this.onView)
    this.onClick = (event) => {
      const measure = event.target.closest?.("[data-measure-set]")?.getAttribute("data-measure-set")
      if (measure) this.shareMeasure(measure)
    }
    this.el.addEventListener("click", this.onClick)
  },
  updated() {
    this.restore()
  },
  destroyed() {
    this.el.removeEventListener("ixway:viz-view", this.onView)
    this.el.removeEventListener("click", this.onClick)
  },
  restore() {
    const view = readChoice(storage(), this.el.dataset.vizId)
    if (view) applyView(this.el, view)
    const measure = readMeasure(storage())
    if (measure) applyMeasure(this.el, measure)
  },
  // Remember the pick, and move every other viz on the page with it.
  shareMeasure(measure) {
    if (!writeMeasure(storage(), measure)) return
    for (const other of document.querySelectorAll("[data-viz-id][data-measure]")) {
      applyMeasure(other, measure)
    }
  },
}
