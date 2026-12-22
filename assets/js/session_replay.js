// The session page's Replay tab (`IxwayWeb.SessionReplay`).
//
// The server sends the session once per change as a `replay_data` event:
// agents in spawn-tree order, and requests, tool calls and turns as arrays
// indexed into them, timed in milliseconds from the first request. Everything
// else happens here: the playhead, the per-frame state of each agent, the
// layout of the cards and the scrubber. Nothing per frame crosses the socket.
//
// The pure parts (the time warp, an agent's state at an instant, the story's
// folding) are exported for `session_replay.test.mjs`.
//
// Two views share one playhead. The cast (every agent as a card in its spawn
// tree) is the default for a session with several agents; one agent up close
// (`session_anatomy.js`) is what a single-agent session opens on, and what
// clicking a card opens.

import {Anatomy, costAt, costLabel, costNote, exitLink, tokens} from "./session_anatomy.js"
import {agentParents, Graph} from "./session_graph.js"

// How a reader last chose to see a multi-agent session, kept in this browser
// only: a convenience, so it may be absent or refuse to be stored.
const CAST_VIEW_KEY = "ixway.replay.castView"
const readCastView = () => { try { return localStorage.getItem(CAST_VIEW_KEY) === "cards" ? "cards" : "graph" } catch (_) { return "graph" } }
const storeCastView = v => { try { localStorage.setItem(CAST_VIEW_KEY, v) } catch (_) {} }

// Idle stretches longer than this are drawn and played as GAP_SHOWN_MS, so a
// session that sat waiting for a person for an hour replays in seconds.
export const GAP_MS = 20000
export const GAP_SHOWN_MS = 2000

// How far before its spawning call an agent's own first call may be dated:
// the spawning response's completion and the child's first request can land
// within the same moment, in either order.
const SPAWN_SLACK_MS = 1000

// -- the model ----------------------------------------------------------------

export function buildModel(data) {
  const agents = data.agents.map((a, i) => ({...a, i, reqs: [], calls: [], turns: [], kids: []}))
  const end = data.now_ms ?? data.span_ms
  for (const [a, t0, t1, inp, out, model, route, failed, fb, reason, textTok, toolTok, cls, cost, href] of data.requests) {
    if (a != null && agents[a]) {
      agents[a].reqs.push({
        a, t0, t1: t1 ?? end, open: t1 == null, inp, out, model, route, failed: failed ?? null,
        fb: fb ?? null, reason: reason || 0, textTok: textTok || 0, toolTok: toolTok || 0, cls: cls ?? null,
        cost: cost ?? null, href: href ?? null,
      })
    }
  }
  for (const [a, tool, t0, t1, err, spawned, purpose, chars, href] of data.calls) {
    if (agents[a]) agents[a].calls.push({tool, t0, t1: t1 ?? end, err, spawned, purpose: purpose ?? null, chars: chars ?? 0, href: href ?? null})
  }
  for (const [a, t0, t1, text, act, billed, checkIn, turnId, href, reason, provisional] of data.turns) {
    if (agents[a]) agents[a].turns.push({a, t0, t1, text, act, billed: billed || 0, checkIn, turnId, href: href ?? null, reason: reason ?? null, provisional: provisional === true})
  }
  for (const a of agents) {
    a.reqs.sort((x, y) => x.t0 - y.t0)
    a.calls.sort((x, y) => x.t0 - y.t0)
    a.turns.sort((x, y) => x.t0 - y.t0)
  }
  for (const a of agents) {
    for (const c of a.calls) {
      if (c.spawned != null && agents[c.spawned]) {
        agents[c.spawned].spawnAt = Math.min(agents[c.spawned].spawnAt ?? Infinity, c.t0)
      }
    }
  }
  // A fork starts from a copy of its parent's conversation, so the calls and
  // turns in that copy are filed under the fork too, issued before it
  // existed. They are the parent's work: an agent has nothing from before it
  // was spawned.
  for (const a of agents) {
    if (a.spawnAt == null) continue
    const from = a.spawnAt - SPAWN_SLACK_MS
    a.calls = a.calls.filter(c => c.t0 >= from)
    a.turns = a.turns.filter(t => t.t0 >= from)
  }
  for (const a of agents) {
    a.end = Math.max(0, ...a.reqs.map(r => r.t1), ...a.calls.map(c => c.t1))
    a.live = a.reqs.some(r => r.open)
  }
  const parents = agentParents(agents)
  for (const a of agents) {
    const parent = parents.get(a.i)
    a.parent = parents.has(parent) ? parent : null
    a.start = Math.min(a.spawnAt ?? Infinity, a.reqs[0]?.t0 ?? Infinity, a.calls[0]?.t0 ?? Infinity)
    if (!Number.isFinite(a.start)) a.start = Infinity
    if (a.parent != null && agents[a.parent]) agents[a.parent].kids.push(a)
  }
  const warp = timeWarp(data.requests.map(([, t0, t1]) => [t0, t1 ?? end]), end)
  return {
    agents,
    models: data.models,
    routes: data.routes ?? [],
    requests: data.requests,
    calls: data.calls,
    end,
    live: data.now_ms != null,
    ...warp,
  }
}

// Piecewise-linear map from session time to replay time that shrinks every
// gap between bursts of requests longer than GAP_MS to GAP_SHOWN_MS.
export function timeWarp(intervals, end) {
  const sorted = intervals.filter(([s]) => s != null).sort((x, y) => x[0] - y[0])
  const merged = []
  for (const [s, e] of sorted) {
    const last = merged[merged.length - 1]
    if (last && s <= last[1]) last[1] = Math.max(last[1], e)
    else merged.push([s, e])
  }
  const real = [0], shown = [0], gaps = []
  for (let k = 1; k < merged.length; k++) {
    const a = merged[k - 1][1], b = merged[k][0]
    if (b - a > GAP_MS) {
      const at = shown[shown.length - 1] + (a - real[real.length - 1])
      real.push(a, b)
      shown.push(at, at + GAP_SHOWN_MS)
      gaps.push({at: at + GAP_SHOWN_MS / 2, ms: b - a})
    }
  }
  const total = shown[shown.length - 1] + Math.max(0, end - real[real.length - 1])
  real.push(Math.max(end, real[real.length - 1]))
  shown.push(total)
  return {
    warp: t => interpolate(t, real, shown),
    unwarp: w => interpolate(w, shown, real),
    shownSpan: total,
    gaps,
  }
}

function interpolate(x, xs, ys) {
  if (x <= xs[0]) return ys[0]
  let k = 1
  while (k < xs.length - 1 && xs[k] < x) k++
  const x0 = xs[k - 1], x1 = xs[k]
  if (x1 === x0) return ys[k]
  return ys[k - 1] + Math.min(1, (x - x0) / (x1 - x0)) * (ys[k] - ys[k - 1])
}

// What one agent is doing at session time `t`.
export function stateAt(a, t) {
  const visible = t >= a.start
  let inp = 0, out = 0, thinking = false, requests = 0
  // The request serving the agent now: the latest one to have started. Its
  // model is the agent's model at this instant, and a change from the one
  // before it is a switch, whether routing chose it or a failover forced it.
  let serving = null, switches = 0
  for (const r of a.reqs) {
    if (r.t0 > t) break
    if (serving && r.model != null && serving.model != null && r.model !== serving.model) switches++
    serving = r
    if (r.t1 <= t && !(r.open && r.t1 === t)) {
      inp += r.inp
      out += r.out
      requests++
    } else {
      thinking = true
      inp += r.inp
      out += r.out * Math.min(1, (t - r.t0) / Math.max(1, r.t1 - r.t0))
    }
  }
  let running = null, last = null, tools = 0, fault = null
  const counts = {}
  for (const c of a.calls) {
    if (c.t0 > t) break
    tools++
    counts[c.tool] = (counts[c.tool] || 0) + 1
    last = c
    if (c.t1 > t) running = c
    if (c.err && c.t1 <= t && t - c.t1 < 4000) fault = c
  }
  // The latest turn that did something; a check-in only when nothing else has
  // started yet, so a card is never blank while its agent is plainly working.
  let turn = null
  for (const tu of a.turns) {
    if (tu.t0 > t) break
    if (!tu.checkIn || !turn) turn = tu
  }
  const done = !a.live && a.end > 0 && t >= a.end
  const active = visible && !done && (thinking || running != null)
  return {visible, done, active, thinking, running, last, tools, counts, inp, out, requests, turn, fault, serving, switches, spent: costAt(a, t)}
}

// How a request was routed, in words: `short` for the card's tag, `long` for
// its hover. `route` is a row of the payload's `routes` table.
export function describeRoute(route, served) {
  if (!route) return null
  const by =
    route.reason === "strategy" && route.strategy ? `chosen by ${route.strategy}${route.mode === "shadow" ? " (shadow)" : ""}`
      : route.reason === "declared_order" ? `declared order${route.strategy ? ` (${route.strategy})` : ""}`
        : route.reason === "explicit_model" ? "asked for by name"
          : route.reason ? route.reason.replaceAll("_", " ")
            : "routed"
  const short =
    route.reason === "strategy" && route.strategy ? route.strategy
      : route.reason === "declared_order" ? "declared order"
        : route.reason === "explicit_model" ? "by name"
          : by
  const asked = route.requested && route.requested !== served ? `asked for ${route.requested}` : null
  const fell = route.fallback ? "strategy fell back" : null
  return {short, long: [asked, by, fell].filter(Boolean).join(" · ")}
}

// One attempt that did not relay: "gpt-6-luna at capacity (codex_account_unavailable)".
export function attemptText([model, outcome, status, reason]) {
  const what = outcome === "capacity" ? "at capacity" : (outcome || "failed").replaceAll("_", " ")
  return [model || "?", what, status, reason && `(${reason})`].filter(Boolean).join(" ")
}

// Routing as story events, per agent, from its requests in order: a change of
// strategy, the start of a failover episode, and its end, the first request
// that relays first time again. An episode is one event however its failures
// vary request to request. A strategy switching models from one request to
// the next is not an event; the card and the scrubber show that.
export function routeEvents(m) {
  const events = []
  for (const a of m.agents) {
    let prevRoute, episode = 0
    for (const r of a.reqs) {
      const route = m.routes[r.route]
      if (prevRoute !== undefined && r.route != null && prevRoute != null && r.route !== prevRoute) {
        const from = describeRoute(m.routes[prevRoute], null), to = describeRoute(route, null)
        if (from.short !== to.short) events.push({kind: "route", a: a.i, t0: r.t0, href: r.href, text: `Routing changed: ${to.short} now decides (was ${from.short})`})
      }
      if (r.failed) {
        if (episode === 0) {
          const failing = r.failed.map(attemptText).join(", ")
          events.push({kind: "failover", a: a.i, t0: r.t0, href: r.href, text: `Failover: ${failing}; served by ${m.models[r.model] ?? "another model"}`})
        }
        episode++
      } else if (episode > 0) {
        const n = `${episode} ${episode === 1 ? "request" : "requests"}`
        events.push({kind: "recovered", a: a.i, t0: r.t0, href: r.href, text: `Recovered after ${n} failed over: ${m.models[r.model] ?? "the first choice"} relayed first time again`})
        episode = 0
      }
      if (r.route != null) prevRoute = r.route
    }
  }
  return events.sort((x, y) => x.t0 - y.t0)
}

// The turns as rows: one agent's consecutive identical labels folded into one
// row, check-ins dropped unless asked for, optionally one agent only.
export function storyRows(agents, {checkIns = false, agent = null, events = []} = {}) {
  const turns = agents.flatMap(a => a.turns).sort((x, y) => x.t0 - y.t0)
  const rows = []
  const lastBy = new Map()
  const pending = events.filter(e => agent == null || e.a === agent)
  let next = 0
  for (const t of turns) {
    while (next < pending.length && pending[next].t0 <= t.t0) rows.push({...pending[next++], event: true})
    if (agent != null && t.a !== agent) continue
    if (t.checkIn && !checkIns) continue
    const prev = lastBy.get(t.a)
    if (t.text && prev && prev.text === t.text && prev.provisional === t.provisional && rows[rows.length - 1] === prev) {
      prev.repeats++
      prev.billed += t.billed
      continue
    }
    const row = {a: t.a, t0: t.t0, text: t.text, act: t.act, billed: t.billed, repeats: 1, checkIn: t.checkIn, turnId: t.turnId, href: t.href, reason: t.reason, provisional: t.provisional}
    rows.push(row)
    lastBy.set(t.a, row)
  }
  while (next < pending.length) rows.push({...pending[next++], event: true})
  return rows
}

// Where a link's moment puts the replay: the agent's index and the playhead in
// the warped clock, or nothing for either that the session does not have.
// `held` says the link named something, so playback should not start.
export function restoreMoment(moment, m) {
  if (!moment) return {agent: null, w: null, held: false}
  const index = moment.agent ? m.agents.findIndex(a => a.id === moment.agent) : -1
  const t = Number.isFinite(moment.t) ? Math.max(0, Math.min(moment.t * 1000, m.end)) : null
  return {agent: index >= 0 ? index : null, w: t == null ? null : m.warp(t), held: index >= 0 || t != null}
}

// -- formatting ---------------------------------------------------------------

export const clock = ms => {
  const s = Math.max(0, Math.floor(ms / 1000))
  const h = Math.floor(s / 3600), m = Math.floor((s % 3600) / 60), r = s % 60
  return (h ? `${h}:${String(m).padStart(2, "0")}` : `${m}`) + `:${String(r).padStart(2, "0")}`
}

// The URL for the moment on screen: whole seconds into the session and the
// agent in focus, merged into whatever the address already carries (view,
// filters, a hash) so the page the reader is on is the page a link opens.
export function momentUrl(href, {seconds, agentId}) {
  const url = new URL(href, "http://ixway.invalid")
  url.searchParams.set("t", String(Math.max(0, Math.floor(seconds))))
  if (agentId) url.searchParams.set("agent", agentId)
  else url.searchParams.delete("agent")
  return url.pathname + url.search + url.hash
}

const shortModel = m => (m || "unknown").replace(/^claude-/, "")
const shortTool = t => (t || "").replace(/^mcp__[^_]+__/, "")
const SVG = "http://www.w3.org/2000/svg"

function el(tag, className, text) {
  const node = document.createElement(tag)
  if (className) node.className = className
  if (text != null) node.textContent = text
  return node
}

function svgEl(tag, attrs) {
  const node = document.createElementNS(SVG, tag)
  for (const [k, v] of Object.entries(attrs)) node.setAttribute(k, v)
  return node
}

// -- the hook -----------------------------------------------------------------

const SPEEDS = [1, 10, 60, 300]
const COL = 260, GAP_X = 34, FULL = 158, SLIM = 28, GAP_Y = 10, PAD = 14
// Distinct model colours (`--replay-model-1`..`8` in app.css); a ninth model
// reuses the first rather than collapsing every later model onto one colour.
const MODEL_COLOURS = 8

export default {
  mounted() {
    this.reduce = window.matchMedia("(prefers-reduced-motion: reduce)").matches
    this.q = sel => this.el.querySelector(sel)
    this.stage = this.q("[data-replay-stage]")
    this.edgeLayer = this.q("[data-replay-edges]")
    this.track = this.q("[data-replay-track]")
    this.storyEl = this.q("[data-replay-story]")
    this.checkIns = this.q("[data-replay-check-ins]")
    this.playBtn = this.q("[data-replay-play]")
    this.cards = new Map()
    this.edges = new Map()
    this.focus = null
    this.mode = "cast"
    this.castEl = this.q("[data-replay-cast]")
    this.anatomyEl = this.q("[data-replay-anatomy]")
    this.anatomy = new Anatomy(this.anatomyEl, t => this.seek(this.m.warp(t)))
    this.q("[data-anatomy-back]").addEventListener("click", () => this.closeAgent())
    this.graph = new Graph(this.q("[data-replay-graph]"), {open: i => this.openAgent(i)})
    this.castView = readCastView()
    // Expand: the frame over the whole window, the page beneath held still.
    this.frameEl = this.q("[data-replay-frame]")
    for (const b of this.el.querySelectorAll("[data-replay-expand]")) b.addEventListener("click", () => this.setExpanded(!this.expanded))
    this.onEscape = e => { if (e.key === "Escape" && this.expanded) this.setExpanded(false) }
    document.addEventListener("keydown", this.onEscape)
    for (const b of this.el.querySelectorAll("[data-replay-cast-view]")) {
      b.addEventListener("click", () => this.setCastView(b.dataset.replayCastView))
    }
    this.syncCastView()
    this.q("[data-replay-next-you]").addEventListener("click", () => this.jumpMessage(1))
    this.q("[data-replay-prev-you]").addEventListener("click", () => this.jumpMessage(-1))
    this.playing = false
    this.w = 0
    this.speed = 60

    this.handleEvent("replay_data", data => this.load(data))

    this.playBtn.addEventListener("click", () => this.toggle())
    this.q("[data-replay-end]").addEventListener("click", () => { this.pause(); this.seek(this.m.shownSpan) })
    this.q("[data-replay-next]").addEventListener("click", () => this.nextSpawn())
    this.checkIns.addEventListener("change", () => this.renderStory())

    const speeds = this.q("[data-replay-speeds]")
    for (const s of SPEEDS) {
      const b = el("button", "btn btn-sm join-item", `${s}×`)
      b.type = "button"
      b.dataset.speed = s
      b.addEventListener("click", () => { this.speed = s; this.syncSpeed() })
      speeds.appendChild(b)
    }

    const toShown = e => {
      const r = this.track.getBoundingClientRect()
      return ((e.clientX - r.left) / r.width) * this.m.shownSpan
    }
    this.track.addEventListener("pointerdown", e => {
      if (!this.m) return
      this.dragging = true
      this.track.setPointerCapture(e.pointerId)
      this.seek(toShown(e))
    })
    this.track.addEventListener("pointermove", e => this.dragging && this.seek(toShown(e)))
    this.track.addEventListener("pointerup", () => { this.dragging = false })

    // Keys act only inside the replay, so the page's own shortcuts stand.
    this.el.addEventListener("keydown", e => {
      if (!this.m || e.target.matches("input, button, a")) return
      if (e.key === " " && !e.target.closest("[data-agent]")) { e.preventDefault(); this.toggle() }
      if (e.key === "ArrowRight") { e.preventDefault(); this.seek(this.w + this.m.shownSpan / 100) }
      if (e.key === "ArrowLeft") { e.preventDefault(); this.seek(this.w - this.m.shownSpan / 100) }
    })

    this.resize = new ResizeObserver(() => this.m && this.drawTrack())
    this.resize.observe(this.track)
  },

  destroyed() {
    clearTimeout(this.urlTimer)
    this.playing = false
    cancelAnimationFrame(this.raf)
    this.resize?.disconnect()
    this.anatomy?.destroy()
    this.graph?.destroy()
    document.removeEventListener("keydown", this.onEscape)
    if (this.expanded) this.setExpanded(false)
  },

  setExpanded(on) {
    this.expanded = on
    this.frameEl.classList.toggle("is-expanded", on)
    document.documentElement.classList.toggle("replay-expanded", on)
    for (const b of this.el.querySelectorAll("[data-replay-expand]")) {
      b.setAttribute("aria-pressed", String(on))
      b.textContent = b.classList.contains("btn-xs") ? (on ? "⤡" : "⤢") : on ? "Collapse" : "Expand"
    }
    // The graph refits to its new room unless the reader has moved it.
    requestAnimationFrame(() => { if (this.m && this.graph.autoFit) this.graph.fit() })
  },

  setCastView(view) {
    this.castView = view
    storeCastView(view)
    this.syncCastView()
    if (this.m) {
      if (view === "graph") this.graph.show(this.m)
      this.lastShape = ""
      this.frame()
    }
  },

  syncCastView() {
    const graph = this.castView === "graph"
    this.q("[data-replay-graph-box]").hidden = !graph
    this.q("[data-replay-cards]").hidden = graph
    for (const b of this.el.querySelectorAll("[data-replay-cast-view]")) {
      const on = b.dataset.replayCastView === this.castView
      b.classList.toggle("btn-active", on)
      b.setAttribute("aria-pressed", String(on))
    }
  },

  // One agent up close. A single-agent session has nowhere else to be, so it
  // has no way back to the cast.
  openAgent(i) {
    this.mode = "anatomy"
    this.focus = i
    // `toggleAttribute`, not `.hidden`: an SVG element has no `hidden`
    // property, so assigning one hid nothing.
    this.castEl.hidden = true
    this.track.toggleAttribute("hidden", true)
    this.q("[data-replay-legend]").toggleAttribute("hidden", true)
    this.anatomyEl.hidden = false
    this.q("[data-anatomy-back]").hidden = this.m.agents.length < 2
    for (const b of ["[data-replay-next]"]) this.q(b).hidden = true
    for (const b of ["[data-replay-next-you]", "[data-replay-prev-you]"]) this.q(b).hidden = false
    this.anatomy.show(this.m, i)
    this.renderStory()
    this.frame()
    this.syncUrl(true)
  },

  closeAgent() {
    this.mode = "cast"
    this.focus = null
    this.castEl.hidden = false
    this.track.toggleAttribute("hidden", false)
    this.q("[data-replay-legend]").toggleAttribute("hidden", false)
    this.anatomyEl.hidden = true
    this.q("[data-replay-next]").hidden = false
    for (const b of ["[data-replay-next-you]", "[data-replay-prev-you]"]) this.q(b).hidden = true
    this.lastShape = ""
    this.drawTrack()
    if (this.castView === "graph") this.graph.show(this.m)
    this.renderStory()
    this.frame()
    this.syncUrl(true)
  },

  jumpMessage(direction) {
    const at = this.anatomy.nextMessage(this.m.unwarp(this.w), direction)
    if (at != null) this.seek(this.m.warp(at) - 300)
  },

  // A new payload. A reader at the end of a live session stays at the end, so
  // the replay follows it; anyone else keeps their place.
  load(data) {
    const first = !this.m
    const atEnd = this.m && this.w >= this.m.shownSpan - 1
    const keep = this.m ? this.m.unwarp(this.w) : null
    this.m = buildModel(data)
    this.events = null
    this.lastShape = ""
    for (const node of this.cards.values()) node.remove()
    for (const node of this.edges.values()) node.remove()
    this.cards.clear()
    this.edges.clear()

    if (first) {
      // Long enough to watch, short enough to finish: about a minute of replay.
      const target = this.m.shownSpan / 60000
      this.speed = SPEEDS.reduce((best, s) => (Math.abs(s - target) < Math.abs(best - target) ? s : best), SPEEDS[0])
      this.syncSpeed()
    }

    this.drawTrack()
    this.renderStory()
    if (this.castView === "graph" && this.m.agents.length > 1) this.graph.show(this.m)
    if (this.m.agents.length === 1 || (this.mode === "anatomy" && this.m.agents[this.focus])) {
      this.openAgent(this.m.agents.length === 1 ? 0 : this.focus)
    }

    if (this.m.agents.length === 0) {
      this.q("[data-replay-now]").textContent = "No agent of this session has been reconstructed yet."
      this.syncPlay()
      return
    }

    if (first) {
      // Live: at the edge. Finished: just before the fourth subagent starts,
      // so the opening frame already has a tree in it.
      // A single agent opens on the first message from you after a wait, so the
      // whole loop is already in motion.
      const starts = this.m.agents.slice(1).map(a => a.start).filter(Number.isFinite).sort((x, y) => x - y)
      const reply = this.mode === "anatomy" ? this.anatomy.youMsgs[1] : null
      const opening = reply != null ? Math.max(0, this.m.warp(reply) - 2000)
        : starts.length ? Math.max(0, this.m.warp(starts[Math.min(3, starts.length - 1)]) - 4000) : 0
      // A link's moment (`?t=&agent=`) wins over the opening frame, and holds
      // still: someone sent you to this instant, not to a film that starts
      // there.
      const moment = restoreMoment(data.moment, this.m)
      if (moment.agent != null && this.mode !== "anatomy") this.openAgent(moment.agent)
      this.w = moment.w ?? (this.m.live ? this.m.shownSpan : opening)
      this.frame()
      if (!this.reduce && !this.m.live && !moment.held) this.play()
      else this.syncPlay()
    } else {
      this.w = atEnd ? this.m.shownSpan : this.m.warp(keep)
      this.frame()
      this.syncPlay()
    }
  },

  toggle() { this.playing ? this.pause() : this.play() },

  play() {
    if (!this.m) return
    if (this.w >= this.m.shownSpan) this.w = 0
    this.playing = true
    this.prev = null
    this.syncPlay()
    this.raf = requestAnimationFrame(ts => this.tick(ts))
  },

  pause() {
    this.playing = false
    cancelAnimationFrame(this.raf)
    this.syncPlay()
    if (this.m) this.syncUrl(true)
  },

  tick(ts) {
    if (!this.playing) return
    if (this.prev != null) this.w += (ts - this.prev) * this.speed
    this.prev = ts
    if (this.w >= this.m.shownSpan) {
      this.w = this.m.shownSpan
      this.pause()
    }
    this.frame()
    this.syncUrl()
    if (this.playing) this.raf = requestAnimationFrame(t => this.tick(t))
  },

  seek(w) {
    this.w = Math.max(0, Math.min(this.m.shownSpan, w))
    this.frame()
    this.syncPlay()
    this.syncUrl(true)
  },

  // The moment on screen, in the address: `?t=<seconds>&agent=<id>`, written
  // with `replaceState` so the history gains nothing and the server hears
  // nothing; the Ask drawer reads the location when it opens. A seek is
  // debounced (the last place of a drag wins) and playback is throttled, so a
  // running replay is not one write per frame.
  syncUrl(debounce = false) {
    if (debounce) clearTimeout(this.urlTimer)
    else if (this.urlTimer) return
    this.urlTimer = setTimeout(() => { this.urlTimer = null; this.writeUrl() }, debounce ? 400 : 1000)
  },

  writeUrl() {
    if (!this.m || this.m.agents.length === 0) return
    const agent = this.focus != null ? this.m.agents[this.focus]?.id : null
    const next = momentUrl(window.location.href, {seconds: this.m.unwarp(this.w) / 1000, agentId: agent})
    const here = window.location.pathname + window.location.search + window.location.hash
    // LiveView keeps its own bookkeeping in `history.state`; leave it alone.
    if (next !== here) window.history.replaceState(window.history.state, "", next)
  },

  nextSpawn() {
    const t = this.m.unwarp(this.w)
    const next = this.m.agents.filter(a => a.parent != null && a.start > t + 50).sort((x, y) => x.start - y.start)[0]
    if (next) this.seek(this.m.warp(next.start) - 1500)
  },

  syncPlay() {
    const done = this.m && this.w >= this.m.shownSpan
    this.playBtn.textContent = this.playing ? "Pause" : done ? (this.m.live ? "Live" : "Replay") : "Play"
    this.playBtn.setAttribute("aria-pressed", String(this.playing))
  },

  syncSpeed() {
    for (const b of this.q("[data-replay-speeds]").children) {
      b.classList.toggle("btn-active", Number(b.dataset.speed) === this.speed)
      b.setAttribute("aria-pressed", String(Number(b.dataset.speed) === this.speed))
    }
  },

  frame() {
    const t = this.m.unwarp(this.w)
    if (this.mode === "anatomy") {
      this.anatomy.frame(t)
      this.paintStory(t)
      this.q("[data-anatomy-clock]").textContent = clock(t)
      return
    }
    const states = this.m.agents.map(a => stateAt(a, t))
    if (this.castView === "graph") this.graph.frame(t)
    else {
      this.layout(states)
      this.paint(states)
    }
    this.paintStory(t)
    this.paintHead(t)
    const visible = states.filter(s => s.visible).length
    const active = states.filter(s => s.active).length
    const running = states.filter(s => s.running).length
    const calls = states.reduce((n, s) => n + s.tools, 0)
    const billed = states.reduce((n, s) => n + s.inp, 0)
    const spent = states.reduce((n, s) => ({cost: n.cost + s.spent.cost, priced: n.priced + s.spent.priced, unpriced: n.unpriced + s.spent.unpriced}), {cost: 0, priced: 0, unpriced: 0})
    const now = this.q("[data-replay-now]")
    now.replaceChildren(
      el("span", "replay-clock", clock(t)),
      el("span", null, `${active} of ${visible} agents working`),
      el("span", null, `${running} tools running`),
      el("span", null, `${calls} tool calls`),
      el("span", null, `${tokens(billed)} input tokens billed`),
      Object.assign(el("span", "replay-cost", `${costLabel(spent)} cost`), {title: costNote(spent)}),
    )
  },

  // A tidy tree, left to right by spawn depth. Agents not yet spawned take no
  // room; finished ones shrink to a line. Recomputed only when that shape
  // changes, so the cards slide rather than jitter.
  layout(states) {
    const shape = states.map(s => (s.visible ? 1 : 0) + (s.done ? 2 : 0)).join("")
    if (shape === this.lastShape) return
    this.lastShape = shape
    const agents = this.m.agents
    const pos = new Map()
    let y = PAD, maxX = 0
    const place = (a, depth) => {
      if (!states[a.i].visible) return
      const h = states[a.i].done && depth > 0 ? SLIM : FULL
      const x = PAD + depth * (COL + GAP_X)
      const top = y
      pos.set(a.i, {x, y: top, h})
      const kids = a.kids.filter(k => states[k.i].visible)
      if (kids.length === 0) y = top + h + GAP_Y
      else {
        for (const k of kids) place(k, depth + 1)
        y = Math.max(y, top + h + GAP_Y)
      }
      maxX = Math.max(maxX, x + COL)
    }
    for (const root of agents.filter(a => a.parent == null)) place(root, 0)

    this.stage.style.height = `${y + PAD}px`
    this.stage.style.width = `${maxX + PAD}px`
    this.edgeLayer.setAttribute("width", maxX + PAD)
    this.edgeLayer.setAttribute("height", y + PAD)

    for (const a of agents) {
      const p = pos.get(a.i)
      let card = this.cards.get(a.i)
      if (!p) {
        if (card) card.hidden = true
        this.edges.get(a.i)?.setAttribute("visibility", "hidden")
        continue
      }
      const fresh = !card
      if (fresh) card = this.makeCard(a)
      card.hidden = false
      card.style.transform = `translate(${p.x}px, ${p.y}px)`
      card.style.height = `${p.h}px`
      card.classList.toggle("is-slim", p.h === SLIM)
      if (fresh && !this.reduce) this.flash(card, "is-entering", 500)

      const edge = this.edges.get(a.i)
      const pp = a.parent != null ? pos.get(a.parent) : null
      if (edge && pp) {
        const x1 = pp.x + 18, y1 = pp.y + Math.min(pp.h, 30), x2 = p.x, y2 = p.y + 14
        edge.setAttribute("d", `M${x1},${y1} L${x1},${y2 - 6} Q${x1},${y2} ${x1 + 6},${y2} L${x2},${y2}`)
        edge.setAttribute("visibility", "visible")
        if (fresh && !this.reduce) this.flash(edge, "is-drawing", 750)
      }
    }
  },

  makeCard(a) {
    const card = el("div", "replay-card")
    card.dataset.agent = a.i
    card.tabIndex = 0
    card.setAttribute("role", "button")
    card.style.setProperty("--agent", this.modelColor(a.model))
    const name = el("span", "replay-name", a.label)
    name.title = [a.label, a.type].filter(Boolean).join(" · ")
    const row1 = el("div", "replay-row")
    row1.append(el("span", "replay-dot"), name, el("span", "replay-kind", a.kind === "main" ? "main" : a.type || "subagent"), el("span", "replay-slim"))
    // What the agent was sent to do: its spawn brief, or for the main agent
    // the session's inferred purpose, marked as inferred.
    const goal = el("div", a.goal_inferred ? "replay-goal is-inferred" : "replay-goal")
    goal.append(el("span", "replay-goal-label", a.goal_inferred ? "✦ Goal" : "Goal"), a.goal || "not recorded")
    goal.title = a.goal ? (a.goal_inferred ? `Inferred from the session's turn labels: ${a.goal}` : a.goal) : "The brief this agent was given was not stored"
    if (!a.goal) goal.classList.add("is-missing")
    const row2 = el("div", "replay-meta")
    const model = el("span", "replay-model-line")
    model.append(el("span", "replay-model", shortModel(a.model)), el("span", "replay-route"))
    row2.append(model, el("span", "replay-cost"), el("span", "replay-tokens"))
    const tool = el("div", "replay-tool")
    tool.append(el("span", "replay-tool-name"), el("span", "replay-tool-count"))
    const now = el("div", "replay-purpose")
    card.append(row1, goal, row2, tool, now)
    const pick = () => this.openAgent(a.i)
    card.addEventListener("click", pick)
    card.addEventListener("keydown", e => {
      if (e.key === "Enter" || e.key === " ") { e.preventDefault(); pick() }
    })
    this.stage.appendChild(card)
    this.cards.set(a.i, card)
    if (a.parent != null) {
      const edge = svgEl("path", {class: "replay-edge"})
      edge.style.setProperty("--agent", this.modelColor(a.model))
      this.edgeLayer.appendChild(edge)
      this.edges.set(a.i, edge)
    }
    return card
  },

  paint(states) {
    for (const a of this.m.agents) {
      const s = states[a.i], card = this.cards.get(a.i)
      if (!card || !s.visible) continue
      card.classList.toggle("is-active", s.active)
      card.classList.toggle("is-done", s.done)
      card.classList.toggle("is-focused", this.focus === a.i)
      if (s.fault && card.dataset.fault !== String(s.fault.t1)) {
        card.dataset.fault = s.fault.t1
        if (!this.reduce) this.flash(card, "is-fault", 400)
      }
      const tok = card.querySelector(".replay-tokens")
      tok.textContent = s.requests || s.thinking ? `${tokens(s.inp)} → ${tokens(s.out)}` : "starting"
      tok.title = `${Math.round(s.inp).toLocaleString()} input tokens billed, ${Math.round(s.out).toLocaleString()} output`
      const cost = card.querySelector(".replay-cost")
      cost.textContent = costLabel(s.spent)
      cost.title = costNote(s.spent) || "Cost so far"
      cost.classList.toggle("is-none", !s.spent.priced)
      this.paintModel(a, s, card)
      const call = s.running || s.last
      const tool = card.querySelector(".replay-tool")
      tool.dataset.state = s.running ? "running" : s.fault ? "error" : call ? "idle" : s.thinking ? "thinking" : "none"
      tool.querySelector(".replay-tool-name").textContent = call ? shortTool(call.tool) : s.thinking ? "thinking…" : "no tools yet"
      tool.querySelector(".replay-tool-count").textContent = call ? `×${s.counts[call.tool]} · ${s.tools} tools` : ""
      const purpose = card.querySelector(".replay-purpose")
      const text = s.turn?.text ? `${s.turn.provisional ? "Observed so far" : "Now"}: ${s.turn.text}` : ""
      if (purpose.textContent !== text) purpose.textContent = text
      const served = s.serving ? this.m.models[s.serving.model] : a.model
      card.querySelector(".replay-slim").textContent = `${shortModel(served)} · ${s.tools} tools · ${tokens(s.inp)}`
      this.edges.get(a.i)?.classList.toggle("is-live", !this.reduce && s.active)
    }
  },

  // The model serving the agent at this instant, coloured by that model, and
  // how routing reached it. A change flashes, so a switch is seen happen.
  paintModel(a, s, card) {
    const r = s.serving
    const modelIndex = r?.model ?? this.m.models.indexOf(a.model)
    const name = this.m.models[modelIndex] ?? a.model
    const colour = this.colourAt(modelIndex)
    const chip = card.querySelector(".replay-model")
    if (chip.textContent !== shortModel(name)) {
      if (card.dataset.model && !this.reduce) this.flash(card, "is-switched", 900)
      chip.textContent = shortModel(name)
      card.style.setProperty("--agent", colour)
      this.edges.get(a.i)?.style.setProperty("--agent", colour)
    }
    card.dataset.model = name ?? ""
    const route = r ? describeRoute(this.m.routes[r.route], name) : null
    const tag = card.querySelector(".replay-route")
    const failing = r?.failed
    tag.textContent = failing ? `failover ×${failing.length}` : route ? route.short : ""
    tag.classList.toggle("is-failover", !!failing)
    const lines = [
      route?.long,
      ...(failing || []).map(f => `skipped: ${attemptText(f)}`),
      s.switches ? `${s.switches} model ${s.switches === 1 ? "switch" : "switches"} so far` : null,
    ].filter(Boolean)
    card.querySelector(".replay-model-line").title = [name, ...lines].join("\n")
  },

  flash(node, cls, ms) {
    node.classList.remove(cls)
    void node.getBoundingClientRect()
    node.classList.add(cls)
    setTimeout(() => node.classList.remove(cls), ms)
  },

  modelColor(model) {
    return this.colourAt(this.m.models.indexOf(model))
  },

  colourAt(i) {
    return i == null || i < 0 ? "var(--replay-model-none)" : `var(--replay-model-${(i % MODEL_COLOURS) + 1})`
  },

  // Requests in flight per column, stacked by model, with spawns above the
  // axis, tool errors below it and compressed gaps marked on it.
  drawTrack() {
    const width = Math.max(200, Math.round(this.track.clientWidth || 600))
    // Spawn marks above the bars, error marks below the axis, time labels
    // on a row of their own beneath both.
    // A routing band sits just under the axis: one segment per stretch of
    // requests routed the same way, hover for which.
    const height = 96, top = 16, bars = 46, band = top + bars + 3
    const m = this.m
    this.track.setAttribute("viewBox", `0 0 ${width} ${height}`)
    this.track.setAttribute("height", height)
    this.track.replaceChildren()
    const columns = Math.max(40, Math.floor(width / 4))
    const nModels = m.models.length + 1
    const counts = Array.from({length: columns}, () => new Array(nModels).fill(0))
    const span = m.shownSpan || 1
    for (const [, t0, t1, , , model] of m.requests) {
      const from = Math.floor((m.warp(t0) / span) * columns)
      const to = Math.min(columns - 1, Math.floor((m.warp(t1 ?? m.end) / span) * columns))
      for (let c = Math.max(0, from); c <= to; c++) counts[c][model ?? m.models.length]++
    }
    const peak = Math.max(1, ...counts.map(c => c.reduce((s, n) => s + n, 0)))
    const cw = width / columns
    counts.forEach((column, c) => {
      let y = top + bars
      column.forEach((n, model) => {
        if (!n) return
        const h = (n / peak) * bars
        y -= h
        this.track.appendChild(svgEl("rect", {
          x: (c * cw).toFixed(1), y: y.toFixed(1), width: Math.max(0.5, cw - 0.6).toFixed(1), height: h.toFixed(1),
          class: "replay-track-bar", style: `fill: ${this.colourAt(model < m.models.length ? model : -1)}`,
        }))
      })
    })
    this.track.appendChild(svgEl("line", {x1: 0, x2: width, y1: top + bars + 0.5, y2: top + bars + 0.5, class: "replay-track-axis"}))
    for (const a of m.agents) {
      if (a.parent == null || !Number.isFinite(a.start)) continue
      const x = (m.warp(a.start) / span) * width
      const mark = svgEl("path", {d: `M${x.toFixed(1)},2 l4,4 l-4,4 l-4,-4z`, class: "replay-track-spawn"})
      mark.style.fill = this.modelColor(a.model)
      this.track.appendChild(mark)
    }
    this.drawRouting(width, span, band)
    for (const [, , t0, t1, err] of m.calls) {
      if (!err) continue
      const x = (m.warp(t1 ?? t0) / span) * width
      this.track.appendChild(svgEl("path", {d: `M${x - 3},${band + 8} l6,6 M${x + 3},${band + 8} l-6,6`, class: "replay-track-error"}))
    }
    for (const g of m.gaps) {
      const label = svgEl("text", {x: ((g.at / span) * width).toFixed(1), y: top + bars - 3, "text-anchor": "middle", class: "replay-track-text"})
      label.textContent = "⋯"
      const tip = svgEl("title", {})
      tip.textContent = `${clock(g.ms)} idle, compressed`
      label.appendChild(tip)
      this.track.appendChild(label)
    }
    const start = svgEl("text", {x: 2, y: height - 1, class: "replay-track-text"})
    start.textContent = "0:00"
    const end = svgEl("text", {x: width - 2, y: height - 1, "text-anchor": "end", class: "replay-track-text"})
    end.textContent = clock(m.end)
    this.head = svgEl("g", {})
    this.head.append(svgEl("line", {y1: 0, y2: top + bars + 2, class: "replay-track-head"}))
    this.headLabel = svgEl("text", {y: height - 1, "text-anchor": "middle", class: "replay-track-text replay-track-now"})
    this.head.append(this.headLabel)
    this.track.append(start, end, this.head)
    this.trackWidth = width

    const legend = this.q("[data-replay-legend]")
    legend.replaceChildren(
      ...m.models.map((model, i) => {
        const item = el("span", "replay-legend")
        const swatch = el("i")
        swatch.style.background = this.colourAt(i)
        item.append(swatch, shortModel(model))
        return item
      }),
      el("span", null, "◆ spawn"),
      el("span", "replay-legend-failover", "▲ failover"),
      el("span", null, "▬ routing"),
      el("span", "text-error", "✕ tool error"),
      el("span", null, "⋯ idle, compressed"),
    )
  },

  // Requests in time order, run-length encoded by how they were routed, as
  // segments of a thin band; and a mark wherever a request had to fail over.
  drawRouting(width, span, y) {
    const m = this.m
    const rows = m.requests.filter(r => r[6] != null || r[7]).sort((a, b) => a[1] - b[1])
    let run = null
    const runs = []
    for (const r of rows) {
      if (run && run.route === r[6]) run.to = r[2] ?? m.end
      else runs.push((run = {route: r[6], from: r[1], to: r[2] ?? m.end}))
    }
    const distinct = [...new Set(runs.map(r => r.route))]
    runs.forEach((r, k) => {
      const x0 = (m.warp(r.from) / span) * width
      const x1 = k + 1 < runs.length ? (m.warp(runs[k + 1].from) / span) * width : (m.warp(r.to) / span) * width
      const seg = svgEl("rect", {x: x0.toFixed(1), y, width: Math.max(1, x1 - x0).toFixed(1), height: 4, rx: 1, class: `replay-track-route replay-route-${distinct.indexOf(r.route) % 4}`})
      const tip = svgEl("title", {})
      tip.textContent = describeRoute(m.routes[r.route], null)?.long ?? "routing not recorded"
      seg.appendChild(tip)
      this.track.appendChild(seg)
    })
    let lastX = -10
    for (const r of rows) {
      if (!r[7]) continue
      const x = (m.warp(r[1]) / span) * width
      if (x - lastX < 5) continue
      lastX = x
      const mark = svgEl("path", {d: `M${x.toFixed(1)},${y - 6} l3,5 l-6,0z`, class: "replay-track-failover"})
      const tip = svgEl("title", {})
      tip.textContent = `${r[7].map(attemptText).join(", ")}; served by ${m.models[r[5]] ?? "another model"}`
      mark.appendChild(tip)
      this.track.appendChild(mark)
    }
  },

  paintHead(t) {
    if (!this.head) return
    const x = (this.w / (this.m.shownSpan || 1)) * this.trackWidth
    this.head.setAttribute("transform", `translate(${x.toFixed(1)},0)`)
    this.headLabel.textContent = clock(t)
    this.track.setAttribute("aria-valuetext", clock(t))
  },

  renderStory() {
    if (!this.m) return
    this.events ??= routeEvents(this.m)
    this.rows = storyRows(this.m.agents, {checkIns: this.checkIns.checked, agent: this.focus, events: this.events})
    this.paintGoal()
    const hidden = this.m.agents.reduce((n, a) => n + a.turns.filter(t => t.checkIn).length, 0)
    const turns = this.m.agents.reduce((n, a) => n + a.turns.length, 0)
    const note = [`${turns} turns, ${this.rows.length} rows`]
    if (!this.checkIns.checked && hidden) note.push(`${hidden} check-ins hidden`)
    if (this.focus != null) note.push(`only ${this.m.agents[this.focus].label}`)
    this.q("[data-replay-story-note]").textContent = note.join(" · ")

    this.rowEls = this.rows.map(row => {
      const a = this.m.agents[row.a]
      if (row.event) return this.eventRow(row, a)
      const node = el("div", "replay-story-row")
      node.style.setProperty("--agent", this.modelColor(a.model))
      node.tabIndex = 0
      const who = el("span", "replay-who")
      who.append(el("i"), el("span", null, a.label))
      const meta = el("div", "replay-story-meta")
      meta.append(who)
      if (row.repeats > 1) meta.append(el("span", "replay-repeats", `×${row.repeats}`))
      if (row.act) meta.append(el("span", "badge badge-ghost badge-xs", row.act))
      if (row.provisional) meta.append(el("span", "badge badge-ghost badge-xs", "Observed so far"))
      meta.append(el("span", null, `${tokens(row.billed)} tokens`))
      if (row.href) meta.append(exitLink(row.href, "Open the turn"))
      node.append(
        el("span", "replay-story-time", clock(row.t0)),
        el("div", row.checkIn ? "replay-story-text is-check-in" : "replay-story-text", row.text || row.reason || "Label unavailable"),
        meta,
      )
      const go = () => this.seek(this.m.warp(row.t0) + 1)
      node.addEventListener("click", go)
      node.addEventListener("keydown", e => e.target === node && e.key === "Enter" && go())
      return node
    })
    this.storyEl.replaceChildren(...this.rowEls)
    this.current = -2
    if (this.m.agents.length) this.paintStory(this.m.unwarp(this.w))
  },

  // A routing change, failover or recovery, as a row of its own in the story.
  eventRow(row, a) {
    const node = el("div", `replay-story-row is-event is-${row.kind}`)
    node.tabIndex = 0
    const icon = row.kind === "failover" ? "▲" : row.kind === "recovered" ? "✓" : "↻"
    const text = el("div", "replay-story-text")
    text.append(el("span", "replay-event-icon", icon), row.text)
    const meta = el("div", "replay-story-meta")
    const who = el("span", "replay-who")
    who.append(el("i"), el("span", null, a.label))
    meta.append(who, el("span", null, "routing"))
    if (row.href) meta.append(exitLink(row.href, "Open the request"))
    node.append(el("span", "replay-story-time", clock(row.t0)), text, meta)
    const go = () => this.seek(this.m.warp(row.t0) + 1)
    node.addEventListener("click", go)
    node.addEventListener("keydown", e => e.target === node && e.key === "Enter" && go())
    return node
  },

  // The followed agent's whole goal above its story, where a card has room
  // only for the opening of it.
  paintGoal() {
    const box = this.q("[data-replay-goal]")
    if (!box) return
    const a = this.focus != null ? this.m.agents[this.focus] : null
    box.hidden = !a
    if (!a) return
    box.replaceChildren(
      el("div", "replay-goal-label", `${a.goal_inferred ? "✦ Goal, inferred" : "Goal"} · ${a.label}`),
      el("p", null, a.goal || "The brief this agent was given was not stored."),
    )
  },

  paintStory(t) {
    let cur = -1
    for (let k = 0; k < this.rows.length; k++) {
      if (this.rows[k].t0 <= t) cur = k
      else break
    }
    if (cur === this.current) return
    this.rowEls.forEach((node, k) => {
      node.classList.toggle("is-current", k === cur)
      node.classList.toggle("is-future", k > cur)
    })
    if (cur >= 0 && this.playing) {
      const node = this.rowEls[cur], box = this.storyEl
      if (node.offsetTop < box.scrollTop || node.offsetTop > box.scrollTop + box.clientHeight - 60) {
        box.scrollTo({top: node.offsetTop - box.clientHeight / 3, behavior: this.reduce ? "auto" : "smooth"})
      }
    }
    this.current = cur
  },
}
