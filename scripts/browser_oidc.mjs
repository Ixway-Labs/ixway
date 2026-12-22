// Controlled loopback issuer and real Chrome. The verifier receives the actual
// code exchange from oidcc. Only stage names leave the fixture.
import assert from "node:assert/strict"
import {createHash, createHmac, generateKeyPairSync, randomBytes, sign} from "node:crypto"
import {createServer} from "node:http"
import {execFileSync} from "node:child_process"
import {readFile, rename, rm, writeFile} from "node:fs/promises"
import {withChromeFixture} from "./chrome_fixture.mjs"

const now = () => Math.floor(Date.now() / 1000)
const opaque = () => randomBytes(24).toString("base64url")
const client = "ixway-browser", secret = opaque(), recoverySecret = randomBytes(20)
const {privateKey, publicKey} = generateKeyPairSync("rsa", {modulusLength: 2048})
const jwk = {...publicKey.export({format: "jwk"}), kid: "fixture", alg: "RS256", use: "sig"}
const encode = value => Buffer.from(JSON.stringify(value)).toString("base64url")
const requests = new Map(), codes = new Map()
let origin, issuer, trips = 0, subject = "owner", proof = "strong", lifetime = 600
let expectAgedSession = false
const server = createServer(async (req, res) => {
  function json(data) { res.writeHead(200, {"content-type": "application/json"}); res.end(JSON.stringify(data)) }
  function callback(query, authTime) {
    const code = opaque()
    codes.set(code, {query, authTime})
    const url = new URL(query.redirect_uri)
    url.search = new URLSearchParams({code, state: query.state})
    res.writeHead(302, {location: url.href, "set-cookie": "fixture_auth=" + authTime + "; HttpOnly; SameSite=Lax"})
    res.end()
  }
  try {
    const url = new URL(req.url, issuer)
    if (url.pathname === "/.well-known/openid-configuration") {
      json({issuer, authorization_endpoint: issuer + "/authorize", token_endpoint: issuer + "/token",
        jwks_uri: issuer + "/jwks", response_types_supported: ["code"], subject_types_supported: ["public"],
        id_token_signing_alg_values_supported: ["RS256"], scopes_supported: ["openid", "email", "profile"],
        code_challenge_methods_supported: ["S256"]})
    } else if (url.pathname === "/jwks") {
      json({keys: [jwk]})
    } else if (url.pathname === "/authorize") {
      const q = Object.fromEntries(url.searchParams)
      assert.equal(q.client_id, client)
      assert.equal(q.response_type, "code")
      assert.equal(q.code_challenge_method, "S256")
      assert.ok(q.state && q.nonce && q.code_challenge && !q.request && !q.request_uri)
      trips++
      if (q.redirect_uri === origin + "/auth/oidc_step_up/callback") {
        assert.equal(q.prompt, "login")
        assert.equal(q.acr_values, "urn:fixture:mfa")
        assert.equal(q.max_age, "60")
        if (expectAgedSession) {
          const previous = Number(req.headers.cookie?.match(/fixture_auth=(\d+)/)?.[1])
          assert.ok(previous && previous < now() - 60)
          expectAgedSession = false
        }
        const id = opaque()
        requests.set(id, q)
        res.writeHead(200, {"content-type": "text/html"})
        res.end('<form action="/verify"><input type="hidden" name="id" value="' + id + '"><button id="verify">Complete fixture MFA</button></form>')
      } else {
        assert.equal(q.redirect_uri, origin + "/auth/oidc/callback")
        assert.equal(q.max_age, "7200")
        assert.equal(q.prompt, undefined)
        callback(q, Number(req.headers.cookie?.match(/fixture_auth=(\d+)/)?.[1]) || now())
      }
    } else if (url.pathname === "/verify") {
      const id = url.searchParams.get("id")
      const q = requests.get(id)
      requests.delete(id)
      callback(q, proof === "stale" ? now() - 180 : now())
    } else if (url.pathname === "/token") {
      assert.equal(req.headers.authorization, "Basic " + Buffer.from(client + ":" + secret).toString("base64"))
      let body = ""
      for await (const chunk of req) body += chunk
      const fields = new URLSearchParams(body), code = fields.get("code")
      const {query, authTime} = codes.get(code)
      codes.delete(code)
      assert.equal(fields.get("redirect_uri"), query.redirect_uri)
      assert.equal(createHash("sha256").update(fields.get("code_verifier")).digest("base64url"), query.code_challenge)
      const claims = {iss: issuer, sub: subject, aud: client, iat: now(), exp: now() + lifetime,
        auth_time: authTime, acr: proof === "weak" ? "password" : "urn:fixture:mfa",
        identity_provider: "company", nonce: query.nonce}
      const signed = encode({alg: "RS256", kid: jwk.kid}) + "." + encode(claims)
      json({id_token: signed + "." + sign("RSA-SHA256", Buffer.from(signed), privateKey).toString("base64url"),
        access_token: opaque(), token_type: "Bearer"})
    } else { res.writeHead(404); res.end() }
  } catch {
    res.writeHead(400); res.end()
    process.exitCode = 1
    console.error("Controlled issuer rejected a request shape")
  }
})
await new Promise(resolve => server.listen(0, "127.0.0.1", resolve))
issuer = "http://127.0.0.1:" + server.address().port
const database = "ixway_oidc_browser_" + randomBytes(8).toString("hex")
const env = {...process.env, MIX_TEST_DATABASE_PREFIX: database}
assert.equal(env.MIX_ENV, "test")
const db = action => execFileSync("mix", ["run", "--no-start", "-e",
  "{:ok, _} = Application.ensure_all_started(:postgrex); :ok = Ecto.Adapters.Postgres.storage_" +
    action + "(Application.fetch_env!(:ixway, Ixway.Repo))"], {env, stdio: "inherit"})
let created = false
try {
  db("up")
  created = true
  await withChromeFixture(async ({session: {command}, base, visit, passwordSignIn, fill, click, evaluate,
    until, fixtureFile, password}) => {
    origin = base
    const editor = "/configure/access?tab=security"
    const form = "#setting-security-browser_session_idle_minutes"
    const visible = sel => evaluate("!!document.querySelector(" + JSON.stringify(sel) + ")")
    const wait = sel => until(sel, () => visible(sel))
    const navigate = path => command("Page.navigate", {url: base + path})
    // A page that is still about to navigate itself can supersede this
    // navigation, so callers first wait for the page they expect to settle.
    const clear = async () => {
      await command("Page.navigate", {url: "about:blank"})
      try {
        await until("previous LiveView disconnected", () => evaluate("location.href === 'about:blank'"))
      } catch (error) {
        throw new Error(error.message + " (tab at " + await evaluate("location.href").catch(() => "unknown") + ")")
      }
      await command("Network.clearBrowserCookies")
    }
    const op = async name => {
      await writeFile(fixtureFile + ".next", name)
      await rename(fixtureFile + ".next", fixtureFile + ".command")
      await until("fixture " + name, async () => {
        try { return (await readFile(fixtureFile + ".done", "utf8")) === name }
        catch (error) { if (error.code !== "ENOENT") throw error }
      })
      await rm(fixtureFile + ".done")
    }
    const providerOnly = async () => {
      await visit("/users/log-in")
      assert.ok(await visible("#oidc-login"))
      assert.equal(await visible("#oidc-step-up, #login_form_password, #login_form_magic, a[href*='/log-in/passkey']"), false)
    }
    const stage = async minutes => {
      await wait("[data-phx-main].phx-connected " + form + " select")
      await evaluate(`(() => {
        const input = document.querySelector('${form} select')
        input.value = '${minutes}'
        input.dispatchEvent(new Event('change', {bubbles: true}))
      })()`)
      await click("#review-bar-save")
    }
    const save = async minutes => {
      await stage(minutes)
      await until("review saved", async () => !(await visible("#review-bar-save")))
      await op("saved-" + minutes)
    }
    await visit("/users/log-in")
    assert.ok(await visible("#login_form_magic"))
    await op("local")
    await passwordSignIn()
    await visit("/users/security")
    await command("Network.setCookie", {url: issuer, name: "fixture_auth", value: String(now() - 180)})
    for (const bad of ["stale", "weak"]) {
      proof = bad
      await click("#connect-organization-signin button[type=submit]")
      await click("#verify")
      await wait("#connect-organization-signin")
      await op("local-intact")
    }
    proof = "strong"
    await click("#connect-organization-signin button[type=submit]")
    await click("#verify")
    await wait("button[value=cancel]")
    await command("Page.reload")
    await until("spent enrollment attempt", () => evaluate("document.body.innerText.includes('Sign-in expired')"))
    await op("local-intact")
    await visit("/users/security")
    await click("#connect-organization-signin button[type=submit]")
    await click("#verify")
    await click("button[value=cancel]")
    await wait("#connect-organization-signin")
    await op("local-intact")
    expectAgedSession = true
    await command("Network.setCookie", {url: issuer, name: "fixture_auth", value: String(now() - 180)})
    await click("#connect-organization-signin button[type=submit]")
    await click("#verify")
    assert.equal(expectAgedSession, false)
    await click("button[value=confirm]")
    await until("new provider session", () => evaluate("location.pathname === '/me'"))
    await clear()
    await providerOnly()
    console.log("Chrome confirmed fresh enrollment, stale and weak refusals, cancellation, and the last local conversion.")

    await click("#oidc-login")
    await until("ordinary sign-in", () => evaluate("location.pathname === '/me'"))
    let before = trips
    await visit(editor)
    await save(120)
    assert.equal(trips, before)
    await clear()
    before = trips
    await navigate(editor)
    await click("#oidc-login")
    await click("#verify")
    await save(240)
    assert.equal(trips, before + 1)
    await clear()
    proof = "weak"
    await visit("/users/log-in")
    await click("#oidc-login")
    await until("browsing session", () => evaluate("location.pathname === '/me'"))
    await visit(editor)
    proof = "strong"
    before = trips
    await wait("#verify-access-security")
    assert.ok(await evaluate("document.querySelector('#access-security-verification').innerText.includes('multi-factor')"))
    await click("#verify-access-security")
    await click("#verify")
    await save(30)
    assert.equal(trips, before + 1)
    console.log("Chrome persisted protected edits after ordinary and direct sign-in, and after a targeted step-up.")

    await op("member")
    await clear()
    subject = "member"
    await navigate(editor)
    await click("#oidc-login")
    await click("#verify")
    await until("member landing", () => evaluate("location.origin === " + JSON.stringify(base) + " && !!document.querySelector('[data-phx-main].phx-connected')"))
    assert.equal(await visible(form), false)
    await clear()
    subject = "owner"
    lifetime = 3
    await navigate("/auth/oidc?return_to=/workspace")
    await until("short-lived workspace session", () => evaluate("location.pathname === '/workspace' && !!document.querySelector('[data-phx-main].phx-connected')"))
    await new Promise(resolve => setTimeout(resolve, 4000))
    await navigate(editor)
    await wait("#oidc-login")
    lifetime = 600
    await clear()
    await op("join")
    await visit("/users/log-in")
    assert.ok(await visible("#oidc-login") && await visible("#login_form_password"))
    console.log("Chrome checked permission denial, provider expiry and mixed sign-in choices.")

    await click("#oidc-login")
    await until("company owner sign-in", () => evaluate("location.pathname === '/me' && !!document.querySelector('[data-phx-main].phx-connected')"))
    await clear()
    async function recover() {
      await visit("/users/log-in/recovery")
      await fill("#login_form_password input[type=email]", "recovery@example.invalid")
      await fill("#login_form_password input[type=password]", password)
      await click("#login_form_password button")
      const userStep = Math.floor(Date.now() / 30000)
      const counter = Buffer.alloc(8); counter.writeBigUInt64BE(BigInt(userStep))
      const mac = createHmac("sha1", recoverySecret).update(counter).digest()
      const code = ((mac.readUInt32BE(mac[19] & 15) & 0x7fffffff) % 1000000).toString().padStart(6, "0")
      await fill("#login-mfa-code", code)
      await click("#login-mfa-form button")
      await until("recovery owner session", () => evaluate("location.pathname === '/me'"))
      return userStep
    }
    const last = await recover()
    await op("enforce")
    // Enforcement expires every older interactive session, this recovery
    // owner's included. The open page must be signed out live (by the access
    // change or by its socket's reconnect), and that redirect has to land
    // before clear() navigates, or it supersedes about:blank.
    await until("recovery owner signed out live", () => evaluate(`location.pathname === '/users/log-in' &&
      !!document.querySelector('[data-phx-main].phx-connected')`).catch(() => false))
    await clear()
    await providerOnly()
    // An outage refuses new connections and drops open ones. Waiting for idle
    // keep-alive sockets to drain once held this step for minutes in CI.
    const closed = new Promise(resolve => server.close(resolve))
    server.closeAllConnections()
    await closed
    await op("refresh-discovery")
    if (Math.floor(Date.now()/30000) === last) await new Promise(resolve => setTimeout(resolve, (last + 1)*30000 - Date.now() + 200))
    await recover()
    console.log("Chrome verified independent password and authenticator recovery during an issuer outage.")
  }, {serverScript: "./oidc_browser_server.exs", serverEnv: {MIX_TEST_DATABASE_PREFIX: database, BROWSER_ISSUER: issuer,
    BROWSER_CLIENT_SECRET: secret, BROWSER_RECOVERY_SECRET: recoverySecret.toString("base64")}})
} finally {
  server.close()
  if (created) db("down")
}
