// Each sample starts a new document. Browser timestamps exclude CDP polling and fixture setup.
import assert from "node:assert/strict"
import {createHash, randomUUID} from "node:crypto"
import {readFile, writeFile, rename} from "node:fs/promises"
import {setTimeout as delay} from "node:timers/promises"
import {join} from "node:path"
import {fileURLToPath} from "node:url"
import {withChromeFixture} from "../../scripts/chrome_fixture.mjs"

const plan = JSON.parse(await readFile(process.env.LOCAL_BENCH_PLAN, "utf8"))
const out = process.env.LOCAL_BENCH_JOURNEYS
const catalog = JSON.parse(await readFile(new URL("./pages.json", import.meta.url), "utf8"))
const samples = plan.page_samples
const deadline = 8000

// This function runs in the page, starting before application JS in each new document.
function observe(token, path, selector, pins) {
  if (window.top !== window) return
  const state = window.__ixwayPageSample = {token}
  const observer = new MutationObserver(check)
  observer.observe(document, {subtree: true, childList: true, attributes: true})
  function check() {
    const nav = performance.getEntriesByType("navigation")[0]
    if (!nav?.responseStart) return
    if (location.pathname !== path || nav.responseStatus !== 200) {
      state.outcome = location.pathname !== path ? "redirect" : "http_error"
    } else {
      const main = document.querySelector("[data-phx-main].phx-connected")
      if (!main) return
      state.connected ??= performance.now()
      if (!document.querySelector(selector)) return
      if (pins) {
        if (document.querySelectorAll("#pinned-queries article").length !== pins.ids.length) return
        const complete = pins.ids.every(id => {
          const stat = document.querySelector("#pinned-" + id + "-chart .stat-value")
          return stat?.textContent.trim() === String(pins.expected)
        })
        if (!complete) return
      }
      state.root = main.id
      state.ttfb = nav.responseStart
      state.ready = performance.now()
      state.outcome = "ok"
    }
    observer.disconnect()
  }
  check()
}

async function navigate({command, evaluate}, url, selector, pins, diagnostic = false) {
  const token = randomUUID()
  const injected = await command("Page.addScriptToEvaluateOnNewDocument", {
    source: "(" + observe.toString() + ")(..." + JSON.stringify([token, url.pathname, selector, pins]) + ")"
  })
  try {
    const end = performance.now() + deadline
    let navigation
    try {
      navigation = await command("Page.navigate", {url: url.href})
    } catch (error) {
      if (error.message === "Chrome timed out in Page.navigate") return {outcome: "timeout"}
      throw error
    }
    if (navigation.errorText) return {outcome: "navigation_error"}
    while (performance.now() < end) {
      let result
      try {
        result = await evaluate("window.__ixwayPageSample")
      } catch (error) {
        if (!/Execution context was destroyed|Cannot find context/.test(error.message)) throw error
      }
      if (result?.token === token && result.outcome) {
        if (result.outcome !== "ok") return {outcome: result.outcome}
        // A late observer is a deadline miss even if the poll eventually saw it.
        if (result.ready > deadline) return {outcome: "timeout"}
        if (diagnostic) return {outcome: "ok", root: result.root}
        assert.ok(result.ready >= result.connected && result.connected >= result.ttfb && result.ttfb > 0)
        return {outcome: "ok", ttfb: Math.round(result.ttfb * 1e6), connected: Math.round(result.connected * 1e6), ready: Math.round(result.ready * 1e6)}
      }
      await delay(30)
    }
    return {outcome: "timeout"}
  } finally {
    await command("Page.removeScriptToEvaluateOnNewDocument", injected)
  }
}

async function queryCount(path) {
  try {
    const data = await readFile(path, "utf8")
    if (/^\d+\n$/.test(data)) return Number(data.trim())
  } catch (error) {
    if (error.code !== "ENOENT") throw error
  }
  return null
}

await withChromeFixture(async ({session, fixtures, base, passwordSignIn, until}) => {
  await session.command("Page.enable")
  await session.command("Emulation.setDeviceMetricsOverride", {
    width: 1440, height: 900, deviceScaleFactor: 1, mobile: false
  })
  await passwordSignIn()
  const {product} = await session.command("Browser.getVersion")
  const env = {chrome: product, node: process.version, viewport: "1440x900@1", deadline_ms: deadline,
    postgres: fixtures.postgres, otp: fixtures.otp, elixir: fixtures.elixir, schedulers: fixtures.schedulers}
  await writeFile(out + ".db.json", JSON.stringify(env))
  const paths = plan.pages
  function visit(path, diagnostic = false) {
    const detail = path === "/sessions/:id" ? fixtures.session : fixtures.request
    const url = new URL(path.replace(":id", detail), base)
    const selector = catalog[path].replace("{request}", fixtures.request).replace("{key}", fixtures.key)
    return navigate(session, url, selector, path === "/organization" ? fixtures.pins : null, diagnostic)
  }

  const queries = Object.fromEntries(paths.map(path => [path, []]))
  for (let round = 0; round < plan.query_samples; round++) {
    for (const path of paths) {
      const {outcome, root} = await visit(path, true)
      const sample = {outcome}
      if (outcome === "ok" && root) {
        const id = createHash("sha256").update(root).digest("hex")
        for (const phase of ["http", "socket"]) {
          sample[phase] = await queryCount(join(fixtures.query_dir, id + "." + phase))
        }
      }
      queries[path].push(sample)
    }
  }
  await writeFile(out + ".queries.json", JSON.stringify(queries))
  await writeFile(join(fixtures.query_dir, "done"), "")
  await until("query telemetry to detach", async () => {
    try { await readFile(join(fixtures.query_dir, "detached")); return true }
    catch (error) { if (error.code !== "ENOENT") throw error }
  })
  const attempts = Object.fromEntries(paths.map(path => [path, []]))
  const warmup = {}
  for (let round = 0; round <= samples; round++) {
    for (let i = 0; i < paths.length; i++) {
      const path = paths[(i + round) % paths.length]
      const start = performance.now()
      const result = await visit(path)
      result.elapsed_ns = Math.round((performance.now() - start) * 1e6)
      if (round === 0) warmup[path] = result.outcome
      else attempts[path].push(result)
    }
    await writeFile(out + ".attempts.partial", JSON.stringify({warmup, attempts}))
    await rename(out + ".attempts.partial", out + ".attempts.json")
  }
  const rows = {}
  for (const path of paths) {
    const label = plan.page_labels[path]
    const runs = attempts[path]
    const ok = runs.filter(r => r.outcome === "ok")
    const fixture = JSON.stringify([env, label, catalog[path], "owner; 1000 main requests; 20 session IDs; 1 derived with 50 requests; 1 backend"])
    rows["LiveView " + label + " success"] = {samples_pct: runs.map(r => r.outcome === "ok" ? 100 : 0), fixture}
    const elapsed = runs.reduce((ns, run) => ns + run.elapsed_ns, 0)
    rows["LiveView " + label + " serial"] = {loads_per_s: [ok.length * 1e9 / elapsed], fixture}
    for (const phase of ["http", "socket"]) {
      const counts = queries[path].map(r => r[phase])
      if (counts.length === plan.query_samples && counts.every(Number.isSafeInteger)) {
        rows["LiveView " + label + " " + phase + "_mount_queries"] = {counts, fixture}
      }
    }
    // Preserve failures and their reasons. A shorter set of successful requests cannot win a comparison.
    if (ok.length === samples) {
      for (const phase of ["ttfb", "connected", "ready"]) {
        rows["LiveView " + label + " " + phase] = {samples_ns: ok.map(r => r[phase]), fixture}
      }
    }
    console.log(path, ok.length + "/" + samples + " ready", ...new Set(runs.filter(r => r.outcome !== "ok").map(r => r.outcome)))
  }
  await writeFile(out + ".partial", JSON.stringify(rows))
  await rename(out + ".partial", out)
}, {fixtureScript: fileURLToPath(new URL("./page_fixture.exs", import.meta.url))})
