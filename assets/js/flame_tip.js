import {conceal, reveal} from "./popovers.js"

// The hover/focus readout shared by the flame graph, the waterfall and the
// treemap.
//
// External rather than colocated because two components use it, and a
// colocated hook is namespaced to the module that defines it — `.FlameTip` in
// `Waterfall` would be a different hook that does not exist.
//
// It is deliberately dumb: named lines of text, supplied by whichever
// component drew the mark. An earlier version formatted token counts itself,
// which meant the timeline's bars had to describe their duration in the
// vocabulary of the token graph. The component knows what its own numbers mean.
//
// There is no `<svg:title>` under either caller. A title fires on the same
// hover about a second later and paints the browser's own tooltip over this
// one, and once rendered it cannot be styled or suppressed.
//
// Lines are read with `getAttribute`, NOT `dataset`. The first version wrote
// `data-tip-1`..`data-tip-4` and read `dataset.tip1`, which is *always*
// undefined: the dataset getter only uppercases a dash followed by an ASCII
// letter, so `data-tip-1` is reachable solely as `dataset["tip-1"]`. Every
// line came back empty, `fill/1` saw nothing to render, and the tooltip hid
// itself on both tabs. Naming the attribute and the lookup with one literal
// string removes the class of bug rather than this instance of it.
const LINES = [
  ["data-tip-headline", "text-sm font-semibold tabular-nums"],
  ["data-tip-sub", "text-xs text-base-content/60"],
  // What the turn or call was *for* — the insight label, present
  // only where the extraction worker labeled the piece being hovered.
  ["data-tip-insight", "mt-1 max-w-64 text-xs italic text-base-content/80"],
  ["data-tip-detail", "mt-1.5 border-t border-base-300 pt-1.5 text-xs"],
  ["data-tip-note", "text-xs tabular-nums text-base-content/70"],
  ["data-tip-extra", "text-xs text-base-content/50"],
]

// The readout is a `popover="manual"` element: it renders in the top layer,
// so the panel, table or scroller around the chart cannot clip it, and it is
// placed in viewport coordinates with `position: fixed`.
//
// Where the readout goes, in the viewport's coordinates. Below and right of
// the pointer by default, kept inside the viewport horizontally, and flipped
// above the pointer when below would run past the viewport's bottom.
export function tipPosition({x, y, hostW, hostH, tipW, tipH, below = 16, above = 8, margin = 8}) {
  const left = Math.max(margin, Math.min(x, hostW - tipW - margin))
  const down = y + below
  const up = y - above - tipH
  const top = down + tipH > hostH - margin && up >= margin ? up : down
  return {left, top}
}

// Line charts offer the nearest point throughout the plot, including the
// whitespace above and below a line. Resolve x first, then the nearest series.
export function nearestPoint(points, x, y) {
  return points.reduce((best, point) => {
    const dx = Math.abs(point.x - x)
    const dy = Math.abs(point.y - y)
    return !best || dx < best.dx - 0.5 || (Math.abs(dx - best.dx) <= 0.5 && dy < best.dy)
      ? {...point, dx, dy} : best
  }, null)?.mark ?? null
}

// The plot-wide hit surface remains a real anchor: browser modifier clicks,
// middle clicks and link context menus keep their native semantics. Copy only
// navigation attributes from the selected mark, never dispatch a fake click.
export function syncPlotLink(link, mark) {
  if (!link) return
  for (const name of ["href", "data-phx-link", "data-phx-link-state", "target", "rel", "download"]) {
    const value = mark?.getAttribute(name)
    if (value == null) link.removeAttribute(name)
    else link.setAttribute(name, value)
  }
  if (link.getAttribute("href")) link.setAttribute("aria-label", mark.getAttribute("aria-label") || "Nearest point")
  else link.removeAttribute("aria-label")
}

export default {
  // The readout element is looked up on every use, never kept. A patch can
  // replace it — the treemap's marks are keyed and the readout is not, so
  // re-cutting the map handed morphdom a fresh node — and a kept reference
  // then filled a detached element: hover showed nothing until a reload.
  tipEl() { return this.el.querySelector("[data-flame-tip]") },

  mounted() {
    if (!this.tipEl()) return

    this.geometry = new WeakMap()
    this.onPointer = (e) => {
      const direct = e.target.closest?.("[data-flame-frame]")
      const chart = !direct && e.target.closest?.("svg[data-chart-nearest]")
      let geometry = chart && this.geometry.get(chart)
      if (chart && !geometry) {
        const {left, top, right, bottom} = chart.querySelector("[data-chart-nearest-link]").getBoundingClientRect()
        geometry = {left, top, right, bottom,
          points: Array.from(chart.querySelectorAll(".ix-chart-point-hit"), (point) => {
            const pointRect = point.getBoundingClientRect()
            return {x: pointRect.left + pointRect.width / 2, y: pointRect.top + pointRect.height / 2,
              mark: point.closest("[data-flame-frame]")}
          })}
        this.geometry.set(chart, geometry)
      }
      const inside = geometry && e.clientX >= geometry.left && e.clientX <= geometry.right &&
        e.clientY >= geometry.top && e.clientY <= geometry.bottom
      const mark = direct || (inside && nearestPoint(geometry.points, e.clientX, e.clientY))
      if (chart) syncPlotLink(chart.querySelector("[data-chart-nearest-link]"), mark || null)
      if (mark) {
        this.fill(mark)
        this.follow(e)
      } else {
        this.hide()
      }
    }
    this.el.addEventListener("pointermove", this.onPointer)
    this.el.addEventListener("pointerover", this.onPointer)
    this.el.addEventListener("pointerdown", this.onPointer)
    this.el.addEventListener("contextmenu", this.onPointer)
    // Focusing an SVG anchor may scroll it into view between pointerdown and
    // activation. Scroll invalidates geometry and clears the stale href; restore
    // the selected real link before LiveView's delegated handler or the browser
    // sees the click. Capture also covers native middle-button activation.
    this.el.addEventListener("click", this.onPointer, {capture: true})
    this.el.addEventListener("auxclick", this.onPointer, {capture: true})
    this.el.addEventListener("pointerleave", () => { this.clearPlotLinks(); this.hide() })
    this.el.addEventListener("keydown", (e) => {
      if (e.key === "Escape") this.hide()
      if ((e.key === "Enter" || e.key === " ") && e.target.matches?.("[data-flame-zoom]")) {
        e.preventDefault()
        if (!e.repeat) e.target.dispatchEvent(new MouseEvent("click", {bubbles: true}))
      }
    })

    this.el.addEventListener("focusin", (e) => {
      const mark = e.target.closest?.("[data-flame-frame]")
      if (mark) {
        this.fill(mark)
        this.pin(mark)
      }
    })
    this.el.addEventListener("focusout", () => this.hide())

    // A scroll moves the marks under a still pointer, and no pointermove
    // follows, so the readout would go on describing the mark that was there.
    this.onScroll = () => { this.geometry = new WeakMap(); this.clearPlotLinks(); this.hide() }
    window.addEventListener("scroll", this.onScroll, {capture: true, passive: true})
    window.addEventListener("resize", this.onScroll)
  },

  // Re-rendering replaces the marks the tooltip was describing.
  updated() { this.geometry = new WeakMap(); this.clearPlotLinks(); this.hide() },
  destroyed() {
    if (this.onScroll) window.removeEventListener("scroll", this.onScroll, {capture: true})
    if (this.onScroll) window.removeEventListener("resize", this.onScroll)
    this.hide()
  },

  clearPlotLinks() {
    for (const link of this.el.querySelectorAll?.("[data-chart-nearest-link]") || []) syncPlotLink(link, null)
  },

  hide() {
    const tip = this.tipEl()
    if (tip) conceal(tip)
  },

  // Mark labels are content-derived — block types, agent kinds, model names.
  // They reach the DOM as text nodes, never as markup.
  fill(mark) {
    const lines = []
    for (const [attr, klass] of LINES) {
      const text = mark.getAttribute(attr)
      if (!text) continue
      const el = document.createElement("div")
      el.className = klass
      el.textContent = text
      lines.push(el)
    }
    const tip = this.tipEl()
    if (!tip) return
    tip.replaceChildren(...lines)
    if (lines.length === 0) conceal(tip)
    else reveal(tip)
  },

  place(x, y, gaps) {
    const tip = this.tipEl()
    if (!tip) return
    const {left, top} = tipPosition({
      x, y, hostW: window.innerWidth, hostH: window.innerHeight,
      tipW: tip.offsetWidth, tipH: tip.offsetHeight, ...gaps,
    })
    tip.style.left = `${left}px`
    tip.style.top = `${top}px`
  },

  follow(e) {
    this.place(e.clientX + 12, e.clientY)
  },

  // Under the focused mark, or over it when below would not fit.
  pin(mark) {
    const rect = mark.getBoundingClientRect()
    this.place(rect.left, rect.bottom, {below: 6, above: 6 + rect.height})
  },
}
