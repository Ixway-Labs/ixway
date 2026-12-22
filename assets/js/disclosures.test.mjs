import assert from "node:assert/strict"
import {test} from "node:test"
import {installDisclosures, keepDisclosure, rememberDisclosure} from "./disclosures.js"

// Just enough of an element for the callbacks: attributes, and the `open`
// property reflecting its attribute the way HTMLDetailsElement's does.
function element(tagName, attrs = {}) {
  const attributes = new Map(Object.entries(attrs))
  return {
    tagName,
    attributes,
    hasAttribute: name => attributes.has(name),
    getAttribute: name => (attributes.has(name) ? attributes.get(name) : null),
    setAttribute: (name, value) => attributes.set(name, String(value)),
    get open() { return attributes.has("open") },
    set open(value) { value ? attributes.set("open", "") : attributes.delete("open") },
  }
}

// What the template rendered this time.
const render = (attrs = {}) => element("DETAILS", attrs)

// One morph of `from` towards `to`, as LiveView's morphdom does it: the
// callback runs first, then `from` takes exactly `to`'s attributes.
function patch(from, to) {
  keepDisclosure(from, to)
  from.attributes.clear()
  for (const [name, value] of to.attributes) from.attributes.set(name, value)
  return from
}

// A disclosure rendered with the page and through its join patch.
function mounted(attrs = {}) {
  return patch(render(attrs), render(attrs))
}

test("a disclosure the reader opened stays open through every patch", () => {
  const live = mounted()
  live.open = true
  for (let i = 0; i < 3; i++) patch(live, render())
  assert.equal(live.open, true)
})

test("a disclosure the reader closed stays closed though the template renders it open", () => {
  const live = mounted({open: ""})
  live.open = false
  patch(live, render({open: ""}))
  assert.equal(live.open, false)
})

test("the template opens a disclosure when its open changes", () => {
  const live = mounted()
  patch(live, render({open: ""}))
  assert.equal(live.open, true)

  // and the reader can close it again while the template keeps saying open
  live.open = false
  patch(live, render({open: ""}))
  assert.equal(live.open, false)
})

test("the template cannot close a disclosure the reader has open", () => {
  // open={field != ""}: the reader empties the field they are typing in
  const live = mounted({open: ""})
  patch(live, render())
  assert.equal(live.open, true)
})

test("a new open key asks again for a disclosure the template already renders open", () => {
  const live = mounted({open: "", "data-open-key": "account-a"})
  live.open = false
  patch(live, render({open: "", "data-open-key": "account-a"}))
  assert.equal(live.open, false)

  patch(live, render({open: "", "data-open-key": "account-b"}))
  assert.equal(live.open, true)
})

test("the reader's state survives a patch applied to a locked form's clone", () => {
  const live = mounted()
  live.open = true

  // The change event locks the form; the reply's patch goes to a clone...
  const clone = patch(render(Object.fromEntries(live.attributes)), render())
  assert.equal(clone.open, true)
  // ...and the clone is morphed back over the live element.
  patch(live, clone)
  assert.equal(live.open, true)

  patch(live, render())
  assert.equal(live.open, true)
})

test("a template's request to open made while a form was locked reaches the live element", () => {
  const live = mounted()
  const clone = patch(render(Object.fromEntries(live.attributes)), render({open: ""}))
  patch(live, clone)
  assert.equal(live.open, true)

  // Recorded as the template's latest word, so it is not asked again.
  live.open = false
  patch(live, render({open: ""}))
  assert.equal(live.open, false)
})

test("a reader's toggle during a locked form's round trip is not undone by the clone", () => {
  const live = mounted()
  const clone = patch(render(Object.fromEntries(live.attributes)), render())
  live.open = true
  patch(live, clone)
  assert.equal(live.open, true)
})

test("a disclosure inserted by a patch remembers what it was rendered with", () => {
  const live = render({open: ""})
  rememberDisclosure(live)
  live.open = false
  patch(live, render({open: ""}))
  assert.equal(live.open, false)
})

test("other elements are left to LiveView", () => {
  const from = element("DIALOG", {open: ""})
  const to = element("DIALOG")
  keepDisclosure(from, to)
  rememberDisclosure(to)
  assert.deepEqual([...to.attributes], [])
})

test("space disclosures retain one expanded section across navigation and allow all closed", () => {
  let toggle
  const group = {"data-disclosure-group": "reader-a"}
  const org = element("DETAILS", {...group, "data-disclosure-key": "reader-a:org", open: ""})
  const gateway = element("DETAILS", {...group, "data-disclosure-key": "reader-a:gateway"})
  installDisclosures({querySelectorAll: () => [org, gateway], addEventListener: (_name, fn) => { toggle = fn }})
  // Native details with the same name close the previous section.
  org.open = false
  gateway.open = true
  toggle({target: gateway})
  const nextOrg = element("DETAILS", {...group, "data-disclosure-key": "reader-a:org", open: ""})
  const nextGateway = element("DETAILS", {...group, "data-disclosure-key": "reader-a:gateway"})
  rememberDisclosure(nextOrg)
  rememberDisclosure(nextGateway)
  assert.equal(nextOrg.open, false)
  assert.equal(nextGateway.open, true)
  gateway.open = false
  toggle({target: gateway})
  const closed = element("DETAILS", {...group, "data-disclosure-key": "reader-a:gateway", open: ""})
  rememberDisclosure(closed)
  assert.equal(closed.open, false)
  const otherReader = element("DETAILS", {"data-disclosure-group": "reader-b", "data-disclosure-key": "reader-b:gateway"})
  rememberDisclosure(otherReader)
  assert.equal(otherReader.open, false)
})

test("switching to All Spaces opens the current space over a previously expanded section", () => {
  const group = "sidebar:mode-switch"
  const section = (space, attrs = {}) => render({
    "data-disclosure-group": group, "data-disclosure-key": `${group}:${space}`, ...attrs,
  })
  const handlers = new Map()
  const gateway = section("gateway", {open: ""})
  installDisclosures({
    querySelectorAll: () => [gateway],
    addEventListener: (name, handler) => handlers.set(name, handler),
  })
  handlers.get("submit")({
    target: {id: "sidebar-mode-form", dataset: {disclosureGroup: group, currentSpace: "me"}},
    submitter: {value: "all"},
  })
  const nextGateway = section("gateway")
  const personal = section("me")
  rememberDisclosure(nextGateway)
  rememberDisclosure(personal)
  assert.equal(nextGateway.open, false)
  assert.equal(personal.open, true)
})

test("a direct document load opens the destination space over the remembered one", () => {
  const group = "sidebar:deep-link"
  const section = (space, current) => render({
    "data-disclosure-group": group, "data-disclosure-key": group + ":" + space,
    ...(current ? {open: "", "data-route-disclosure": ""} : {}),
  })
  const mount = sections => installDisclosures({querySelectorAll: () => sections, addEventListener() {}})
  mount([section("me", true), section("gateway", false)])
  const gateway = section("gateway", true), me = section("me", false)
  mount([me, gateway])
  assert.equal(gateway.open, true)
  assert.equal(me.open, false)
})

test("entering a space through LiveView selects it once and keeps manual changes on that page", () => {
  const sections = ["me", "gateway"].map(space => render({
    "data-disclosure-group": "sidebar:live",
    "data-disclosure-key": "sidebar:live:" + space,
  }))
  const [me, gateway] = sections
  me.setAttribute("data-route-disclosure", "")
  let navigated
  installDisclosures({
    querySelectorAll: () => sections,
    addEventListener() {},
    defaultView: {addEventListener: (_event, fn) => { navigated = fn }},
  })
  assert.equal(me.open, true)
  me.attributes.delete("data-route-disclosure")
  me.open = false
  gateway.setAttribute("data-route-disclosure", "")
  navigated()
  assert.equal(gateway.open, true)
  gateway.open = false
  navigated()
  assert.equal(gateway.open, false)
})
