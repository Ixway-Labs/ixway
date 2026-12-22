// One agent, up close: the Replay tab's single-agent view (`IxwayWeb.SessionReplay`).
//
// The replay's cast view says which agents ran and what each was doing. This
// says what one agent did with its time, moment by moment: waiting on the
// model, reasoning, writing to the person, composing tool calls, running a
// named tool, and waiting on the person. Every state comes from what the
// gateway records about a request (its timing, reported reasoning tokens and
// the output blocks it produced) and from the session's tool calls:
//
// - **Waiting on the model** is a request's dispatch to its first byte.
// - **Reasoning** is the share of the generation the reported reasoning
//   tokens make of the output tokens. Its content is not shown: providers
//   that report reasoning as a count send nothing else.
// - **Writing to you** and **composing tool calls** split the rest of the
//   generation by the text and tool-call tokens the response produced.
// - **A tool** runs from the response that called it to the first request
//   that carried its result back (`ToolCalls.for_session/1`).
// - **Waiting on you** (a root agent only) is inferred: a response that ended with no tool call,
//   followed by more than YOU_GAP_MS before the agent's next request. Nothing
//   was running, so the next request came from outside the agent. A call to a
//   tool that asks the person (`ask_user`) is the direct case, and is drawn
//   as such.
//
// The pure parts are exported for `session_anatomy.test.mjs`.

export const YOU_GAP_MS = 15000

const ASKS_PERSON = /^(ask_?user|askuserquestion|request_user_input|ask_human)$/i

export function family(tool) {
  const t = tool || ""
  if (ASKS_PERSON.test(t)) return "you"
  if (/^(read|glob|grep|ls|view|find|search|list|notebookread)/i.test(t)) return "look"
  if (/^(edit|write|apply_patch|multi_?edit|patch|notebookedit)/i.test(t)) return "change"
  if (/^(bash|shell|exec|run|killshell|bashoutput)/i.test(t)) return "run"
  if (/^(todo|plan|update_plan|exitplanmode)/i.test(t)) return "plan"
  if (/^skill/i.test(t)) return "skill"
  if (/^(delegate|agent|task|spawn)/i.test(t)) return "spawn"
  if (/^web/i.test(t)) return "web"
  return "other"
}

export const KINDS = {
  you: "Waiting on you",
  ask: "Asking you",
  reason: "Reasoning",
  write: "Writing to you",
  compose: "Composing tool calls",
  wait: "Waiting on the model",
  look: "Looking (read · glob · grep)",
  change: "Changing files (edit · write)",
  run: "Running commands",
  plan: "Planning",
  skill: "Using skills",
  spawn: "Delegating",
  web: "On the web",
  other: "Other tools",
}

// The states of one agent over the session, as segments on three lanes
// (0 you, 1 model, 2 tools), and the instants a message from the person
// (inferred) started a request. `agent` is a `buildModel` agent.
export function segments(agent) {
  const segs = []
  const youMsgs = []
  const reqs = agent.reqs
  for (let i = 0; i < reqs.length; i++) {
    const r = reqs[i], next = reqs[i + 1]
    if (r.fb != null && r.fb >= r.t0 && r.t1 > r.fb) {
      segs.push({lane: 1, s: r.t0, e: r.fb, kind: "wait", r})
      const gen = r.t1 - r.fb
      const rf = r.out > 0 ? Math.min(1, (r.reason || 0) / r.out) : 0
      const rEnd = r.fb + gen * rf
      if (rf > 0) segs.push({lane: 1, s: r.fb, e: rEnd, kind: "reason", r})
      const visible = (r.textTok || 0) + (r.toolTok || 0)
      const wf = visible > 0 ? r.textTok / visible : r.toolTok ? 0 : 1
      const wEnd = rEnd + (r.t1 - rEnd) * wf
      if (wEnd > rEnd) segs.push({lane: 1, s: rEnd, e: wEnd, kind: "write", r})
      if (r.t1 > wEnd) segs.push({lane: 1, s: wEnd, e: r.t1, kind: "compose", r})
    } else {
      segs.push({lane: 1, s: r.t0, e: r.t1, kind: "wait", r})
    }
    // Only a root agent waits on you. A subagent that stops between requests
    // is waiting on the agent that spawned it, which its parent's lane shows.
    if (agent.parent == null && next && !r.toolTok && !callsIssuedBy(agent, r).length && next.t0 - r.t1 > YOU_GAP_MS) {
      segs.push({lane: 0, s: r.t1, e: next.t0, kind: "you", r})
      youMsgs.push(next.t0)
    }
  }
  for (const c of agent.calls) {
    const f = family(c.tool)
    segs.push(f === "you" ? {lane: 0, s: c.t0, e: c.t1, kind: "ask", c} : {lane: 2, s: c.t0, e: c.t1, kind: f, c})
  }
  if (reqs.length && agent.parent == null) youMsgs.unshift(reqs[0].t0)
  return {segs, youMsgs}
}

// A response's own tool calls: issued within a moment of its completion. The
// output walk may be absent while the calls are known, so a response with no
// counted tool tokens still is not mistaken for a reply.
function callsIssuedBy(agent, r) {
  return agent.calls.filter(c => Math.abs(c.t0 - r.t1) < 250)
}

// Where the time went: every second goes to the most specific thing happening
// in it, so overlapping work is counted once. Returns seconds per kind and the
// seconds nothing was in flight.
const PRIORITY = ["write", "compose", "reason", "wait", "look", "change", "run", "plan", "skill", "spawn", "web", "other", "ask", "you"]

export function budget(segs, from, to) {
  const n = Math.max(0, Math.ceil((to - from) / 1000)) + 1
  const secs = new Int8Array(n).fill(-1)
  for (const s of segs) {
    const p = PRIORITY.indexOf(s.kind)
    const a = Math.max(0, Math.floor((s.s - from) / 1000)), b = Math.min(n - 1, Math.floor((s.e - from) / 1000))
    for (let k = a; k <= b; k++) if (secs[k] < 0 || p < secs[k]) secs[k] = p
  }
  const total = {}
  let idle = 0
  for (const v of secs) v < 0 ? idle++ : (total[PRIORITY[v]] = (total[PRIORITY[v]] || 0) + 1)
  return {total, idle}
}

// The tape: what happened, in order. A message from the person, reasoning,
// each tool call with what it was for, and each reply.
export function tapeEvents(agent, youMsgs) {
  const ev = []
  for (const t of youMsgs) ev.push({t, who: "you → agent", what: "sent a message", kind: "you"})
  for (const r of agent.reqs) {
    if (r.reason > 0) ev.push({t: r.fb ?? r.t0, who: "agent", what: `reasoned · ${tokens(r.reason)} tokens`, kind: "reason", href: r.href, exit: "Open the request"})
    if (r.textTok > 0) ev.push({t: r.t1, who: "agent → you", what: `wrote ${tokens(r.textTok)} tokens`, kind: "write", href: r.href, exit: "Open the request"})
  }
  for (const c of agent.calls) {
    const f = family(c.tool)
    const facts = [duration(c.t1 - c.t0), c.chars ? `${tokens(c.chars)} chars back` : null, c.err ? "error" : null].filter(Boolean).join(" · ")
    ev.push({t: c.t0, who: `agent → ${c.tool}`, tool: c.tool, what: facts, purpose: c.purpose, kind: f === "you" ? "ask" : f, err: c.err, href: c.href, exit: "Open the call"})
  }
  return ev.sort((a, b) => a.t - b.t)
}

// Mirrors `IxwayWeb.Metric.display(n, :count).text`: under 1,000 the whole
// count, then k / M / B / T at up to two decimals with trailing zeros dropped
// ("12.3k", "1.23M"). A figure that rounds up to 1,000 of its unit moves to
// the next unit, as the Elixir side does.
export function tokens(n) {
  const units = [[1e12, "T"], [1e9, "B"], [1e6, "M"], [1e3, "k"]]
  if (Math.abs(n) < 1e3) return String(Math.round(n))
  let i = units.length - 1
  while (i > 0 && Math.abs(n) >= units[i - 1][0]) i--
  while (i > 0 && Math.abs(Math.round((n / units[i][0]) * 100) / 100) >= 1000) i--
  const [divisor, suffix] = units[i]
  return `${Number((n / divisor).toFixed(2))}${suffix}`
}

// Mirrors `IxwayWeb.DurationText.format/1`: whole milliseconds under a second,
// seconds to one decimal under a minute, "1m 05s" under an hour, "1h 05m"
// beyond, the unit chosen after rounding.
export function duration(ms) {
  if (ms < 0) return `−${duration(-ms)}`
  const pad = n => String(n).padStart(2, "0")
  if (Math.round(ms) < 1000) return `${Math.round(ms)}ms`
  const tenths = Math.round(ms / 100)
  if (tenths < 600) return `${Math.floor(tenths / 10)}.${tenths % 10}s`
  const secs = Math.round(ms / 1000)
  if (secs < 3600) return `${Math.floor(secs / 60)}m ${pad(secs % 60)}s`
  const mins = Math.round(ms / 60000)
  return `${Math.floor(mins / 60)}h ${pad(mins % 60)}m`
}

// Mirrors `percent_of/2`: a share to one decimal place, "—" with no whole.
export const share = (part, whole) => (whole > 0 ? `${((part / whole) * 100).toFixed(1)}%` : "—")
const clock = ms => { const s = Math.max(0, Math.floor(ms / 1000)); const h = Math.floor(s / 3600), m = Math.floor((s % 3600) / 60), x = s % 60; return (h ? `${h}:${String(m).padStart(2, "0")}` : `${m}`) + `:${String(x).padStart(2, "0")}` }

// -- money ----------------------------------------------------------------------

// Mirrors `IxwayWeb.Metric.money/1`: whole cents, thousands grouped, a true
// minus before the "$" ("−$12.30"), and a sub-cent amount never rounded down
// to look free ("<$0.01", "−<$0.01").
export function usd(n) {
  if (n == null) return "—"
  if (n === 0) return "$0.00"
  const sign = n < 0 ? "−" : ""
  const cents = Math.round(Math.abs(n) * 100) / 100
  if (cents === 0) return `${sign}<$0.01`
  return `${sign}$${cents.toLocaleString("en-US", {minimumFractionDigits: 2, maximumFractionDigits: 2})}`
}

// What one agent has cost up to session time `t`: the priced requests that
// have started, a finished one in full and one in flight in proportion. A
// request no price matched (`cost` null) adds to `unpriced` and to nothing
// else: it is absence, so it is never summed as zero. A request still
// running has no price yet and is neither.
export function costAt(agent, t) {
  let cost = 0, priced = 0, unpriced = 0
  for (const r of agent.reqs) {
    if (r.t0 > t) break
    if (r.cost == null) {
      if (!r.open) unpriced++
      continue
    }
    priced++
    cost += r.cost * (r.t1 <= t || r.t1 <= r.t0 ? 1 : Math.min(1, (t - r.t0) / (r.t1 - r.t0)))
  }
  return {cost, priced, unpriced}
}

// The running cost as text: a dash when nothing so far was priced.
export const costLabel = ({cost, priced}) => (priced ? usd(cost) : "—")

// Says what the figure leaves out, or nothing when it leaves out nothing.
export const costNote = ({unpriced}) => (unpriced ? `${unpriced} unpriced ${unpriced === 1 ? "request is" : "requests are"} not included` : "")

// -- drawing --------------------------------------------------------------------

const NS = "http://www.w3.org/2000/svg"
const el = (tag, cls, text) => { const n = document.createElement(tag); if (cls) n.className = cls; if (text != null) n.textContent = text; return n }
const sv = (parent, tag, attrs = {}) => { const n = document.createElementNS(NS, tag); for (const k in attrs) n.setAttribute(k, attrs[k]); parent.appendChild(n); return n }
// An exit to the request, turn or call a row stands for (`IxwayWeb.Drill`
// built the href; the payload carries it). Navigates inside LiveView.
export function exitLink(href, label) {
  const a = el("a", "replay-exit", "↗")
  a.href = href
  a.title = label
  a.setAttribute("aria-label", label)
  a.dataset.phxLink = "redirect"
  a.dataset.phxLinkState = "push"
  a.addEventListener("click", e => e.stopPropagation())
  return a
}
const colourOf = kind => `var(--anatomy-${kind})`
const STATE = {reason: "reasoning", write: "writing to you", compose: "calling tools", wait: "waiting on model", you: "waiting on you", ask: "asked you", tool: "running", idle: "idle"}

// The loop is laid out in the SVG's own pixels (its viewBox is its measured
// size), so text is always drawn at the size the stylesheet says rather than
// scaled down with a fixed drawing squeezed into a narrow column.
const AR = 54
// A row for compressed idle stretches above the lanes, so its marks are never
// read as something you did; then three lanes of one height, and the context.
const GAP_ROW = {y: 2, h: 12}
const LANES = [{y: 18, h: 20, name: "You"}, {y: 42, h: 20, name: "Model"}, {y: 66, h: 20, name: "Tools"}]
const CTX_Y = 94, CTX_H = 34, COST_Y = 132, COST_H = 10, LX = 50, H = 160

export class Anatomy {
  // `root` holds the `[data-anatomy-*]` elements; `seek(t)` moves the shared
  // playhead to session time `t`.
  constructor(root, seek) {
    this.root = root
    this.q = s => root.querySelector(s)
    this.seek = seek
    this.reduce = window.matchMedia("(prefers-reduced-motion: reduce)").matches
    this.canvas = this.q("[data-anatomy-ribbon]")
    this.tip = this.q("[data-anatomy-tip]")
    this.svg = this.q("[data-anatomy-loop]")
    this.tape = this.q("[data-anatomy-tape]")
    this.css = name => getComputedStyle(this.root).getPropertyValue(name).trim()
    this.bindRibbon()
    this.resize = new ResizeObserver(entries => {
      if (!this.agent) return
      if (entries.some(e => e.target === this.svg && Math.abs(e.contentRect.width - (this.g?.w ?? 0)) > 1)) {
        this.drawLoop()
        this.prevT = null
      }
      if (entries.some(e => e.target === this.canvas)) { this.base = null; this.width = 0 }
      this.frame(this.t ?? 0)
    })
    this.resize.observe(this.canvas)
    this.resize.observe(this.svg)
  }

  destroy() { this.resize.disconnect() }

  // The agent to show, from a `buildModel` model.
  show(m, index) {
    this.m = m
    this.agent = m.agents[index]
    const {segs, youMsgs} = segments(this.agent)
    this.segs = segs
    this.youMsgs = youMsgs
    this.events = tapeEvents(this.agent, youMsgs)
    this.maxCtx = Math.max(1, ...this.agent.reqs.map(r => r.inp))
    this.tapeIdx = -1
    this.prevT = null
    this.base = null
    this.tape.replaceChildren()
    this.drawHeader()
    this.drawBudget()
    this.drawLoop()
  }

  nextMessage(t, direction) {
    const list = direction > 0 ? this.youMsgs : [...this.youMsgs].reverse()
    return list.find(m => (direction > 0 ? m > t + 1000 : m < t - 3000))
  }

  drawHeader() {
    const a = this.agent
    this.q("[data-anatomy-name]").textContent = a.label
    this.q("[data-anatomy-kind]").textContent = a.kind === "main" ? "main" : a.type || "subagent"
    const goal = this.q("[data-anatomy-goal]")
    goal.replaceChildren(el("span", "replay-goal-label", a.goal_inferred ? "✦ Goal, inferred" : "Goal"), a.goal || "not recorded")
    goal.classList.toggle("is-missing", !a.goal)
  }

  drawBudget() {
    const a = this.agent
    const from = Math.min(...this.segs.map(s => s.s), a.start), to = Math.max(...this.segs.map(s => s.e), a.end)
    const {total, idle} = budget(this.segs, from, to)
    // Waiting on the person would be most of an interactive session's bar and
    // the agent's own work a sliver beside it, so it is said in the heading
    // and the bar is the agent's working time alone.
    const yours = (total.you || 0) + (total.ask || 0)
    const order = ["reason", "write", "compose", "wait", "run", "look", "change", "plan", "skill", "spawn", "web", "other"].filter(k => total[k])
    const busy = order.reduce((n, k) => n + total[k], 0)
    const head = this.q("[data-anatomy-budget-title]")
    head.replaceChildren(
      "Where the agent's ", el("b", null, duration(busy * 1000)), " went",
      el("span", "anatomy-note", yours ? ` · it waited on you for ${duration(yours * 1000)}${total.ask ? `, ${duration(total.ask * 1000)} of it after asking` : ""}` : ""),
    )
    this.q("[data-anatomy-idle]").textContent = idle > 60 ? `${duration(idle * 1000)} with nothing in flight and no reply pending` : ""
    const bar = this.q("[data-anatomy-bar]"), keys = this.q("[data-anatomy-keys]")
    bar.replaceChildren(...order.map(k => {
      const s = el("span")
      s.style.flex = total[k]
      s.style.background = colourOf(k)
      s.title = `${KINDS[k]}: ${duration(total[k] * 1000)}`
      return s
    }))
    keys.replaceChildren(...order.map(k => {
      const key = el("span", "anatomy-key")
      const sw = el("i")
      sw.style.background = colourOf(k)
      key.append(sw, `${KINDS[k]} `, el("b", null, duration(total[k] * 1000)), ` · ${share(total[k], busy)}`)
      return key
    }))
  }

  // The loop: you on the left, the agent in the middle, its tools on an arc
  // to the right, the busiest ten by call count.
  drawLoop() {
    const svg = this.svg
    svg.replaceChildren()
    const w = Math.max(320, Math.round(svg.clientWidth || 600))
    const h = Math.round(Math.min(480, Math.max(340, w * 0.68)))
    const ax = Math.round(Math.max(200, w * 0.4))
    this.g = {w, h, ax, ay: Math.round(h / 2), yx: 56, rx: Math.max(120, Math.min(w - ax - 150, 250)), ry: h / 2 - 34}
    svg.setAttribute("viewBox", `0 0 ${w} ${h}`)
    svg.setAttribute("height", h)
    const {ax: AX, ay: AY, yx: YX} = this.g
    const defs = sv(svg, "defs")
    const pat = sv(defs, "pattern", {id: "anatomy-hatch", width: 6, height: 6, patternUnits: "userSpaceOnUse", patternTransform: "rotate(45)"})
    sv(pat, "rect", {width: 3, height: 6, class: "anatomy-you-hatch"})
    this.youEdge = sv(svg, "line", {x1: YX + 34, y1: AY, x2: AX - AR - 8, y2: AY, class: "anatomy-you-edge"})
    const youG = sv(svg, "g", {transform: `translate(${YX},${AY})`, class: "anatomy-you"})
    this.youRing = sv(youG, "circle", {r: 34, fill: "url(#anatomy-hatch)"})
    sv(youG, "text", {y: 5, "text-anchor": "middle", class: "anatomy-you-label"}).textContent = "You"
    this.youSub = sv(youG, "text", {y: 54, "text-anchor": "middle", class: "anatomy-sub"})

    const counts = {}
    for (const c of this.agent.calls) if (family(c.tool) !== "you") counts[c.tool] = (counts[c.tool] || 0) + 1
    const order = ["look", "change", "run", "plan", "skill", "spawn", "web", "other"]
    const tools = Object.entries(counts).sort((a, b) => b[1] - a[1]).slice(0, 10).map(([t]) => t)
      .sort((a, b) => order.indexOf(family(a)) - order.indexOf(family(b)))
    this.nodes = {}
    tools.forEach((tool, i) => {
      // Evenly spaced by height, on an ellipse to the agent's right, so two
      // labels can never land on one line however many tools there are.
      const n = tools.length
      const span = Math.min(this.g.ry, ((n - 1) * 34) / 2)
      const y = n === 1 ? AY : AY - span + (2 * span * i) / (n - 1)
      const ang = Math.asin(Math.max(-1, Math.min(1, (y - AY) / this.g.ry)))
      const x = AX + Math.cos(ang) * this.g.rx
      const edge = sv(svg, "line", {x1: AX + Math.cos(ang) * (AR + 6), y1: AY + Math.sin(ang) * (AR + 6), x2: x, y2: y, class: "anatomy-edge"})
      const g = sv(svg, "g", {transform: `translate(${x.toFixed(1)},${y.toFixed(1)})`})
      const glow = sv(g, "circle", {r: 10, class: "anatomy-glow"})
      const dot = sv(g, "circle", {r: 5})
      for (const c of [glow, dot]) c.style.fill = colourOf(family(tool))
      edge.style.setProperty("--tool", colourOf(family(tool)))
      const label = sv(g, "text", {x: 12, y: 0, class: "anatomy-tool-label"})
      label.textContent = tool
      const sub = sv(g, "text", {x: 12, y: 15, class: "anatomy-sub"})
      this.nodes[tool] = {x, y, edge, glow, dot, label, sub}
    })

    const agentG = sv(svg, "g", {transform: `translate(${AX},${AY})`})
    sv(agentG, "circle", {r: AR + 9, class: "anatomy-ctx-track"})
    this.ctxArc = sv(agentG, "circle", {r: AR + 9, class: "anatomy-ctx", transform: "rotate(-90)"})
    this.ring = sv(agentG, "circle", {r: AR, class: "anatomy-ring"})
    this.spin = sv(agentG, "circle", {r: AR - 7, class: "anatomy-spin"})
    this.stateText = sv(agentG, "text", {y: -4, "text-anchor": "middle", class: "anatomy-state"})
    this.modelText = sv(agentG, "text", {y: 14, "text-anchor": "middle", class: "anatomy-model"})
    this.ctxText = sv(agentG, "text", {y: AR + 28, "text-anchor": "middle", class: "anatomy-sub"})
    this.packets = sv(svg, "g")
  }

  packet(x1, y1, x2, y2, colour, size = 4) {
    if (this.reduce) return
    const c = sv(this.packets, "circle", {cx: x1, cy: y1, r: size})
    c.style.fill = colour
    const t0 = performance.now(), dur = 520
    const step = now => {
      const k = Math.min(1, (now - t0) / dur), e = 1 - Math.pow(1 - k, 3)
      c.setAttribute("cx", x1 + (x2 - x1) * e)
      c.setAttribute("cy", y1 + (y2 - y1) * e)
      c.setAttribute("opacity", k < 0.85 ? 1 : (1 - k) / 0.15)
      k < 1 ? requestAnimationFrame(step) : c.remove()
    }
    requestAnimationFrame(step)
  }

  frame(t) {
    if (!this.agent) return
    this.t = t
    const a = this.agent
    const active = this.segs.filter(s => s.s <= t && t < s.e)
    const model = active.find(s => s.lane === 1), you = active.find(s => s.lane === 0), running = active.filter(s => s.lane === 2)
    const state = model ? model.kind : running.length ? "tool" : you ? you.kind : "idle"
    let ri = -1
    for (let i = 0; i < a.reqs.length; i++) { if (a.reqs[i].t0 <= t) ri = i; else break }
    const r = a.reqs[Math.max(0, ri)]

    this.ring.style.stroke = state === "tool" ? colourOf(running[0].kind) : state === "idle" ? "var(--color-base-300)" : colourOf(state === "ask" ? "you" : state)
    this.ring.classList.toggle("is-quiet", state === "idle" || state === "you")
    this.spin.classList.toggle("is-on", state === "reason")
    this.stateText.textContent = state === "tool" ? running.map(s => s.c.tool).slice(0, 2).join(" + ") : STATE[state]
    const modelName = r ? (this.m.models[r.model] ?? "").replace(/^claude-/, "") : ""
    this.modelText.textContent = modelName.length > 16 ? `${modelName.slice(0, 15)}…` : modelName
    const {ax: AX, ay: AY, yx: YX} = this.g
    const circ = 2 * Math.PI * (AR + 9), ctx = r ? r.inp : 0
    this.ctxArc.setAttribute("stroke-dasharray", `${((ctx / this.maxCtx) * circ).toFixed(1)} ${circ.toFixed(1)}`)
    this.ctxText.textContent = r ? `context ${tokens(ctx)} tokens${r.cls === "compaction" ? " · compacting" : ""}` : ""

    const waiting = you && (you.kind === "you" || you.kind === "ask")
    this.youRing.classList.toggle("is-waiting", !!waiting)
    this.youEdge.classList.toggle("is-waiting", !!waiting)
    this.youSub.textContent = waiting ? (you.kind === "ask" ? "the agent asked you" : `waiting ${duration(t - you.s)}`) : ""

    const usage = {}
    for (const c of a.calls) {
      if (c.t0 > t) break
      const u = (usage[c.tool] ||= {n: 0, ms: 0})
      u.n++
      u.ms += Math.min(t, c.t1) - c.t0
    }
    for (const [tool, n] of Object.entries(this.nodes)) {
      const u = usage[tool]
      n.sub.textContent = u ? `×${u.n} · ${duration(u.ms)}` : ""
      const radius = u ? Math.min(12, 4 + Math.sqrt(u.ms / 1000) * 0.6) : 4
      n.dot.setAttribute("r", radius)
      n.label.setAttribute("x", radius + 7)
      n.sub.setAttribute("x", radius + 7)
      n.glow.classList.remove("is-on")
      n.edge.classList.remove("is-on")
    }
    for (const s of running) {
      const n = this.nodes[s.c.tool]
      if (!n) continue
      n.glow.setAttribute("r", +n.dot.getAttribute("r") + 6)
      n.glow.classList.add("is-on")
      n.edge.classList.add("is-on")
    }

    if (this.prevT != null && t > this.prevT && t - this.prevT < 120000) {
      for (const c of a.calls) {
        const n = this.nodes[c.tool]
        if (!n) continue
        if (c.t0 > this.prevT && c.t0 <= t) this.packet(AX, AY, n.x, n.y, colourOf(family(c.tool)), 4)
        if (c.t1 > this.prevT && c.t1 <= t) this.packet(n.x, n.y, AX, AY, c.err ? "var(--color-error)" : colourOf(family(c.tool)), Math.min(7, 2 + Math.log10(1 + (c.chars || 0))))
      }
      for (const msg of this.youMsgs) if (msg > this.prevT && msg <= t) this.packet(YX + 34, AY, AX - AR, AY, colourOf("you"), 5)
      for (const x of a.reqs) if (x.textTok > 0 && x.t1 > this.prevT && x.t1 <= t) this.packet(AX - AR, AY, YX + 34, AY, colourOf("write"), 4)
    }
    this.prevT = t

    // What the agent is doing, in words: the running tool's purpose where
    // the call tier labeled it, the current turn's label otherwise.
    const call = running.find(s => s.c.purpose)?.c
    const turn = [...a.turns].reverse().find(tu => tu.t0 <= t && !tu.checkIn)
    const now = this.q("[data-anatomy-now]")
    if (call) now.replaceChildren(el("b", null, `${call.tool}: `), call.purpose)
    else if (turn?.text) now.replaceChildren(el("b", null, turn.provisional ? "Observed so far: " : "Now: "), turn.text)
    else now.replaceChildren()

    const spent = costAt(a, t)
    const total = this.q("[data-anatomy-cost]")
    total.textContent = `cost ${costLabel(spent)}`
    total.title = costNote(spent)
    this.paintTape(t)
    this.drawRibbon(t)
  }

  paintTape(t) {
    const ev = this.events
    let k = -1
    for (let i = 0; i < ev.length; i++) { if (ev[i].t <= t) k = i; else break }
    if (k === this.tapeIdx) return
    const jump = k < this.tapeIdx || k - this.tapeIdx > 40
    if (jump) this.tape.replaceChildren()
    for (let i = jump ? Math.max(0, k - 40) : this.tapeIdx + 1; i <= k; i++) {
      const e = ev[i]
      const row = el("div", e.err ? "anatomy-ev is-error" : "anatomy-ev")
      const who = el("span", "anatomy-ev-who", e.who)
      who.style.color = e.kind === "you" || e.kind === "ask" ? colourOf("you") : colourOf(e.kind)
      const what = el("div", "anatomy-ev-what")
      if (e.tool) what.append(el("b", null, e.tool), ` · ${e.what}`)
      else what.append(e.what)
      if (e.purpose) what.append(el("span", "anatomy-ev-purpose", e.purpose))
      row.append(el("span", "anatomy-ev-time", clock(e.t)), who, what)
      if (e.href) row.append(exitLink(e.href, e.exit))
      this.tape.prepend(row)
    }
    while (this.tape.children.length > 40) this.tape.lastChild.remove()
    this.tapeIdx = k
  }

  // -- the heartbeat: three lanes and the context, on the replay's own clock --

  xOf(t) { return LX + (this.m.warp(t) / (this.m.shownSpan || 1)) * (this.width - LX - 4) }
  tOf(x) { return this.m.unwarp(Math.max(0, Math.min(1, (x - LX) / (this.width - LX - 4))) * this.m.shownSpan) }

  sizeRibbon() {
    const dpr = window.devicePixelRatio || 1
    this.width = this.canvas.clientWidth || 600
    this.canvas.width = this.width * dpr
    this.canvas.height = H * dpr
    this.ctx = this.canvas.getContext("2d")
    this.ctx.setTransform(dpr, 0, 0, dpr, 0, 0)
  }

  drawBase() {
    const dpr = window.devicePixelRatio || 1
    const off = document.createElement("canvas")
    off.width = this.width * dpr
    off.height = H * dpr
    const g = off.getContext("2d")
    g.setTransform(dpr, 0, 0, dpr, 0, 0)
    const muted = this.css("--anatomy-muted"), lane = this.css("--anatomy-lane"), you = this.css("--anatomy-you")
    g.font = "12px ui-sans-serif, system-ui, sans-serif"
    g.textBaseline = "middle"
    for (const l of LANES) {
      g.fillStyle = muted
      g.fillText(l.name, 0, l.y + l.h / 2)
      g.fillStyle = lane
      g.fillRect(LX, l.y, this.width - LX - 4, l.h)
    }
    g.fillStyle = muted
    g.fillText("Context", 0, CTX_Y + CTX_H / 2)
    g.fillText("Cost", 0, COST_Y + COST_H / 2)
    g.fillStyle = lane
    g.fillRect(LX, COST_Y, this.width - LX - 4, COST_H)
    // Compressed idle: a hairline through every lane and a mark in its own
    // row; the hover says how long.
    g.font = "10px ui-monospace, SFMono-Regular, Menlo, monospace"
    for (const gp of this.m.gaps) {
      const x = LX + (gp.at / this.m.shownSpan) * (this.width - LX - 4)
      g.fillStyle = muted
      g.globalAlpha = 0.35
      g.fillRect(x - 0.5, LANES[0].y, 1, CTX_Y + CTX_H - LANES[0].y)
      g.globalAlpha = 1
      g.fillText("⋯", x - 4, GAP_ROW.y + GAP_ROW.h / 2)
    }
    const hatch = this.hatch(g, you)
    const colour = {}
    for (const s of this.segs) {
      const l = LANES[s.lane], x0 = this.xOf(s.s), x1 = Math.max(x0 + 1, this.xOf(s.e))
      const inset = s.lane === 1 ? 0 : 2
      if (s.kind === "you") {
        g.fillStyle = hatch
        g.fillRect(x0, l.y + inset, x1 - x0, l.h - inset * 2)
        continue
      }
      const key = s.kind === "ask" ? "you" : s.kind
      g.fillStyle = colour[key] ||= this.css(`--anatomy-${key}`)
      g.fillRect(x0, l.y + inset, x1 - x0, l.h - inset * 2)
    }
    // Each message from you, as a mark where it arrived.
    g.fillStyle = you
    for (const t of this.youMsgs) {
      const x = this.xOf(t), y = LANES[0].y + 3
      g.beginPath()
      g.moveTo(x - 4, y)
      g.lineTo(x + 4, y)
      g.lineTo(x, y + 6)
      g.fill()
    }
    // The heartbeat's cost: each priced request, as dark as it was dear next
    // to the agent's dearest. A request no price matched draws nothing: a
    // gap in this lane is "unknown", never "free".
    const peak = Math.max(0, ...this.agent.reqs.map(r => r.cost ?? 0))
    const costColour = this.css("--anatomy-cost")
    g.fillStyle = costColour
    for (const r of this.agent.reqs) {
      if (r.cost == null || peak <= 0) continue
      const x0 = this.xOf(r.t0)
      g.globalAlpha = 0.25 + 0.75 * Math.sqrt(r.cost / peak)
      g.fillRect(x0, COST_Y, Math.max(1.5, this.xOf(r.t1) - x0), COST_H)
    }
    g.globalAlpha = 1
    g.strokeStyle = this.css("--anatomy-reason")
    g.lineWidth = 1.2
    g.beginPath()
    this.agent.reqs.forEach((r, i) => {
      const x = this.xOf(r.t0), y = CTX_Y + CTX_H - (r.inp / this.maxCtx) * CTX_H
      i ? g.lineTo(x, y) : g.moveTo(x, y)
    })
    g.stroke()
    g.fillStyle = muted
    g.textBaseline = "alphabetic"
    g.font = "11px ui-monospace, SFMono-Regular, Menlo, monospace"
    g.fillText("0:00", LX, H - 2)
    const end = clock(this.m.end)
    g.fillText(end, this.width - 4 - g.measureText(end).width, H - 2)
    this.base = off
  }

  // Diagonal stripes in `colour`: waiting on you reads as time passing with
  // nothing done, which a flat fill at low opacity did not.
  hatch(g, colour) {
    const tile = document.createElement("canvas")
    tile.width = tile.height = 6
    const c = tile.getContext("2d")
    c.strokeStyle = colour
    c.globalAlpha = 0.7
    c.lineWidth = 1.5
    c.beginPath()
    c.moveTo(-1, 7)
    c.lineTo(7, -1)
    c.stroke()
    return g.createPattern(tile, "repeat")
  }

  drawRibbon(t) {
    if (!this.width) { this.sizeRibbon(); this.base = null }
    if (!this.base) this.drawBase()
    const g = this.ctx
    g.clearRect(0, 0, this.width, H)
    g.drawImage(this.base, 0, 0, this.width, H)
    const x = this.xOf(t)
    g.fillStyle = this.css("--anatomy-fg")
    g.fillRect(x - 0.75, 8, 1.5, COST_Y + COST_H - 6)
    g.font = "11px ui-monospace, SFMono-Regular, Menlo, monospace"
    const label = clock(t), w = g.measureText(label).width
    g.fillText(label, Math.min(this.width - w - 4, Math.max(LX, x - w / 2)), H - 2)
  }

  bindRibbon() {
    const c = this.canvas
    const at = e => { const r = c.getBoundingClientRect(); return {x: e.clientX - r.left, y: e.clientY - r.top, w: r.width} }
    c.addEventListener("pointerdown", e => { if (!this.m) return; this.dragging = true; c.setPointerCapture(e.pointerId); this.seek(this.tOf(at(e).x)) })
    c.addEventListener("pointerup", () => { this.dragging = false })
    c.addEventListener("pointerleave", () => { this.tip.hidden = true })
    c.addEventListener("pointermove", e => {
      if (!this.m) return
      const p = at(e)
      if (this.dragging) { this.seek(this.tOf(p.x)); return }
      const t = this.tOf(p.x), lane = LANES.findIndex(l => p.y >= l.y && p.y <= l.y + l.h)
      if (p.y < LANES[0].y) {
        const span = this.width - LX - 4
        const gap = this.m.gaps.find(gp => Math.abs(LX + (gp.at / this.m.shownSpan) * span - p.x) < 6)
        if (!gap) { this.tip.hidden = true; return }
        this.tip.replaceChildren(el("b", null, `${duration(gap.ms)} idle`), el("div", "anatomy-sub-line", "Nothing was in flight, so the replay compresses this stretch to a moment."))
        this.tip.hidden = false
        this.tip.style.left = `${Math.min(p.w - 290, Math.max(0, p.x + 12))}px`
        this.tip.style.top = `${p.y + 16}px`
        return
      }
      const pad = (this.m.shownSpan / this.width) * 2
      const hit = lane < 0 ? null : this.segs.filter(s => s.lane === lane && s.s <= t + pad && t - pad <= s.e).sort((x, y) => (x.e - x.s) - (y.e - y.s))[0]
      if (!hit) { this.tip.hidden = true; return }
      this.tip.replaceChildren(...this.describe(hit))
      this.tip.hidden = false
      this.tip.style.left = `${Math.min(p.w - 290, Math.max(0, p.x + 12))}px`
      this.tip.style.top = `${p.y + 16}px`
    })
  }

  describe(s) {
    const d = duration(s.e - s.s)
    if (s.c) {
      return [el("b", null, `${s.c.tool} · ${d}`), s.c.purpose ? el("div", null, s.c.purpose) : "", s.c.chars ? el("div", "anatomy-sub-line", `${tokens(s.c.chars)} chars came back`) : "", s.c.err ? el("div", "anatomy-sub-line", "returned an error") : ""]
    }
    if (s.kind === "you") return [el("b", null, `Waiting on you · ${d}`), el("div", "anatomy-sub-line", `The reply ended without a tool call, and the next request came ${d} later.`)]
    const r = s.r
    const model = this.m.models[r.model] ?? ""
    return [el("b", null, `${KINDS[s.kind]} · ${d}`), el("div", "anatomy-sub-line", `${model} · ${tokens(r.inp)} in · ${tokens(r.out)} out${r.reason ? ` (${tokens(r.reason)} reasoning)` : ""}`)]
  }
}
