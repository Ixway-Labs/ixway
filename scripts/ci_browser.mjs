// Run a headless Chrome journey against an isolated MIX_ENV=test installation.
import assert from "node:assert/strict"
import {exerciseAccountOperations} from "./browser_account_operations.mjs"
import {exerciseBillOfMaterials} from "./browser_aibom.mjs"
import {exerciseFilters} from "./browser_filters.mjs"
import {exerciseIntelligence} from "./browser_intelligence.mjs"
import {exerciseMCP} from "./browser_mcp.mjs"
import {exerciseNews} from "./browser_news.mjs"
import {exercisePricingPolicy} from "./browser_pricing_policy.mjs"
import {exerciseSessionDetail} from "./browser_session_detail.mjs"
import {withChromeFixture} from "./chrome_fixture.mjs"

await withChromeFixture(async ({session: {command}, base, visit, fill, click, evaluate, until, fixtures, password, passwordSignIn}) => {
  await command("Page.navigate", {url: base + "/"})
  await until("redirect to login", () => evaluate(
    "location.pathname === '/users/log-in' && !!document.querySelector('#login_form_magic input[type=email]')"))
  await evaluate("document.querySelector('#login_form_magic input[type=email]').focus()")
  await command("Input.insertText", {text: "invalid"})
  assert.equal(await evaluate("document.querySelector('#login_form_magic input[type=email]').validity.typeMismatch"), true)
  await evaluate("document.querySelector('a[href=\"/users/register\"]').click()")
  await until("registration form", () => evaluate(
    "location.pathname === '/users/register' && !!document.querySelector('form input[type=email]')"))
  console.log("Chrome verified anonymous redirect, email validation and registration navigation.")

  // AGPL-3.0 section 13: a visible Source link on the sign-in page and in the signed-in shell.
  // The test runtime sweeps IXWAY_* variables, so no commit is recorded and it opens the repository.
  const sourceLink = scope => evaluate(`(() => {
    const link = document.querySelector(${JSON.stringify(scope + " a#source-link")})
    if (!link) return null
    link.scrollIntoView({behavior: "instant", block: "end"})
    const box = link.getBoundingClientRect()
    return {href: link.href, text: link.textContent.trim(),
            visible: document.elementFromPoint(box.x + box.width / 2, box.y + box.height / 2)?.closest("a#source-link") === link}
  })()`)
  const repository = {href: "https://github.com/Ixway-Labs/ixway", text: "Source", visible: true}
  await visit("/users/log-in")
  assert.deepEqual(await sourceLink("body"), repository)

  await command("WebAuthn.enable")
  const {authenticatorId} = await command("WebAuthn.addVirtualAuthenticator", {options: {
    protocol: "ctap2", transport: "internal", hasResidentKey: true, hasUserVerification: true,
    isUserVerified: true, automaticPresenceSimulation: true
  }})
  await passwordSignIn()
  await command("Emulation.setDeviceMetricsOverride", {width: 1280, height: 800, deviceScaleFactor: 1, mobile: false})
  await visit("/me")
  assert.deepEqual(await sourceLink("#dashboard-navigation"), repository)
  await command("Emulation.clearDeviceMetricsOverride")
  console.log("Chrome verified the Source link on the sign-in page and in the signed-in sidebar.")
  await visit("/me")
  await evaluate(`(() => {
    window.browserActivityFrames = []
    const send = WebSocket.prototype.send
    WebSocket.prototype.send = function (frame) {
      if (typeof frame === "string" && frame.includes('"browser_activity"')) {
        window.browserActivityFrames.push(JSON.parse(frame))
      }
      return send.call(this, frame)
    }
    document.body.dispatchEvent(new MouseEvent("click", {bubbles: true}))
    window.dispatchEvent(new Event("focus"))
  })()`)
  assert.deepEqual(await evaluate("window.browserActivityFrames"), [])
  for (let press = 0; press < 2; press++) {
    await command("Input.dispatchKeyEvent", {type: "keyDown", key: "Tab", code: "Tab", windowsVirtualKeyCode: 9})
    await command("Input.dispatchKeyEvent", {type: "keyUp", key: "Tab", code: "Tab", windowsVirtualKeyCode: 9})
  }
  await until("one foreground browser activity frame", () => evaluate("window.browserActivityFrames.length === 1"))
  const activity = await evaluate("window.browserActivityFrames[0][4]")
  assert.equal(activity.type, "hook")
  assert.equal(activity.event, "browser_activity")
  assert.deepEqual(activity.value, {})
  assert.ok(activity.cid === null || activity.cid === undefined)
  console.log("Chrome verified trusted foreground input sends one data-free browser activity event.")
  await visit("/me/jobs/cloud-agent")
  await evaluate(`(() => {
    const input = document.querySelector('#cloud-agent-connection select[name="connection[project_id]"]')
    input.value = ${JSON.stringify(fixtures.cloudAgentProject)}
    input.dispatchEvent(new Event("change", {bubbles: true}))
  })()`)
  await fill('[name="connection[repository]"]', "https://github.com/fixture/sandbox")
  await fill('[name="connection[starting_ref]"]', "a".repeat(40))
  await fill('[name="connection[model]"]', "fixture-model")
  await fill('[name="connection[credential]"]', "browser-user-key-fixture")
  await click('input[type="checkbox"][name="connection[approved]"]')
  await click("#cloud-agent-connection button")
  await until("verified cloud agent", () => evaluate("!!document.querySelector('[id^=cloud-agent-submit-]')"))
  assert.equal(await evaluate("document.body.innerText.includes('browser-user-key-fixture')"), false)
  await fill('[name="run[prompt]"]', "Write a disposable marker")
  await click('input[type="checkbox"][name="run[approved]"]')
  await click("[id^=cloud-agent-submit-] button")
  await until("queued cloud agent", () => evaluate("document.querySelector('#cloud-agent-runs').innerText.includes('Pending')"))
  await visit("/me/jobs/cloud-agent")
  await click('#cloud-agent-runs button[phx-click="cancel"]')
  await until("cancelled cloud agent", () => evaluate("document.querySelector('#cloud-agent-runs').innerText.includes('Cancelled')"))
  await click("#theme-system")
  await command("Emulation.setDeviceMetricsOverride", {width: 390, height: 844, deviceScaleFactor: 1, mobile: true})
  for (const theme of ["dark", "light"]) {
    await command("Emulation.setEmulatedMedia", {features: [{name: "prefers-color-scheme", value: theme}]})
    await until(theme + " cloud agent", () => evaluate(`document.documentElement.dataset.theme === "${theme}"`))
    assert.equal(await evaluate("document.documentElement.scrollWidth <= innerWidth"), true)
  }
  await command("Emulation.clearDeviceMetricsOverride")
  await command("Emulation.setEmulatedMedia", {features: []})
  console.log("Chrome verified cloud account setup, explicit submission approval, reconnect and queued cancellation.")
  await exerciseAccountOperations({visit, fill, click, evaluate, until}, fixtures)
  await exerciseFilters({visit, click, evaluate, until, command})
  await exerciseSessionDetail({visit, evaluate, until, command}, fixtures.detailSession)
  await exerciseBillOfMaterials({visit, click, evaluate, until, command})
  await exerciseMCP({visit, click, evaluate, until, command})
  await exerciseIntelligence({visit, fill, click, evaluate, until, command}, fixtures.checkKeyState)
  await exerciseNews({visit, fill, click, evaluate, until})
  await exercisePricingPolicy({visit, click, evaluate, until})
  await visit("/users/security/passkeys")
  await fill("#prepare-passkey [name=name]", "Chrome test device")
  await fill("#prepare-passkey [name=password]", password)
  await click("#prepare-passkey button")
  await click("#register-passkey")
  await until("registered passkey", () => evaluate("!!document.querySelector('form[id^=remove-passkey-]')"))
  assert.equal((await command("WebAuthn.getCredentials", {authenticatorId})).credentials.length, 1)

  await command("Network.clearBrowserCookies")
  await visit("/users/log-in/passkey")
  await click("#authenticate-passkey")
  await until("passkey sign-in", () => evaluate("!location.pathname.startsWith('/users/log-in')"))
  await visit("/users/settings")

  await command("Network.clearBrowserCookies")
  await passwordSignIn()
  await visit("/users/security/passkeys")
  await fill("form[id^=remove-passkey-] input[type=password]", password)
  await click("form[id^=remove-passkey-] button")
  await until("last passkey removed", () => evaluate(
    "document.body.innerText.includes('You have no registered passkeys.')"))
  console.log("Chrome registered and used a discoverable passkey, then removed it using password recovery.")
})
