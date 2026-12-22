// Reproducible documentation screenshots from the local read-only showcase.
//
// Every image on the public site that shows the product is defined once, as a
// shot in docs/site/screenshots.json, and captured here in light and dark at a
// fixed viewport and 2x device scale as lossless WebP:
//
//   docs/site/images/<name>-light.webp
//   docs/site/images/<name>-dark.webp
//
// No new dependencies: headless Chrome over the DevTools protocol, through
// scripts/chrome_session.mjs. Contributor notes are in docs/site/SCREENSHOTS.md.
//
// 1. Start the fictional showcase (docs/demo.md) on its own port, never 4000
//    or 4200. Build assets first if this checkout has not (see docs/demo.md).
//
//      MIX_ENV=test mix ixway.demo --database ixway_demo_docs_shots \
//        --serve --port 4018 \
//        --credentials /tmp/ixway-demo-docs-shots-credentials.json \
//        --receipt /tmp/ixway-demo-docs-shots.json
//
// 2. When it prints the listener, capture every showcase shot:
//
//      node scripts/docs_screenshots.mjs --base http://127.0.0.1:4018 \
//        --credentials /tmp/ixway-demo-docs-shots-credentials.json
//
//    The script signs in through the ordinary /users/log-in password form as
//    each shot's persona, reading the password from the showcase's 0600
//    credential file (its `passwords` map, keyed by email). Passwords are never
//    printed.
//
// Options:
//   --base URL            Required. Loopback only, explicit port, never 4000/4200.
//   --credentials FILE    Showcase credential JSON ({"passwords": {email: pw}}).
//   --email ADDRESS       Sign in as this account for every shot instead of
//   --password-env NAME   each persona; the password comes from env var NAME.
//   --source NAME         Capture shots of this source (default "showcase").
//                         "traffic" shots need an isolated instance that can
//                         receive a request while the script waits; "dump"
//                         shots need an isolated instance seeded with priced
//                         spend, routing and Ask data, on a safe port, such as
//                         one scripts/docs_dump_serve.exs serves.
//   --only a,b            Capture only these shot names.
//   --manifest FILE       Default docs/site/screenshots.json.
//   --out DIR             Default: the manifest's output_dir.
//   --hide-banner         Hide #demo-provenance-banner in the images (it is
//                         still asserted present first on showcase shots).
//   --headed              Show the Chrome window, for `prompt` steps a person
//                         performs in the page.
//   --dry-run             Validate the manifest and target, list site review
//                         notes no shot answers (exit 1 if any); launch nothing.
//
// Exit status is non-zero if any selected shot failed. A missing selector or a
// failed `expect` fails that shot, which doubles as a UI-drift check.

import {connectChrome} from "./chrome_session.mjs"
import {spawn} from "node:child_process"
import {mkdir, mkdtemp, readFile, readdir, rm, stat, writeFile} from "node:fs/promises"
import {tmpdir} from "node:os"
import {dirname, join, relative, resolve} from "node:path"
import {fileURLToPath} from "node:url"
import {setTimeout as delay} from "node:timers/promises"

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "..")
const FORBIDDEN_PORTS = new Set(["4000", "4200"])
const LOOPBACK = new Set(["127.0.0.1", "localhost", "[::1]", "::1"])
const THEMES = ["light", "dark"]
const QUIET_CSS = `*, *::before, *::after {
  animation: none !important; transition: none !important; caret-color: transparent !important;
}`

function fail(message) {
  console.error("docs_screenshots: " + message)
  process.exit(2)
}

function parseArgs(argv) {
  const flags = new Set(["--hide-banner", "--dry-run", "--headed"])
  const options = {}
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i]
    if (!arg.startsWith("--")) fail("unexpected argument " + arg)
    const key = arg.slice(2)
    if (flags.has(arg)) options[key] = true
    else if (i + 1 < argv.length) options[key] = argv[++i]
    else fail(arg + " needs a value")
  }
  const known = ["base", "credentials", "email", "password-env", "source", "only", "manifest",
    "out", "hide-banner", "dry-run", "headed"]
  for (const key of Object.keys(options)) if (!known.includes(key)) fail("unknown option --" + key)
  return options
}

// Ports 4000 and 4200 commonly serve long-lived local instances. Refuse them,
// any non-loopback host, and an implicit port that could be a proxy to either.
function safeBase(raw) {
  if (!raw) fail("--base is required, e.g. --base http://127.0.0.1:4018")
  let url
  try { url = new URL(raw) } catch { fail("--base is not a URL: " + raw) }
  if (!["http:", "https:"].includes(url.protocol)) fail("--base must be http(s)")
  if (!LOOPBACK.has(url.hostname)) fail("refusing non-loopback host " + url.hostname)
  if (!url.port) fail("--base must name an explicit port")
  if (FORBIDDEN_PORTS.has(url.port)) fail("refusing port " + url.port + " (a live instance)")
  if (url.pathname !== "/" || url.search || url.hash) fail("--base must be an origin only")
  return url.origin
}

function validateManifest(manifest) {
  const errors = []
  const names = new Set()
  if (!Array.isArray(manifest.shots) || manifest.shots.length === 0) errors.push("no shots")
  for (const [index, shot] of (manifest.shots || []).entries()) {
    const at = "shots[" + index + "]" + (shot.name ? " " + shot.name : "")
    if (!/^[a-z0-9][a-z0-9-]*$/.test(shot.name || "")) errors.push(at + ": name must be kebab-case")
    if (names.has(shot.name)) errors.push(at + ": duplicate name")
    names.add(shot.name)
    if (!shot.path?.startsWith("/")) errors.push(at + ": path must start with /")
    if (!String(shot.alt || "").trim()) errors.push(at + ": alt text is required")
    if (!Array.isArray(shot.pages) || shot.pages.length === 0) errors.push(at + ": pages is required")
    for (const action of shot.actions || []) {
      if ("upload" in action && !String(action.file || "").trim()) errors.push(at + ": upload needs a file")
      const verbs = ["click", "open", "fill", "select", "upload", "dispatch", "wait_for", "follow", "pick", "prompt"]
      if (!verbs.some(verb => verb in action)) errors.push(at + ": unknown action " + JSON.stringify(action))
    }
  }
  return errors
}

async function pageFilesExist(manifest) {
  const missing = []
  for (const shot of manifest.shots)
    for (const page of shot.pages)
      await stat(join(ROOT, page)).catch(() => missing.push(shot.name + ": " + page))
  return missing
}

// Every `<!-- review: screenshot: ... -->` note on a site page should be the
// `note` of a shot listing that page. Reported on every run, dry or not.
async function uncoveredNotes(manifest) {
  const site = join(ROOT, "docs/site")
  const covered = new Set(manifest.shots.flatMap(shot => shot.pages.map(page => page + "\0" + shot.note)))
  const missing = []
  for (const file of (await readdir(site, {recursive: true})).filter(f => f.endsWith(".md")).sort()) {
    const page = "docs/site/" + file.split("\\").join("/")
    for (const [, note] of (await readFile(join(site, file), "utf8")).matchAll(/<!--\s*review:\s*screenshot:\s*(.*?)\s*-->/g))
      if (!covered.has(page + "\0" + note)) missing.push(page + ": " + note)
  }
  return missing
}

async function readPassword(options, email) {
  if (options["password-env"]) {
    const value = process.env[options["password-env"]]
    if (!value) fail("environment variable " + options["password-env"] + " is empty")
    return value
  }
  if (!options.credentials) fail("--credentials (or --email with --password-env) is required")
  const file = JSON.parse(await readFile(options.credentials, "utf8"))
  const password = file.passwords?.[email]
  if (!password) fail("the credential file has no password for " + email)
  return password
}

// Lossless means a VP8L bitstream; Chrome wraps it in VP8X with an ICC chunk.
function webpInfo(buffer) {
  if (buffer.subarray(0, 4).toString() !== "RIFF" || buffer.subarray(8, 12).toString() !== "WEBP")
    return {chunks: [], lossless: false}
  const chunks = []
  let offset = 12, width, height
  while (offset + 8 <= buffer.length) {
    const id = buffer.subarray(offset, offset + 4).toString()
    const size = buffer.readUInt32LE(offset + 4)
    chunks.push(id)
    if (id === "VP8X") {
      width = buffer.readUIntLE(offset + 12, 3) + 1
      height = buffer.readUIntLE(offset + 15, 3) + 1
    } else if (id === "VP8L" && !width) {
      const bits = buffer.readUInt32LE(offset + 9)
      width = (bits & 0x3fff) + 1
      height = ((bits >>> 14) & 0x3fff) + 1
    }
    offset += 8 + size + (size & 1)
  }
  return {chunks, width, height, lossless: chunks.includes("VP8L") && !chunks.includes("VP8 ")}
}

async function launchChrome({headed = false} = {}) {
  const profile = await mkdtemp(join(tmpdir(), "ixway-shots-"))
  const binary = process.env.CHROME_BIN || (process.platform === "darwin"
    ? "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" : "google-chrome")
  const child = spawn(binary, [...(headed ? [] : ["--headless=new"]), "--no-sandbox", "--disable-dev-shm-usage",
    "--disable-background-networking", "--hide-scrollbars", "--force-color-profile=srgb",
    "--remote-debugging-port=0", "--user-data-dir=" + profile, "about:blank"],
  {stdio: "ignore", detached: true})
  let startError
  child.on("error", error => { startError = error })
  const deadline = Date.now() + 20000
  while (Date.now() < deadline) {
    if (startError) throw startError
    try {
      const port = (await readFile(join(profile, "DevToolsActivePort"), "utf8")).split("\n")[0]
      if (port) return {port, profile, child}
    } catch (error) { if (error.code !== "ENOENT") throw error }
    await delay(100)
  }
  throw new Error("Chrome did not start (set CHROME_BIN)")
}

async function stopChrome({child, profile}) {
  if (child.pid && child.exitCode === null) {
    try { process.kill(-child.pid, "SIGTERM") } catch {}
    await delay(500)
    try { process.kill(-child.pid, "SIGKILL") } catch {}
  }
  await rm(profile, {recursive: true, force: true, maxRetries: 4})
}

function browser(session, base) {
  const {command, evaluate} = session
  const json = JSON.stringify

  async function until(description, probe, timeout = 20000) {
    const deadline = Date.now() + timeout
    while (Date.now() < deadline) {
      const result = await probe()
      if (result) return result
      await delay(150)
    }
    throw new Error("timed out waiting for " + description)
  }

  async function evaluateAsync(expression) {
    const response = await command("Runtime.evaluate",
      {expression, awaitPromise: true, returnByValue: true})
    if (response.exceptionDetails) throw new Error(response.exceptionDetails.text)
    return response.result.value
  }

  const exists = selector => evaluate(`!!document.querySelector(${json(selector)})`)
  const waitFor = (selector, timeout) => until(selector, () => exists(selector), timeout)

  async function visit(path) {
    const target = new URL(path, base)
    if (target.origin !== base) throw new Error("refusing to leave " + base + ": " + target.href)
    await command("Page.navigate", {url: target.href})
    await until(target.pathname + " connected", () => evaluate(
      `location.pathname === ${json(target.pathname)} &&
        !!document.querySelector('[data-phx-main].phx-connected')`))
  }

  // Connected, no LiveView event in flight, fonts loaded, then 400ms without
  // DOM mutation (bounded), then two frames.
  async function settle() {
    await until("LiveView to settle", () => evaluate(`
      !!document.querySelector('[data-phx-main].phx-connected') &&
      !document.querySelector('.phx-click-loading, .phx-change-loading, .phx-submit-loading, .phx-page-loading') &&
      document.fonts.status === 'loaded'`))
    await evaluateAsync(`new Promise(done => {
      let timer
      const observer = new MutationObserver(() => { clearTimeout(timer); timer = setTimeout(finish, 400) })
      const finish = () => { observer.disconnect(); requestAnimationFrame(() => requestAnimationFrame(() => done(true))) }
      observer.observe(document.documentElement, {subtree: true, childList: true, attributes: true, characterData: true})
      timer = setTimeout(finish, 400)
      setTimeout(finish, 6000)
    })`)
  }

  async function setTheme(theme) {
    await command("Emulation.setEmulatedMedia", {features: [
      {name: "prefers-color-scheme", value: theme},
      {name: "prefers-reduced-motion", value: "reduce"}
    ]})
    // theme.js reads phx:theme before first paint; the attribute flips a page in place.
    await evaluate(`(() => {
      try { localStorage.setItem('phx:theme', ${json(theme)}) } catch (_) {}
      document.documentElement.setAttribute('data-theme', ${json(theme)})
      document.documentElement.setAttribute('data-theme-source', 'user')
      return true
    })()`)
  }

  // A constructed sheet is not an inline <style>, so the page's CSP allows it.
  async function quiet(hide) {
    const css = QUIET_CSS + (hide.length ? `\n${hide.join(", ")} { visibility: hidden !important; }` : "")
    await evaluate(`(() => {
      const sheet = new CSSStyleSheet()
      sheet.replaceSync(${json(css)})
      document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet]
      if (document.activeElement && document.activeElement !== document.body) document.activeElement.blur()
      return true
    })()`)
  }

  async function signIn(email, password) {
    await command("Network.clearBrowserCookies")
    await visit("/users/log-in")
    for (const [selector, value] of [["#login_form_password input[type=email]", email],
      ["#login_form_password input[type=password]", password]]) {
      await waitFor(selector)
      await evaluate(`document.querySelector(${json(selector)}).focus()`)
      await command("Input.insertText", {text: value})
    }
    await evaluate(`document.querySelector('#login_form_password button').click()`)
    await until("sign-in as " + email + " (check the persona and password)",
      () => evaluate("!location.pathname.startsWith('/users/log-in')"), 30000)
  }

  async function hrefs(selector) {
    return evaluate(`[...new Set([...document.querySelectorAll(${json(selector)})]
      .map(link => link.getAttribute('href')).filter(Boolean))]`)
  }

  function withQuery(href, query = {}) {
    const url = new URL(href, base)
    for (const [key, value] of Object.entries(query)) url.searchParams.set(key, value)
    return url.pathname + url.search
  }

  async function act(action) {
    if ("click" in action) {
      await waitFor(action.click)
      await evaluate(`(() => { const el = document.querySelector(${json(action.click)});
        el.scrollIntoView({block: 'center'})
        // An <a> inside an <svg> is an SVGElement, which has no click().
        if (typeof el.click === 'function') el.click()
        else el.dispatchEvent(new MouseEvent('click', {bubbles: true, cancelable: true, view: window}))
        return true })()`)
    } else if ("open" in action) {
      await waitFor(action.open)
      await evaluate(`(() => { const el = document.querySelector(${json(action.open)});
        if ('open' in el) el.open = true; else el.click(); return true })()`)
    } else if ("fill" in action) {
      await waitFor(action.fill)
      await evaluate(`(() => { const el = document.querySelector(${json(action.fill)});
        el.focus(); el.select?.(); return true })()`)
      await command("Input.insertText", {text: action.value})
      await evaluate(`document.querySelector(${json(action.fill)}).blur()`)
    } else if ("select" in action) {
      await waitFor(action.select)
      const found = await evaluate(`(() => { const el = document.querySelector(${json(action.select)});
        if (![...el.options].some(o => o.value === ${json(action.value)})) return false
        el.value = ${json(action.value)}
        el.dispatchEvent(new Event('input', {bubbles: true}))
        el.dispatchEvent(new Event('change', {bubbles: true}))
        return true })()`)
      if (!found) throw new Error(action.select + " has no option " + action.value)
    } else if ("dispatch" in action) {
      // A DOM event, as a command-palette entry sends it (JS.dispatch).
      await waitFor(action.to)
      await evaluate(`document.querySelector(${json(action.to)}).dispatchEvent(new CustomEvent(
        ${json(action.dispatch)}, {bubbles: true, detail: ${json(action.detail || {})}}))`)
    } else if ("upload" in action) {
      // A file chosen in an <input type=file>, as a person picking it would;
      // a LiveView upload starts from the change event Chrome fires.
      await waitFor(action.upload)
      const {root} = await command("DOM.getDocument", {depth: 0})
      const {nodeId} = await command("DOM.querySelector", {nodeId: root.nodeId, selector: action.upload})
      await command("DOM.setFileInputFiles", {nodeId, files: [resolve(ROOT, action.file)]})
    } else if ("wait_for" in action && !("prompt" in action)) {
      await waitFor(action.wait_for, action.timeout_ms)
    } else if ("follow" in action) {
      const [href] = await hrefs(action.follow)
      if (!href) throw new Error("no link matches " + action.follow)
      await visit(withQuery(href, action.query))
    } else if ("pick" in action) {
      const {links, until: wanted, query, max = 25} = action.pick
      const candidates = (await hrefs(links)).slice(0, max)
      for (const href of candidates) {
        await visit(withQuery(href, query))
        await settle()
        if (await exists(wanted)) return
      }
      throw new Error("none of " + candidates.length + " links from " + links + " shows " + wanted)
    } else if ("prompt" in action) {
      console.log("\n>>> " + action.prompt + "\n    (waiting up to " +
        Math.round((action.timeout_ms || 180000) / 1000) + "s for " + action.wait_for + ")")
      await waitFor(action.wait_for, action.timeout_ms || 180000)
    }
    await settle()
  }

  async function clipRect(selector, padding) {
    await waitFor(selector)
    return evaluate(`(() => {
      const el = document.querySelector(${json(selector)})
      const pad = ${Number(padding) || 0}
      el.scrollIntoView({block: el.getBoundingClientRect().height + 2 * pad <= innerHeight ? 'center' : 'start'})
      const r = el.getBoundingClientRect()
      const left = Math.max(0, r.left - pad), top = Math.max(0, r.top - pad)
      const right = Math.min(innerWidth, r.right + pad), bottom = Math.min(innerHeight, r.bottom + pad)
      return {x: left + scrollX, y: top + scrollY, width: right - left, height: bottom - top,
        truncated: r.bottom + pad > innerHeight || r.right + pad > innerWidth}
    })()`)
  }

  async function capture(clip) {
    const params = {format: "webp", quality: 100, captureBeyondViewport: false}
    if (clip) params.clip = {x: clip.x, y: clip.y, width: clip.width, height: clip.height, scale: 1}
    return Buffer.from((await command("Page.captureScreenshot", params)).data, "base64")
  }

  return {visit, settle, setTheme, quiet, signIn, act, clipRect, capture, exists, evaluate}
}

async function shoot(page, shot, theme, settings) {
  const {hide, source} = settings
  await page.setTheme(theme)
  if (theme === "light" || shot.theme_mode === "reload") {
    await page.visit(shot.path)
    await page.settle()
    if (source === "showcase" && !(await page.exists("#demo-provenance-banner")))
      throw new Error("no #demo-provenance-banner: this is not the read-only showcase")
    await page.quiet(hide)
    for (const action of shot.actions || []) await page.act(action)
    if (shot.wait_for) await page.act({wait_for: shot.wait_for})
    // `follow` and `pick` load a new document, which drops the quieting sheet.
    await page.quiet(hide)
    if (shot.expect && !(await page.exists(shot.expect.selector)))
      throw new Error("expected " + shot.expect.selector + ": " + shot.expect.why)
  }
  await page.settle()
  const clip = shot.clip ? await page.clipRect(shot.clip, shot.clip_padding ?? 16) : null
  if (clip?.truncated) console.warn("  warning: " + shot.name + " clip exceeds the viewport and was cut")
  return page.capture(clip)
}

async function main() {
  const options = parseArgs(process.argv.slice(2))
  const base = safeBase(options.base)
  const manifestPath = resolve(options.manifest || join(ROOT, "docs/site/screenshots.json"))
  const manifest = JSON.parse(await readFile(manifestPath, "utf8"))
  const errors = [...validateManifest(manifest), ...(await pageFilesExist(manifest))]
  if (errors.length) fail("manifest problems:\n  " + errors.join("\n  "))

  const source = options.source || "showcase"
  const only = options.only ? new Set(options.only.split(",")) : null
  if (only) for (const name of only)
    if (!manifest.shots.some(shot => shot.name === name)) fail("no shot named " + name)
  const selected = manifest.shots.filter(shot =>
    (only ? only.has(shot.name) : true) && (shot.source || "showcase") === source)
  const skipped = manifest.shots.filter(shot => !selected.includes(shot))
  const outDir = resolve(options.out || join(ROOT, manifest.output_dir || "docs/site/images"))
  const hide = [...(manifest.hide || []), ...(options["hide-banner"] ? ["#demo-provenance-banner"] : [])]
  const persona = shot => options.email || shot.persona || manifest.default_persona

  console.log(`docs_screenshots: ${selected.length} shot(s) from ${relative(ROOT, manifestPath)} ` +
    `against ${base} (source ${source}) -> ${relative(ROOT, outDir) || "."}`)
  for (const shot of selected) console.log(`  ${shot.name}  ${shot.path}  as ${persona(shot)}`)
  for (const shot of skipped) console.log(`  skip ${shot.name} (source ${shot.source || "showcase"})`)
  const uncovered = await uncoveredNotes(manifest)
  if (uncovered.length) console.log("screenshot notes with no shot:\n  " + uncovered.join("\n  "))
  if (options["dry-run"]) { if (uncovered.length) process.exitCode = 1; return }
  if (selected.length === 0) return

  // Read every password before launching anything, so a bad file fails fast.
  const passwords = new Map()
  for (const shot of selected)
    if (!passwords.has(persona(shot))) passwords.set(persona(shot), await readPassword(options, persona(shot)))

  await mkdir(outDir, {recursive: true})
  const chrome = await launchChrome({headed: options.headed})
  const results = []
  let session
  try {
    session = await connectChrome(chrome.port)
    const page = browser(session, base)
    let signedInAs = null
    const ordered = [...selected].sort((a, b) => persona(a).localeCompare(persona(b)))
    for (const shot of ordered) {
      const [width, height] = shot.viewport || manifest.viewport || [1440, 900]
      const scale = shot.device_scale_factor || manifest.device_scale_factor || 2
      try {
        await session.command("Emulation.setDeviceMetricsOverride",
          {width, height, deviceScaleFactor: scale, mobile: false})
        if (signedInAs !== persona(shot)) {
          signedInAs = null
          await page.signIn(persona(shot), passwords.get(persona(shot)))
          signedInAs = persona(shot)
        }
        for (const theme of THEMES) {
          const image = await shoot(page, shot, theme, {hide, source})
          const info = webpInfo(image)
          if (!info.lossless) throw new Error("Chrome did not return lossless WebP (" + info.chunks + ")")
          const file = join(outDir, `${shot.name}-${theme}.webp`)
          await writeFile(file, image)
          results.push({shot: shot.name, theme, file, bytes: image.length, ...info})
        }
      } catch (error) {
        results.push({shot: shot.name, error: error.message})
      }
    }
  } finally {
    session?.close()
    await stopChrome(chrome)
  }

  console.log("\nshot".padEnd(44) + "theme  pixels".padEnd(18) + "size")
  let total = 0
  for (const r of results) {
    if (r.error) { console.log(r.shot.padEnd(43) + "FAILED  " + r.error); continue }
    total += r.bytes
    console.log(r.shot.padEnd(43) + r.theme.padEnd(7) + `${r.width}x${r.height}`.padEnd(11) +
      (r.bytes / 1024).toFixed(1).padStart(8) + " KiB  " + relative(ROOT, r.file))
  }
  const failed = results.filter(r => r.error)
  console.log(`\n${results.length - failed.length} image(s), ${(total / 1024).toFixed(1)} KiB total; ` +
    `${failed.length} failed; ${skipped.length} shot(s) not in this run.`)
  if (failed.length) process.exitCode = 1
}

main().catch(error => { console.error(error); process.exit(1) })
