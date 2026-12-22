import test from "node:test"
import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
const source = readFileSync(new URL("./platform_usage.js", import.meta.url), "utf8")
const {installPlatformUsage} = await import(`data:text/javascript;base64,${Buffer.from(source).toString("base64")}`)

function fixture({enabled = true, optOut = false, navigator = {}} = {}) {
  const listeners = new Map(), requests = []
  const main = {dataset: {analyticsFeature: "sessions", analyticsEnabled: String(enabled), analyticsOptOut: String(optOut)}}
  const window = {location: {pathname: "/sessions/private-id", search: "?spec=private&token=secret"},
    addEventListener: (event, fn) => listeners.set(event, fn)}
  const document = {querySelector: selector => selector === "#main-content" ? main : {content: "csrf-only"}}
  installPlatformUsage({window, document, navigator, fetch: (url, options) => {
    requests.push({url, options}); return Promise.resolve({status: 204})
  }})
  return {main, window, requests, stop: () => listeners.get("phx:page-loading-stop")(),
    policy: enabled => listeners.get("phx:platform_usage_policy")({detail: {enabled}})}
}

test("only the canonical feature leaves the browser", () => {
  const f = fixture()
  assert.equal(f.requests.length, 1)
  assert.equal(f.requests[0].url, "/platform-usage/events")
  assert.deepEqual(JSON.parse(f.requests[0].options.body), {feature: "sessions"})
  assert.equal(f.requests[0].options.referrerPolicy, "no-referrer")
  assert.doesNotMatch(JSON.stringify(f.requests), /private-id|secret|spec=/)
})
test("form stops, patches and reconnect stops do not duplicate a page view", () => {
  const f = fixture()
  f.stop(); f.stop(); f.stop()
  assert.equal(f.requests.length, 1)
  f.window.location.pathname = "/sessions/another-private-id"
  f.stop()
  assert.equal(f.requests.length, 2)
  f.window.location.search = "?query=another-secret"
  f.stop()
  assert.equal(f.requests.length, 2)
})
test("navigation away and back measures the new visit", () => {
  const f = fixture()
  f.main.dataset.analyticsFeature = "spend"; f.window.location.pathname = "/spend"; f.stop()
  f.main.dataset.analyticsFeature = "sessions"; f.window.location.pathname = "/sessions/private-id"; f.stop()
  assert.equal(f.requests.length, 3)
})
test("disabled collection, account exclusion, DNT and GPC produce no tracking requests", () => {
  for (const options of [{enabled: false}, {optOut: true}, {navigator: {doNotTrack: "1"}}, {navigator: {globalPrivacyControl: true}}]) {
    const f = fixture(options); f.stop(); assert.equal(f.requests.length, 0)
  }
})
test("live consent withdrawal fences later visits and re-enabling starts a new period", () => {
  const f = fixture({enabled: false})
  f.policy(true); assert.equal(f.requests.length, 1)
  f.policy(false); f.window.location.pathname = "/sessions/new-id"; f.stop()
  assert.equal(f.requests.length, 1)
  f.policy(true); assert.equal(f.requests.length, 2)
})
