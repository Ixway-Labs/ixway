import assert from "node:assert/strict"
import {test} from "node:test"
import {
  PREFIX,
  applyReturnLink,
  forgetPlaces,
  installReturnLinks,
  keepReturnLink,
  placeFor,
  rememberPlace,
} from "./return_links.js"

// A Storage with the methods the module calls and own enumerable keys, the
// way `Object.keys(sessionStorage)` lists them.
function storage(initial = {}) {
  const s = {}
  Object.defineProperties(s, {
    getItem: {value: key => (Object.hasOwn(s, key) ? s[key] : null)},
    setItem: {value: (key, value) => { s[key] = String(value) }},
    removeItem: {value: key => { delete s[key] }},
  })
  Object.assign(s, initial)
  return s
}

function link(attrs) {
  const attributes = new Map(Object.entries(attrs))
  return {
    tagName: "A",
    hasAttribute: name => attributes.has(name),
    getAttribute: name => (attributes.has(name) ? attributes.get(name) : null),
    setAttribute: (name, value) => attributes.set(name, String(value)),
  }
}

test("a place is recorded per path, with its query", () => {
  const s = storage()
  rememberPlace({pathname: "/sessions", search: "?sort=cost_usd&dir=desc&page=3"}, s)
  assert.equal(placeFor("/sessions", s), "/sessions?sort=cost_usd&dir=desc&page=3")
  assert.equal(placeFor("/requests", s), null)
})

test("the origin link points at the recorded place", () => {
  const s = storage()
  rememberPlace({pathname: "/sessions", search: "?model=gpt&page=2"}, s)
  const a = link({"data-return-to": "/sessions", href: "/sessions?window=week"})
  applyReturnLink(a, s)
  assert.equal(a.getAttribute("href"), "/sessions?model=gpt&page=2")
})

test("with nothing recorded the server's href stands", () => {
  const a = link({"data-return-to": "/sessions", href: "/sessions?window=week"})
  applyReturnLink(a, storage())
  assert.equal(a.getAttribute("href"), "/sessions?window=week")
})

test("a stored value for another path is never followed", () => {
  const s = storage({[PREFIX + "/sessions"]: "/sessions-evil?x=1"})
  assert.equal(placeFor("/sessions", s), null)
  const t = storage({[PREFIX + "/sessions"]: "https://elsewhere.test/sessions"})
  assert.equal(placeFor("/sessions", t), null)
})

test("a patch that redraws the link keeps the recorded place", () => {
  const s = storage()
  rememberPlace({pathname: "/overview", search: "?window=day"}, s)
  const incoming = link({"data-return-to": "/overview", href: "/overview"})
  keepReturnLink(incoming, s)
  assert.equal(incoming.getAttribute("href"), "/overview?window=day")
  const other = link({href: "/x"})
  keepReturnLink(other, s)
  assert.equal(other.getAttribute("href"), "/x")
})

test("blocked storage leaves links alone and throws nothing", () => {
  const broken = {
    getItem() { throw new Error("blocked") },
    setItem() { throw new Error("blocked") },
  }
  rememberPlace({pathname: "/sessions", search: "?page=2"}, broken)
  assert.equal(placeFor("/sessions", broken), null)
  assert.equal(placeFor("/sessions", null), null)
})

test("logout forgets every place and nothing else", () => {
  const s = storage({[PREFIX + "/sessions"]: "/sessions?page=2", "phx:theme": "dark"})
  forgetPlaces(s)
  assert.equal(placeFor("/sessions", s), null)
  assert.equal(s.getItem("phx:theme"), "dark")
})

test("install records the address being left and the one arrived at", () => {
  const s = storage()
  const listeners = {}
  const win = {
    sessionStorage: s,
    location: {pathname: "/sessions", search: "?sort=cost_usd&dir=desc"},
    addEventListener: (name, fn) => { listeners[name] = fn },
  }
  const a = link({"data-return-to": "/sessions", href: "/sessions"})
  const doc = {querySelectorAll: () => [a]}

  installReturnLinks(win, doc)
  win.location = {pathname: "/sessions/abc", search: "?via=sessions"}
  listeners["phx:page-loading-stop"]()

  assert.equal(a.getAttribute("href"), "/sessions?sort=cost_usd&dir=desc")
  assert.equal(placeFor("/sessions/abc", s), "/sessions/abc?via=sessions")
})
