// Browser input is limited to three private loopback origins. The driver reports
// stage names, never URLs, form bodies, OIDC state or SAML messages.
import {readFile, writeFile} from "node:fs/promises"
import {join} from "node:path"
import {createHmac} from "node:crypto"
import {setTimeout as delay} from "node:timers/promises"
import {connectChrome} from "../chrome_session.mjs"

const [directory, profile, stage] = process.argv.slice(2)
const settings = JSON.parse(await readFile(join(directory, "instance.json"), "utf8"))
const app = settings.app, broker = new URL(settings.issuer).origin, idp = settings.idp
const literals = JSON.stringify
async function until(label, predicate) {
  const deadline = Date.now() + 45000
  while (Date.now() < deadline) {
    try {
      const result = await predicate()
      if (result) return result
    } catch {
      // The current document can disappear during an automatic SAML POST.
    }
    await delay(180)
  }
  throw new Error("Timed out at " + label)
}
const port = await until("Chrome startup", async () =>
  (await readFile(join(profile, "DevToolsActivePort"), "utf8")).split("\n")[0])
const {command, evaluate, close} = await connectChrome(port)
async function ready(origin, selector) {
  await until(selector, () => evaluate(
    `location.origin === ${literals(origin)} && !!document.querySelector(${literals(selector)})`))
}
async function submit(origin, selector, values = {}) {
  await ready(origin, selector)
  await evaluate(`(() => {
    if (location.origin !== ${literals(origin)}) throw Error("Unexpected origin");
    const form = document.querySelector(${literals(selector)});
    for (const [name,value] of Object.entries(${literals(values)})) {
      const input = form.elements.namedItem(name);
      input.value = value;
      input.dispatchEvent(new Event("input", {bubbles:true}));
    }
    form.requestSubmit();
  })()`)
}
async function navigate(url) { await command("Page.navigate", {url}) }
async function otp(which, secret) {
  const file = join(directory, which + ".step")
  const old = await readFile(file, "utf8").catch(error => {
    if (error.code === "ENOENT") return "0"
    throw error
  })
  if (Number(old) >= Math.floor(Date.now()/30000)) await delay((Number(old)+1)*30000 - Date.now()+350)
  const step = Math.floor(Date.now()/30000)
  await writeFile(file, String(step))
  const counter = Buffer.alloc(8)
  counter.writeBigUInt64BE(BigInt(step))
  const hash = createHmac("sha1", secret).update(counter).digest()
  return ((hash.readUInt32BE(hash[19] & 15) & 0x7fffffff) % 1_000_000).toString().padStart(6, "0")
}
async function native(which) {
  await navigate(app + (which === "recovery" ? "/users/log-in/recovery" : "/users/log-in") + "?return_to=/users/security")
  await ready(app, "[data-phx-main].phx-connected #login_form_password")
  await submit(app, "#login_form_password", {"user[email]": which+"@example.invalid",
    "user[password]": settings[which+"_password"]})
  const form = 'form:has(input[name="user[totp_code]"])'
  await ready(app, form)
  await submit(app, form, {"user[totp_code]": await otp(which, Buffer.from(settings[which+"_otp"], "hex"))})
  await until("native authenticated landing", () => evaluate(
    `location.origin === ${literals(app)} && ["/me", "/users/security", "/users/settings"].includes(location.pathname)`))
  await navigate(app + "/users/security")
  await ready(app, "#account-security")
}
try {
  if (stage === "recovery") {
    await native("recovery")
  } else if (stage === "denied-local") {
    await navigate(app + "/users/log-in")
    await ready(app, "[data-phx-main].phx-connected #oidc-login")
    if (await evaluate('!!document.querySelector("#login_form_password, #login_form_magic, a[href*=passkey]")'))
      throw Error("Unexpected local sign-in choice")
    await navigate(app + "/users/log-in/recovery")
    await ready(app, "[data-phx-main].phx-connected #recovery-owner-signin")
    if (await evaluate('!!document.querySelector("#login_form_magic")')) throw Error("Unexpected email sign-in form")
    await submit(app, "#login_form_password", {"user[email]":"returning@example.invalid",
      "user[password]":settings.returning_password})
    await until("local account denied", () => evaluate(
      `location.origin === ${literals(app)} && location.pathname === "/users/log-in" &&
       document.body.innerText.includes("Invalid email or password")`))
  } else {
    if (stage === "enroll") {
      await native("owner")
      await submit(app, "#connect-organization-signin")
    } else {
      await navigate(app + "/auth/oidc")
    }
    const member = stage === "member-login"
    await submit(idp, 'form:has(input[name="username"])', {
      username:member ? "colleague" : "operator", password:member ? settings.colleague_password : settings.idp_password})
    if (stage === "reject-key") {
      await until("broker refusal before an OIDC callback", () => evaluate(
        `location.origin === ${literals(broker)} && location.pathname.endsWith("/broker/company/endpoint")
          && !!document.querySelector("#kc-error-message")`))
    } else {
      const factor = 'form:has(input[name="otp"])'
      await ready(broker, factor)
      await submit(broker, factor, {otp: await otp(member ? "member-broker" : "broker", member ? settings.colleague_broker_otp : settings.broker_otp)})
      if (stage === "enroll") {
        const confirm = 'form[action="/auth/enrollment/confirm"] button[value="confirm"]'
        await ready(app, confirm)
        if (!await evaluate(`document.querySelector("main").innerText.includes(${literals(settings.issuer)})`))
          throw new Error("Review omitted the expected issuer")
        await evaluate(`document.querySelector(${literals(confirm)}).click()`)
        await ready(idp, 'form:has(input[name="username"])')
      } else {
        await until("signed-in account", () => evaluate(
          `location.origin === ${literals(app)} && location.pathname === "/me"`))
        await navigate(app + "/users/security")
        await ready(app, "#external-account-settings")
      }
    }
  }
} catch (error) {
  // Keep paths and browser text private. Only these known categories leave the driver.
  const state = await evaluate(`(() => {
    const text = document.body?.innerText || "";
    if (text.includes("Enter a valid authenticator code")) return "local factor refused";
    if (text.includes("Sign in again to request a new verification")) return "local challenge expired";
    if (location.origin === ${literals(app)}) {
      const known = ["/users/log-in", "/users/log-in/authenticator", "/users/security", "/me"];
      return known.find(path => path === location.pathname) || "other Ixway page";
    }
    if (location.origin === ${literals(idp)}) return "company identity provider";
    if (location.origin === ${literals(broker)}) return "broker";
    return "navigation";
  })()`).catch(() => "navigation")
  throw new Error(error.message + " (" + state + ")")
} finally {
  close()
}
