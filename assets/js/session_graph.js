// The replay's agent graph (`IxwayWeb.SessionReplay`): every agent of a
// session in its spawn tree, drawn so that zooming in reads it more closely.
//
// Scrolling (or a pinch) zooms around the pointer and a drag pans. What a node
// shows depends on how close the reader is:
//
// - **Far**: a glyph of fixed size on screen, however far out: the agent's
//   state ring inside a donut of the tools it has used, by kind and time, and
//   its name. The legend above the graph says what the colours mean.
// - **Mid**: a card beside the ring: the agent's title, its model, tool calls
//   and tokens so far, what its current turn is for, and its phase.
// - **Near**: the single-agent view in miniature (`session_anatomy.js`): the
//   ring with the agent's state and model in it and its context filling round
//   it; its tools on an arc, named, counted and timed, lit while they run,
//   with calls and results travelling to and from them; and beside it the
//   goal, the current turn, what is running and why, and its latest calls.
//
// Spawns draw their edge in as they happen; the edge carries the work while
// the child runs, and the spawning call's result travels back up it when the
// child reports. The tree grows as agents are spawned, and the view keeps
// fitting it until the reader zooms or pans. Clicking a node opens that agent
// in the single-agent view.

import {costAt, costLabel, duration, family, KINDS, segments, tokens} from "./session_anatomy.js"

const NS = "http://www.w3.org/2000/svg"
const sv = (parent, tag, attrs = {}) => { const n = document.createElementNS(NS, tag); for (const k in attrs) n.setAttribute(k, attrs[k]); parent.appendChild(n); return n }
const el = (tag, cls, text) => { const n = document.createElement(tag); if (cls) n.className = cls; if (text != null) n.textContent = text; return n }
const colourOf = kind => `var(--anatomy-${kind})`
const shortTool = t => (t || "").replace(/^mcp__[^_]+(?:_[^_]+)*?__/, "")

// World geometry. A node's near view is about 640 by 300, so that is the room
// every node gets; far out the glyph is drawn at a fixed screen size instead.
const COL_W = 720
const ROW_H = 340
const NEAR_TOOLS = 8
const ZOOM_MIN = 0.06, ZOOM_MAX = 2.4
// Where the detail changes, in screen pixels per world pixel.
export const LOD = {mid: 0.38, near: 0.8}
export const lodFor = k => (k < LOD.mid ? "far" : k < LOD.near ? "mid" : "near")

// The kinds of tool the donut and the legend name, in the order drawn.
export const TOOL_KINDS = ["look", "change", "run", "plan", "spawn", "web", "skill", "other"]

// Keep every agent drawable if an older server sends a broken parent edge.
// Breaking one edge per cycle keeps the other relationships intact.
export function agentParents(agents) {
  const parents = new Map(agents.map(a => [a.i, a.parent ?? null]))
  const checked = new Set()
  for (const {i} of agents) {
    const path = new Set()
    let current = i
    while (parents.has(current) && !checked.has(current)) {
      if (path.has(current)) {
        parents.set(current, null)
        break
      }
      path.add(current)
      current = parents.get(current)
    }
    for (const id of path) checked.add(id)
  }
  return parents
}

// Where every node goes: a tidy tree, left to right by spawn depth. A leaf
// takes the next row; a parent sits level with the middle of its children.
// `agents` may be any subset (the ones spawned so far); an agent whose parent
// is not in it is laid out as a root.
export function layoutTree(agents, {width, rowH, left = 150, colMin = 210, colMax = 300}) {
  const parents = agentParents(agents)
  const children = new Map()
  for (const a of [...agents].sort((x, y) => x.start - y.start)) {
    const parent = parents.get(a.i)
    const key = parents.has(parent) ? parent : null
    if (!children.has(key)) children.set(key, [])
    children.get(key).push(a)
  }
  const pos = new Map()
  let row = 0, maxDepth = 0
  const place = (a, depth) => {
    const kids = children.get(a.i) ?? []
    maxDepth = Math.max(maxDepth, depth)
    let y
    if (kids.length === 0) y = row++
    else {
      const ys = kids.map(k => place(k, depth + 1))
      y = (ys[0] + ys[ys.length - 1]) / 2
    }
    pos.set(a.i, {depth, row: y})
    return y
  }
  for (const r of children.get(null) ?? []) place(r, 0)
  const col = Math.max(colMin, Math.min(colMax, (width - left - 160) / Math.max(1, maxDepth)))
  for (const [id, p] of pos) pos.set(id, {x: left + p.depth * col, row: p.row, y: 50 + p.row * rowH})
  return {pos, rows: row, height: 50 + Math.max(1, row) * rowH}
}

// Text broken into at most `lines` lines of about `chars` characters, the last
// one ellipsised if anything was left over. SVG text does not wrap.
export function wrap(text, chars, lines) {
  const words = String(text || "").split(/\s+/).filter(Boolean)
  const out = []
  let line = ""
  let used = 0
  for (const w of words) {
    if (!line) line = w
    else if ((line + " " + w).length <= chars) line += " " + w
    else {
      out.push(line)
      line = w
      if (out.length === lines) { line = ""; break }
    }
    used++
  }
  if (line && out.length < lines) out.push(line)
  const clip = l => (l.length > chars ? l.slice(0, chars - 1) + "…" : l)
  const result = out.map(clip)
  if (used < words.length && result.length) {
    const last = result[result.length - 1]
    result[result.length - 1] = last.endsWith("…") ? last : (last.length > chars - 1 ? last.slice(0, chars - 1) : last) + "…"
  }
  return result
}

// Time spent in each kind of tool by `t`, as fractions of the whole, for the
// far view's donut. `calls` are an agent's calls in issue order.
export function toolMix(calls, t) {
  const ms = {}
  let total = 0
  for (const c of calls) {
    if (c.t0 > t) break
    const f = family(c.tool)
    if (f === "you") continue
    const d = Math.max(1, Math.min(t, c.t1) - c.t0)
    ms[f] = (ms[f] || 0) + d
    total += d
  }
  return TOOL_KINDS.filter(k => ms[k]).map(k => ({kind: k, share: ms[k] / total}))
}

// A text line that keeps its content, so a frame that changes nothing writes
// nothing.
const put = (node, value) => { if (node.textContent !== value) node.textContent = value }
const lines = (parent, x, y0, step, n, cls) => Array.from({length: n}, (_, i) => sv(parent, "text", {x, y: y0 + i * step, class: cls}))
const putLines = (nodes, text, chars) => { const w = wrap(text, chars, nodes.length); nodes.forEach((n, i) => put(n, w[i] || "")) }

export class Graph {
  constructor(svg, {open}) {
    this.svg = svg
    this.box = svg.closest("[data-replay-graph-box]")
    this.open = open
    this.reduce = window.matchMedia("(prefers-reduced-motion: reduce)").matches
    this.view = {k: 1, x: 0, y: 0}
    this.autoFit = true
    this.drawLegend()
    this.bindZoom()
    this.resize = new ResizeObserver(() => { if (this.m && this.autoFit) this.fit() })
    this.resize.observe(this.svg)
  }

  destroy() { this.resize.disconnect() }

  show(m) {
    this.m = m
    this.parts = m.agents.map(a => segments(a))
    this.prevT = null
    this.autoFit = true
    this.draw()
  }

  // -- the legend: one strip above the graph, the same at every zoom ------------

  drawLegend() {
    const box = this.box.querySelector("[data-graph-legend]")
    if (!box) return
    const swatch = (cls, colour, label) => {
      const item = el("span", "graph-legend-item")
      const mark = el("i", cls)
      if (colour) mark.style.setProperty("--c", colour)
      item.append(mark, label)
      return item
    }
    const group = (title, items) => {
      const g = el("span", "graph-legend-group")
      g.append(el("b", null, title), ...items)
      return g
    }
    box.replaceChildren(
      group("Ring", [
        swatch("graph-legend-ring", colourOf("reason"), "reasoning"),
        swatch("graph-legend-ring", colourOf("write"), "writing to you"),
        swatch("graph-legend-ring", colourOf("compose"), "calling tools"),
        swatch("graph-legend-ring", colourOf("wait"), "waiting on model"),
        swatch("graph-legend-ring", colourOf("you"), "waiting on you"),
        swatch("graph-legend-ring", colourOf("run"), "in a tool (its colour)"),
      ]),
      group("Donut and tools", [
        swatch("graph-legend-dot", colourOf("look"), "reading · searching"),
        swatch("graph-legend-dot", colourOf("change"), "editing"),
        swatch("graph-legend-dot", colourOf("run"), "commands"),
        swatch("graph-legend-dot", colourOf("plan"), "planning"),
        swatch("graph-legend-dot", colourOf("spawn"), "delegating"),
        swatch("graph-legend-dot", colourOf("web"), "web"),
        swatch("graph-legend-dot", colourOf("skill"), "skills"),
        swatch("graph-legend-dot", colourOf("other"), "other"),
      ]),
      group("Edges", [
        swatch("graph-legend-edge is-live", colourOf("compose"), "child working"),
        swatch("graph-legend-done", null, "done"),
      ]),
    )
  }

  // -- zoom and pan ---------------------------------------------------------------

  bindZoom() {
    const svg = this.svg
    svg.addEventListener("wheel", e => {
      if (!this.m) return
      e.preventDefault()
      const r = svg.getBoundingClientRect()
      this.zoomAt(e.clientX - r.left, e.clientY - r.top, Math.exp(-e.deltaY * (e.ctrlKey ? 0.01 : 0.0018)))
    }, {passive: false})
    let drag = null
    svg.addEventListener("pointerdown", e => {
      if (!this.m || e.button !== 0) return
      drag = {x: e.clientX, y: e.clientY, vx: this.view.x, vy: this.view.y, moved: false}
    })
    svg.addEventListener("pointermove", e => {
      if (!drag) return
      const dx = e.clientX - drag.x, dy = e.clientY - drag.y
      if (!drag.moved && Math.hypot(dx, dy) < 4) return
      if (!drag.moved) { drag.moved = true; svg.setPointerCapture(e.pointerId); svg.classList.add("is-panning") }
      this.autoFit = false
      this.view.x = drag.vx + dx
      this.view.y = drag.vy + dy
      this.apply()
    })
    const end = () => {
      if (drag?.moved) this.suppressClick = true
      drag = null
      svg.classList.remove("is-panning")
    }
    svg.addEventListener("pointerup", end)
    svg.addEventListener("pointercancel", end)
    svg.addEventListener("dblclick", e => {
      const r = svg.getBoundingClientRect()
      this.zoomAt(e.clientX - r.left, e.clientY - r.top, 2)
    })
    // The legend stays where it is at every zoom; only its button hides it, and
    // the browser remembers that.
    const legendBtn = this.box.querySelector("[data-graph-legend-toggle]")
    const setLegend = open => {
      this.box.dataset.legend = open ? "open" : "closed"
      legendBtn?.setAttribute("aria-pressed", String(open))
      try { localStorage.setItem("ixway.replay.legend", open ? "open" : "closed") } catch (_) {}
    }
    let stored = "open"
    try { stored = localStorage.getItem("ixway.replay.legend") || "open" } catch (_) {}
    setLegend(stored !== "closed")
    legendBtn?.addEventListener("click", () => setLegend(this.box.dataset.legend !== "open"))
    for (const b of this.box.querySelectorAll("[data-graph-zoom]")) {
      b.addEventListener("click", () => {
        const kind = b.dataset.graphZoom
        if (kind === "fit") { this.autoFit = true; this.fit(); return }
        const r = svg.getBoundingClientRect()
        this.zoomAt(r.width / 2, r.height / 2, kind === "in" ? 1.6 : 1 / 1.6)
      })
    }
  }

  zoomAt(px, py, factor) {
    const {k, x, y} = this.view
    const next = Math.max(ZOOM_MIN, Math.min(ZOOM_MAX, k * factor))
    this.autoFit = false
    this.view = {k: next, x: px - ((px - x) * next) / k, y: py - ((py - y) * next) / k}
    this.apply()
  }

  // The visible tree whole, at no closer than the mid view: a single agent
  // fills the box with its card, a crowd shows its glyphs.
  fit() {
    if (!this.bounds || !this.world) return
    const r = this.svg.getBoundingClientRect()
    const w = r.width || 800, h = r.height || 500
    const b = this.bounds
    const k = Math.max(ZOOM_MIN, Math.min(LOD.near - 0.02, (w - 60) / Math.max(1, b.x1 - b.x0), (h - 60) / Math.max(1, b.y1 - b.y0)))
    this.view = {k, x: (w - (b.x1 - b.x0) * k) / 2 - b.x0 * k, y: (h - (b.y1 - b.y0) * k) / 2 - b.y0 * k}
    this.apply()
  }

  apply() {
    if (!this.world) return
    const {k, x, y} = this.view
    this.world.setAttribute("transform", `translate(${x.toFixed(1)},${y.toFixed(1)}) scale(${k.toFixed(4)})`)
    const lod = lodFor(k)
    if (this.box.dataset.lod !== lod) {
      this.box.dataset.lod = lod
      // Crossing a level shows its detail at once, playing or not.
      if (this.t != null) requestAnimationFrame(() => this.frame(this.t))
    }
    // Far out, a glyph keeps one size on screen: it is drawn at 1/k.
    if (lod === "far") {
      for (const {detail} of this.views) if (detail?.lod === "far") this.fitFar(detail)
    }
    this.routeEdges()
  }

  // A spawn edge leaves its parent where the parent's drawing ends, and
  // reaches the child where its drawing begins, at every zoom.
  routeEdges() {
    if (!this.views) return
    const lod = this.box.dataset.lod || "far"
    const k = this.view.k
    const right = v => (lod === "far" ? 22 / k : lod === "mid" ? 56 + 560 : 650)
    const left = v => (lod === "far" ? 22 / k : lod === "mid" ? 48 : 52)
    const key = `${lod}:${lod === "far" ? k.toFixed(3) : ""}:${this.shape}`
    if (key === this.edgeKey) return
    this.edgeKey = key
    for (const v of this.views) {
      if (!v.edge || !v.placed) continue
      const parent = this.views[v.a.parent]
      if (!parent?.placed) continue
      const ax = parent.p.x + right(parent), ay = parent.p.y, bx = v.p.x - left(v), by = v.p.y, mx = (ax + bx) / 2
      v.edge.setAttribute("d", `M${ax},${ay} C${mx},${ay} ${mx},${by} ${bx},${by}`)
      v.from = {x: ax, y: ay}
      v.to = {x: bx, y: by}
    }
  }

  // -- drawing --------------------------------------------------------------------

  draw() {
    const svg = this.svg, m = this.m
    svg.replaceChildren()
    const defs = sv(svg, "defs")
    const pat = sv(defs, "pattern", {id: "graph-hatch", width: 6, height: 6, patternUnits: "userSpaceOnUse", patternTransform: "rotate(45)"})
    sv(pat, "rect", {width: 3, height: 6, class: "anatomy-you-hatch"})
    this.world = sv(svg, "g")
    this.shape = null
    this.edgeKey = null
    this.youPlaced = false
    this.you = null
    const edges = sv(this.world, "g")
    const nodes = sv(this.world, "g")
    this.packets = sv(this.world, "g")

    const root = m.agents.find(a => a.parent == null)
    this.youG = null
    if (root) {
      this.youLine = sv(edges, "line", {class: "anatomy-you-edge"})
      this.youG = sv(nodes, "g", {class: "anatomy-you graph-moving"})
      this.youRing = sv(this.youG, "circle", {r: 30, fill: "url(#graph-hatch)"})
      sv(this.youG, "text", {y: 1, "text-anchor": "middle", class: "graph-you-label"}).textContent = "You"
    }

    this.views = m.agents.map(a => this.makeNode(a, edges, nodes))
    this.apply()
  }

  makeNode(a, edges, nodes) {
    const v = {a, p: {x: 0, y: 0}, placed: false}
    if (a.parent != null) v.edge = sv(edges, "path", {class: "graph-edge is-hidden"})
    const g = sv(nodes, "g", {class: "graph-node graph-moving is-hidden", tabindex: -1, role: "button"})
    g.addEventListener("click", () => {
      if (this.suppressClick) { this.suppressClick = false; return }
      this.open(a.i)
    })
    g.addEventListener("keydown", e => { if (e.key === "Enter" || e.key === " ") { e.preventDefault(); this.open(a.i) } })
    sv(g, "title").textContent = [a.label, a.type, a.goal].filter(Boolean).join("\n")
    v.g = g
    return v
  }

  // Keep the focusable node and its edge. Mount only the drawing for the
  // current zoom level and release it when the playhead hides the agent.
  showDetail(v, lod) {
    if (v.detail?.lod === lod) return v.detail
    v.detail?.group.remove()
    const group = sv(v.g, "g", {class: `lod-${lod}`})
    const detail = {a: v.a, lod, group, rings: [], spins: [], marks: []}
    if (lod === "far") {
      this.makeFar(detail, group)
      this.fitFar(detail)
    } else if (lod === "mid") this.makeMid(detail, group)
    else this.makeNear(detail, group)
    v.detail = detail
    return detail
  }

  makeFar(v, far) {
    sv(far, "circle", {r: 18, class: "graph-donut-track"})
    v.donut = TOOL_KINDS.map(kind => {
      const c = sv(far, "circle", {r: 18, class: "graph-donut", transform: "rotate(-90)"})
      c.style.stroke = colourOf(kind)
      return {kind, c}
    })
    this.ring(v, far, 11, 3)
    // The name sits to the right of the glyph, where a sibling's glyph never
    // is; how much of it fits depends on the zoom (`fitFarLabels`).
    v.farLabel = [sv(far, "text", {x: 28, y: -3, class: "graph-far-label"}), sv(far, "text", {x: 28, y: 12, class: "graph-far-label"})]
  }

  fitFar(v) {
    const {k} = this.view
    if (v.farK === k) return
    v.farK = k
    v.group.setAttribute("transform", `scale(${(1 / k).toFixed(4)})`)
    const chars = Math.max(8, Math.floor((COL_W * k - 60) / 6.6))
    if (v.farChars !== chars) {
      v.farChars = chars
      putLines(v.farLabel, v.a.label, chars)
    }
  }

  makeMid(v, mid) {
    const a = v.a
    this.ring(v, mid, 34, 5)
    sv(mid, "rect", {x: 56, y: -96, width: 560, height: 192, rx: 14, class: "graph-card-bg"})
    const title = sv(mid, "text", {x: 76, y: -60, class: "graph-mid-title"})
    title.textContent = a.label.length > 34 ? `${a.label.slice(0, 33)}…` : a.label
    v.midMeta = sv(mid, "text", {x: 76, y: -26, class: "graph-mid-meta"})
    v.midNow = lines(mid, 76, 12, 30, 2, "graph-mid-now")
    v.midPhase = sv(mid, "text", {x: 76, y: 78, class: "graph-mid-phase"})
  }

  // A state ring (and its reasoning spin and done mark) in `parent`.
  ring(v, parent, r, width) {
    const ring = sv(parent, "circle", {r, class: "anatomy-ring graph-ring"})
    ring.style.strokeWidth = width
    const spin = sv(parent, "circle", {r: r - width - 2, class: "anatomy-spin"})
    const mark = sv(parent, "text", {y: 1, "text-anchor": "middle", class: "graph-mark"})
    mark.style.fontSize = `${Math.round(r * 0.9)}px`
    v.rings.push(ring)
    v.spins.push(spin)
    v.marks.push(mark)
  }

  makeNear(v, near) {
    const a = v.a
    // The ring: state and model inside it, context filling round it.
    sv(near, "circle", {r: 44, class: "anatomy-ctx-track"})
    v.ctxArc = sv(near, "circle", {r: 44, class: "anatomy-ctx", transform: "rotate(-90)"})
    this.ring(v, near, 36, 4)
    v.marks[v.marks.length - 1].setAttribute("y", -22)
    v.nearState = sv(near, "text", {y: -1, "text-anchor": "middle", class: "graph-near-state"})
    v.nearModel = sv(near, "text", {y: 14, "text-anchor": "middle", class: "graph-near-model"})
    v.nearCtx = sv(near, "text", {y: 64, "text-anchor": "middle", class: "graph-near-sub"})

    // Its tools on an arc to the right, evenly spaced by height.
    const counts = {}
    for (const c of a.calls) if (family(c.tool) !== "you") counts[c.tool] = (counts[c.tool] || 0) + 1
    const tools = Object.entries(counts).sort((x, y) => y[1] - x[1]).slice(0, NEAR_TOOLS).map(([t]) => t)
    v.tools = {}
    const n = tools.length, span = Math.min(120, ((n - 1) * 30) / 2)
    tools.forEach((tool, i) => {
      const y = n === 1 ? 0 : -span + (2 * span * i) / (n - 1)
      const x = 60 + 110 * Math.cos(Math.asin(Math.max(-1, Math.min(1, y / 130))))
      const edge = sv(near, "line", {x1: 46, y1: y * 0.3, x2: x, y2: y, class: "anatomy-edge"})
      edge.style.setProperty("--tool", colourOf(family(tool)))
      const glow = sv(near, "circle", {cx: x, cy: y, r: 11, class: "anatomy-glow"})
      const dot = sv(near, "circle", {cx: x, cy: y, r: 5})
      for (const c of [glow, dot]) c.style.fill = colourOf(family(tool))
      const label = sv(near, "text", {x: x + 12, y: y - 1, class: "graph-near-tool"})
      label.textContent = shortTool(tool).slice(0, 16)
      const sub = sv(near, "text", {x: x + 12, y: y + 11, class: "graph-near-sub"})
      v.tools[tool] = {x, y, edge, glow, dot, sub}
    })

    // Beside it: what it is for, and what it is doing.
    const px = 330, w = 320
    sv(near, "rect", {x: px - 14, y: -142, width: w + 14, height: 290, rx: 10, class: "graph-card-bg"})
    const t = sv(near, "text", {x: px, y: -118, class: "graph-near-title"})
    t.textContent = a.label.length > 38 ? `${a.label.slice(0, 37)}…` : a.label
    v.nearMeta = sv(near, "text", {x: px, y: -102, class: "graph-near-meta"})
    sv(near, "text", {x: px, y: -80, class: "graph-near-label"}).textContent = a.goal_inferred ? "✦ GOAL, INFERRED" : "GOAL"
    wrap(a.goal || "not recorded", 52, 2).forEach((line, i) => { sv(near, "text", {x: px, y: -66 + i * 13, class: "graph-near-text"}).textContent = line })
    sv(near, "text", {x: px, y: -30, class: "graph-near-label"}).textContent = "NOW"
    v.nearNow = lines(near, px, -16, 13, 2, "graph-near-text")
    sv(near, "text", {x: px, y: 20, class: "graph-near-label"}).textContent = "RUNNING"
    v.nearRun = sv(near, "text", {x: px, y: 34, class: "graph-near-run"})
    v.nearWhy = lines(near, px, 47, 13, 2, "graph-near-why")
    sv(near, "text", {x: px, y: 84, class: "graph-near-label"}).textContent = "LATEST CALLS"
    v.nearRecent = Array.from({length: 4}, (_, i) => ({
      head: sv(near, "text", {x: px, y: 98 + i * 13, class: "graph-near-recent"}),
    }))
  }

  // Place the agents spawned by now. Only a change in that set moves anything;
  // a node placed for the first time appears where it belongs.
  relayout(visible) {
    const shape = [...visible].sort((x, y) => x - y).join(",")
    if (shape === this.shape) return
    this.shape = shape
    const list = this.m.agents.filter(a => visible.has(a.i))
    const {pos} = layoutTree(list, {width: 100000, rowH: ROW_H, left: 160, colMin: COL_W, colMax: COL_W})
    const firstPlacements = []
    const place = (g, x, y, fresh) => {
      if (fresh && !this.reduce) {
        g.classList.add("is-placing")
        firstPlacements.push(g)
      }
      g.style.transform = `translate(${x}px, ${y}px)`
    }
    let x0 = Infinity, y0 = Infinity, x1 = -Infinity, y1 = -Infinity
    for (const v of this.views) {
      const p = pos.get(v.a.i)
      if (!p) continue
      place(v.g, p.x, p.y, !v.placed)
      v.placed = true
      v.p = {x: p.x, y: p.y}
      x0 = Math.min(x0, p.x - 130); y0 = Math.min(y0, p.y - 150)
      x1 = Math.max(x1, p.x + 660); y1 = Math.max(y1, p.y + 150)
    }
    const root = this.views.find(v => v.a.parent == null && pos.get(v.a.i))
    if (root && this.youG) {
      this.you = {x: root.p.x - 110, y: root.p.y}
      place(this.youG, this.you.x, this.you.y, !this.youPlaced)
      this.youPlaced = true
      for (const [k, val] of Object.entries({x1: this.you.x + 30, y1: root.p.y, x2: root.p.x - 52, y2: root.p.y})) this.youLine.setAttribute(k, val)
    }
    this.bounds = {x0, y0, x1, y1}
    this.edgeKey = null
    this.routeEdges()
    if (this.autoFit) this.fit()
    // Commit every first position with transitions disabled before turning
    // transitions back on for the whole batch.
    if (firstPlacements.length) {
      void firstPlacements[0].getBoundingClientRect()
      for (const node of firstPlacements) node.classList.remove("is-placing")
    }
  }

  packet(from, to, colour, size = 3.5) {
    if (this.reduce) return
    const c = sv(this.packets, "circle", {cx: from.x, cy: from.y, r: size})
    c.style.fill = colour
    const t0 = performance.now(), dur = 560
    const step = now => {
      const k = Math.min(1, (now - t0) / dur), e = 1 - Math.pow(1 - k, 3)
      c.setAttribute("cx", from.x + (to.x - from.x) * e)
      c.setAttribute("cy", from.y + (to.y - from.y) * e)
      c.setAttribute("opacity", k < 0.85 ? 1 : (1 - k) / 0.15)
      k < 1 ? requestAnimationFrame(step) : c.remove()
    }
    requestAnimationFrame(step)
  }

  frame(t) {
    if (!this.m) return
    this.t = t
    const m = this.m
    const step = !this.reduce && this.prevT != null && t > this.prevT && t - this.prevT < 120000
    const spawned = new Set(m.agents.filter(a => t >= a.start).map(a => a.i))
    this.relayout(spawned)
    const lod = this.box.dataset.lod || "far"

    for (const v of this.views) {
      const a = v.a, {segs, youMsgs} = this.parts[a.i]
      const visible = spawned.has(a.i)
      const done = !a.live && a.end > 0 && t >= a.end
      v.g.classList.toggle("is-hidden", !visible)
      if (visible !== v.visible) v.g.setAttribute("tabindex", visible ? 0 : -1)
      v.visible = visible
      v.g.classList.toggle("is-done", done)
      if (v.edge) {
        const edgeVisible = visible && spawned.has(a.parent)
        v.edge.classList.toggle("is-hidden", !edgeVisible)
        if (!edgeVisible) v.edge.classList.remove("is-drawing")
        if (edgeVisible && !v.drawn && step) v.edge.classList.add("is-drawing")
        v.drawn = edgeVisible
      }
      if (!visible) {
        v.detail?.group.remove()
        v.detail = null
        continue
      }
      const detail = this.showDetail(v, lod)

      const active = segs.filter(s => s.s <= t && t < s.e)
      const model = active.find(s => s.lane === 1), running = active.filter(s => s.lane === 2), you = active.find(s => s.lane === 0)
      const state = model ? model.kind : running.length ? running[0].kind : you ? "you" : null
      const stroke = state ? colourOf(state) : "var(--color-base-300)"
      for (const r of detail.rings) { r.style.stroke = stroke; r.classList.toggle("is-quiet", !state || state === "you") }
      for (const s of detail.spins) s.classList.toggle("is-on", state === "reason")
      for (const mk of detail.marks) put(mk, done ? "✓" : "")
      if (v.edge) {
        v.edge.classList.toggle("is-live", !this.reduce && !!state && state !== "you")
        v.edge.style.setProperty("--tool", stroke)
      }
      if (a.parent == null && this.you) {
        const waiting = segs.some(x => x.lane === 0 && x.s <= t && t < x.e)
        this.youRing.classList.toggle("is-waiting", waiting)
        this.youLine.classList.toggle("is-waiting", waiting)
      }

      if (lod === "far") this.paintFar(detail, t)
      else if (lod === "mid") this.paintMid(detail, t, state, done)
      else this.paintNear(detail, t, state, done, running)

      if (!step) continue
      for (const c of a.calls) {
        const tool = detail.tools?.[c.tool]
        const child = c.spawned != null ? this.views[c.spawned] : null
        if (c.t0 > this.prevT && c.t0 <= t) {
          if (tool) this.packet(v.p, {x: v.p.x + tool.x, y: v.p.y + tool.y}, colourOf(family(c.tool)), 3)
          if (child?.edge && child.from) this.packet(child.from, child.to, colourOf("compose"), 5 / Math.max(0.3, this.view.k))
        }
        if (c.t1 > this.prevT && c.t1 <= t) {
          if (tool) this.packet({x: v.p.x + tool.x, y: v.p.y + tool.y}, v.p, c.err ? "var(--color-error)" : colourOf(family(c.tool)), Math.min(6, 2 + Math.log10(1 + (c.chars || 0))))
          if (child?.edge && child.from) this.packet(child.to, child.from, colourOf("write"), 5 / Math.max(0.3, this.view.k))
        }
      }
      if (a.parent == null && this.you) {
        const youPort = {x: this.you.x + 30, y: this.you.y}, agentPort = {x: v.p.x - 40, y: v.p.y}
        for (const msg of youMsgs) if (msg > this.prevT && msg <= t) this.packet(youPort, agentPort, colourOf("you"), 6)
        for (const x of a.reqs) if (x.textTok > 0 && x.t1 > this.prevT && x.t1 <= t) this.packet(agentPort, youPort, colourOf("write"), 5)
      }
    }
    this.prevT = t
  }

  paintFar(v, t) {
    const mix = toolMix(v.a.calls, t)
    const circ = 2 * Math.PI * 18
    let at = 0
    for (const seg of v.donut) {
      const part = mix.find(x => x.kind === seg.kind)
      if (!part) { seg.c.setAttribute("stroke-dasharray", `0 ${circ}`); continue }
      const len = Math.max(0, part.share * circ - 1.5)
      seg.c.setAttribute("stroke-dasharray", `${len.toFixed(2)} ${circ.toFixed(2)}`)
      seg.c.setAttribute("stroke-dashoffset", (-at).toFixed(2))
      at += part.share * circ
    }
  }

  // What every card says: the model at this instant, calls and tokens so far,
  // and the current turn.
  facts(v, t) {
    const a = v.a
    let r = null, input = 0
    for (const x of a.reqs) { if (x.t0 <= t) { r = x; input += x.inp } else break }
    const calls = a.calls.filter(c => c.t0 <= t)
    const modelName = r ? (this.m.models[r.model] ?? "").replace(/^claude-/, "") : ""
    const turn = [...a.turns].reverse().find(tu => tu.t0 <= t && !tu.checkIn)
    return {r, input, calls, modelName, turn, cost: costLabel(costAt(a, t))}
  }

  paintMid(v, t, state, done) {
    const {input, calls, modelName, turn, cost} = this.facts(v, t)
    put(v.midMeta, [modelName, `${calls.length} calls`, `${tokens(input)} in`, cost].filter(Boolean).join(" · "))
    putLines(v.midNow, turn?.text ? `${turn.provisional ? "Observed so far" : "Now"}: ${turn.text}` : done ? "Done." : state === "you" ? "Waiting on you." : "Starting…", 38)
    put(v.midPhase, turn?.act ? `phase · ${turn.act}` : "")
  }

  paintNear(v, t, state, done, running) {
    const {r, input, calls, modelName, turn, cost} = this.facts(v, t)
    const run = running[0]?.c
    put(v.nearState, done ? "done" : run ? shortTool(run.tool).slice(0, 12) : state ? ({reason: "reasoning", write: "writing", compose: "calling", wait: "waiting", you: "your turn"}[state] ?? state) : "idle")
    put(v.nearModel, modelName.length > 14 ? `${modelName.slice(0, 13)}…` : modelName)
    const circ = 2 * Math.PI * 44
    const maxCtx = v.maxCtx ||= Math.max(1, ...v.a.reqs.map(x => x.inp))
    v.ctxArc.setAttribute("stroke-dasharray", `${(((r?.inp || 0) / maxCtx) * circ).toFixed(1)} ${circ.toFixed(1)}`)
    put(v.nearCtx, r ? `context ${tokens(r.inp)}` : "")
    put(v.nearMeta, [modelName, `${calls.length} tool calls`, `${tokens(input)} in`, cost].filter(Boolean).join(" · "))
    putLines(v.nearNow, turn?.text ? `${turn.provisional ? "Observed so far: " : ""}${turn.text}` : (done ? "Done." : state === "you" ? "Waiting on you." : "Starting…"), 52)
    put(v.nearRun, run ? `◐ ${shortTool(run.tool)} · ${duration(t - run.t0)}` : done ? "nothing — done" : state ? (KINDS[state] ?? state) : "idle")
    putLines(v.nearWhy, run?.purpose || "", 52)

    const usage = {}, n = {}
    for (const c of calls) { usage[c.tool] = (usage[c.tool] || 0) + Math.min(t, c.t1) - c.t0; n[c.tool] = (n[c.tool] || 0) + 1 }
    for (const [tool, view] of Object.entries(v.tools)) {
      const ms = usage[tool] || 0
      put(view.sub, ms ? `×${n[tool]} · ${duration(ms)}` : "")
      view.dot.setAttribute("r", ms ? Math.min(9, 4 + Math.sqrt(ms / 1000) * 0.5) : 3)
      view.dot.classList.toggle("is-unused", !ms)
      const on = running.some(s => s.c.tool === tool)
      view.glow.classList.toggle("is-on", on)
      view.edge.classList.toggle("is-on", on)
    }
    const recent = calls.slice(-v.nearRecent.length).reverse()
    v.nearRecent.forEach((row, i) => {
      const c = recent[i]
      put(row.head, c ? wrap(`${shortTool(c.tool)} · ${duration(Math.min(t, c.t1) - c.t0)}${c.purpose ? ` — ${c.purpose}` : ""}`, 50, 1)[0] || "" : "")
    })
  }
}
