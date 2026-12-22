// Run a headless Chrome journey against an isolated MIX_ENV=test installation.
import assert from "node:assert/strict"
import {connectChrome} from "./chrome_session.mjs"
import {spawn} from "node:child_process"
import {randomUUID} from "node:crypto"
import {mkdtemp, readFile, rm} from "node:fs/promises"
import {createServer} from "node:net"
import {tmpdir} from "node:os"
import {fileURLToPath} from "node:url"
import {join} from "node:path"
import {setTimeout as delay} from "node:timers/promises"

export async function withChromeFixture(run, {fixtureScript, serverScript = "./ci_browser_server.exs", serverEnv = {}} = {}) {
  assert.equal(process.env.MIX_ENV, "test")
  assert.ok(process.env.MIX_TEST_DATABASE_PREFIX, "Set an owned test database prefix")
  const profile = await mkdtemp(join(tmpdir(), "ixway-chrome-"))
  const fixtureFile = join(profile, "fixtures.json")
  const children = []
  let session

  function launch(command, args, env = process.env) {
    const child = spawn(command, args, {env, stdio: "inherit", detached: !fixtureScript})
    children.push(child)
    child.on("error", error => { child.startError = error })
  }

  async function until(description, probe) {
    const deadline = Date.now() + 45000
    while (Date.now() < deadline) {
      for (const child of children) {
        if (child.startError) throw child.startError
        assert.equal(child.exitCode, null, "A journey process exited early")
      }
      const result = await probe()
      if (result) return result
      await delay(150)
    }
    throw new Error("Timed out waiting for " + description)
  }

  const listener = createServer()
  await new Promise(resolve => listener.listen(0, "127.0.0.1", resolve))
  const port = listener.address().port
  await new Promise(resolve => listener.close(resolve))
  const base = "http://localhost:" + port
  const email = "browser-" + randomUUID() + "@example.invalid"
  const password = randomUUID()
  try {
    const server = fileURLToPath(new URL(serverScript, import.meta.url))
    const scripts = fixtureScript ? ["-r", server, fixtureScript] : [server]
    launch("mix", ["run", "--no-start", "--no-halt", ...scripts], {
      ...process.env, ...serverEnv, PORT: String(port), BROWSER_FIXTURE_EMAIL: email, BROWSER_FIXTURE_PASSWORD: password,
      BROWSER_FIXTURE_FILE: fixtureFile
    })
    await until("login endpoint", async () => {
      try { return (await fetch(base + "/users/log-in", {signal: AbortSignal.timeout(3000)})).ok }
      catch { return false }
    })
    const fixtures = await until("account and integration fixtures", async () => {
      try { return JSON.parse(await readFile(fixtureScript ? fixtureFile + ".pages" : fixtureFile, "utf8")) }
      catch (error) { if (error.code !== "ENOENT" && !(error instanceof SyntaxError)) throw error }
    })
    const chrome = process.env.CHROME_BIN || (process.platform === "darwin"
      ? "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" : "google-chrome")
    launch(chrome, ["--headless=new", "--no-sandbox", "--disable-dev-shm-usage",
      "--disable-background-networking", "--remote-debugging-port=0", "--user-data-dir=" + profile, "about:blank"])
    const debuggerPort = await until("Chrome debugger", async () => {
      try { return (await readFile(join(profile, "DevToolsActivePort"), "utf8")).split("\n")[0] }
      catch (error) { if (error.code !== "ENOENT") throw error }
    })
    session = await connectChrome(debuggerPort)
    const {command, evaluate} = session
    async function visit(path) {
      const target = new URL(path, base)
      await command("Page.navigate", {url: target.href})
      await until(path + " connected", () => evaluate(
        `location.pathname === ${JSON.stringify(target.pathname)} &&
          (!${JSON.stringify(target.search)} || location.search === ${JSON.stringify(target.search)}) &&
          !!document.querySelector('[data-phx-main].phx-connected')`))
    }

    async function fill(selector, value) {
      await until(selector, () => evaluate(`!!document.querySelector(${JSON.stringify(selector)})`))
      await evaluate(`document.querySelector(${JSON.stringify(selector)}).focus()`)
      await command("Input.insertText", {text: value})
    }

    async function click(selector) {
      await until(selector, () => evaluate(`!!document.querySelector(${JSON.stringify(selector)})`))
      await evaluate(`document.querySelector(${JSON.stringify(selector)}).click()`)
    }

    async function passwordSignIn() {
      await visit("/users/log-in")
      await fill("#login_form_password input[type=email]", email)
      await fill("#login_form_password input[type=password]", password)
      await click("#login_form_password button")
      await until("password sign-in", () => evaluate("!location.pathname.startsWith('/users/log-in')"))
    }

    return await run({session, base, visit, fill, click, evaluate, until, fixtures, fixtureFile, password, passwordSignIn})
  } finally {
    session?.close()
    for (const child of children.reverse()) {
      if (!child.pid || child.exitCode !== null || child.signalCode) continue
      const stopped = new Promise(resolve => child.once("exit", resolve))
      process.kill(fixtureScript ? child.pid : -child.pid, "SIGTERM")
      await Promise.race([stopped, delay(3000)])
      if (child.exitCode === null && !child.signalCode) process.kill(fixtureScript ? child.pid : -child.pid, "SIGKILL")
    }
    await rm(profile, {recursive: true, force: true, maxRetries: 4})
  }
}
