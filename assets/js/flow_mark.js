// The mark carrying traffic (IxwayWeb.Logo.flowing_mark/1, ADR-0219).
//
// Packets enter the mark's two left arms, cross the bridge and leave by the
// two right arms, along the kit's own construction lines. On the bridge each
// one shrinks from a dash to a dot: requests leave smaller than they came.
// They are cut out of the rendered path through a mask, so the outline the
// server sent is never redrawn and the mark stays one colour.
//
// ## The motion is a reading
//
// `data-rate` is an observed request rate. `packetRate/1` maps it on a log
// scale, so one request a second and fifty both read as traffic without the
// busy end turning into a solid bar, and 0 is a still mark. Packets already
// in flight finish their trip when the rate drops to 0.
//
// ## When it holds still
//
// Like every Telemetry animation: under reduced motion (packets cleared, the
// plain mark), while the socket is down and while the page is paused
// (`data-paused`, packets frozen where they are). It also stops drawing while
// off screen. `moving/1` is the one rule; the hook only feeds it.

const SVG = "http://www.w3.org/2000/svg"

// The kit's 48-unit grid (design/telemetry/brand README, Construction). The
// rendered viewBox starts at grid (5.3, 7.3).
const P = {TL: [8, 10], BL: [8, 38], TR: [40, 10], BR: [40, 38], J1: [16.083, 24], J2: [31.917, 24]}
const ORIGIN = [5.3, 7.3]
const WIDTH = 2 // packet width; the mark's stroke is 5.4
const SPEED = 21 // grid units per second, about 2.3s tip to tip
const FADE = 3 // grid units of fade at the entry and exit tips
const MAX_RATE = 6 // packets per second at the busy end
const MIN_GAP = 0.22 // seconds between packets, so two never stack on one arm

export function route(from, to) {
  const pts = [P[from], P.J1, P.J2, P[to]]
  const cum = [0]
  for (let i = 1; i < pts.length; i++) {
    cum.push(cum[i - 1] + Math.hypot(pts[i][0] - pts[i - 1][0], pts[i][1] - pts[i - 1][1]))
  }
  return {pts, cum, j1: cum[1], j2: cum[2], end: cum[3]}
}

export const ROUTES = [route("TL", "TR"), route("TL", "BR"), route("BL", "TR"), route("BL", "BR")]

export function packetRate(requestsPerSecond) {
  const rps = Number(requestsPerSecond)
  if (!(rps > 0)) return 0
  return Math.min(MAX_RATE, 0.5 + Math.log2(1 + rps) * 0.85)
}

export function moving({reduced, paused, offline, visible}) {
  return !reduced && !paused && !offline && visible
}

// Dash length at distance `s`: the full dash before the first junction, a
// dot after the second, shrinking evenly across the bridge.
export function lengthAt(r, s, dash) {
  const t = Math.max(0, Math.min(1, (s - r.j1) / (r.j2 - r.j1)))
  return dash + (0.01 - dash) * t
}

function at(r, s) {
  for (let i = 1; i < r.cum.length; i++) {
    if (s <= r.cum[i]) {
      const t = (s - r.cum[i - 1]) / (r.cum[i] - r.cum[i - 1])
      const a = r.pts[i - 1], b = r.pts[i]
      return {p: [a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t], i}
    }
  }
  return {p: r.pts[r.pts.length - 1], i: r.pts.length - 1}
}

// Path data for the stretch of a route between two distances, bending at
// the junctions, in grid units.
export function slice(r, a, b) {
  a = Math.max(0, Math.min(r.end, a))
  b = Math.max(0, Math.min(r.end, b))
  const A = at(r, a), B = at(r, b)
  const pts = [A.p]
  for (let i = A.i; i < B.i; i++) pts.push(r.pts[i])
  pts.push(B.p)
  return "M" + pts.map(([x, y]) => `${+x.toFixed(2)} ${+y.toFixed(2)}`).join("L")
}

function el(tag, attrs, parent) {
  const node = document.createElementNS(SVG, tag)
  for (const k in attrs) node.setAttribute(k, attrs[k])
  if (parent) parent.appendChild(node)
  return node
}

export default {
  mounted() {
    const id = `${this.el.id}-cut`
    const mask = el("mask", {id, maskUnits: "userSpaceOnUse", x: -4, y: -4, width: 46, height: 42},
      el("defs", {}, this.el))
    el("rect", {x: -4, y: -4, width: 46, height: 42, fill: "#fff"}, mask)
    this.holes = el("g", {
      transform: `translate(${-ORIGIN[0]} ${-ORIGIN[1]})`,
      fill: "none", stroke: "#000", "stroke-width": WIDTH, "stroke-linecap": "round"
    }, mask)
    this.el.querySelector("path").setAttribute("mask", `url(#${id})`)

    this.packets = []
    this.clock = 0
    this.next = 0.3
    this.offline = false
    this.visible = true
    this.frame = null

    this.motion = window.matchMedia("(prefers-reduced-motion: reduce)")
    this.onMotion = () => this.sync()
    this.motion.addEventListener("change", this.onMotion)
    this.observer = new IntersectionObserver(([entry]) => {
      this.visible = entry.isIntersecting
      this.sync()
    })
    this.observer.observe(this.el)
    this.sync()
  },

  updated() { this.sync() },
  disconnected() { this.offline = true; this.sync() },
  reconnected() { this.offline = false; this.sync() },

  destroyed() {
    if (this.frame) cancelAnimationFrame(this.frame)
    this.motion.removeEventListener("change", this.onMotion)
    this.observer.disconnect()
  },

  sync() {
    this.rate = packetRate(this.el.dataset.rate)
    const reduced = this.motion.matches
    if (reduced) this.clear()
    const go = moving({reduced, paused: this.el.dataset.paused === "true", offline: this.offline, visible: this.visible})
    const work = this.rate > 0 || this.packets.length > 0
    if (go && work && !this.frame) {
      this.last = performance.now()
      this.frame = requestAnimationFrame(t => this.tick(t))
    } else if (!go && this.frame) {
      cancelAnimationFrame(this.frame)
      this.frame = null
    }
  },

  tick(now) {
    const dt = Math.min(0.05, (now - this.last) / 1000)
    this.last = now
    this.step(dt)
    this.frame = this.rate > 0 || this.packets.length > 0
      ? requestAnimationFrame(t => this.tick(t))
      : null
  },

  step(dt) {
    this.clock += dt
    if (this.rate > 0) {
      while (this.clock >= this.next) {
        const r = ROUTES[Math.floor(Math.random() * ROUTES.length)]
        this.packets.push({r, s: 0, dash: 3.5 + Math.random() * 5, node: el("path", {}, this.holes)})
        this.next += Math.max(MIN_GAP, -Math.log(1 - Math.random()) / this.rate)
      }
    } else {
      this.next = this.clock + 0.3
    }
    this.packets = this.packets.filter(p => {
      p.s += SPEED * dt
      if (p.s > p.r.end) { p.node.remove(); return false }
      const fade = Math.min(1, p.s / FADE, (p.r.end - p.s) / FADE)
      p.node.setAttribute("d", slice(p.r, p.s - lengthAt(p.r, p.s, p.dash), p.s))
      p.node.setAttribute("stroke-opacity", fade.toFixed(3))
      return true
    })
  },

  clear() {
    for (const p of this.packets) p.node.remove()
    this.packets = []
  },
}
