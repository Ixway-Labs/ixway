import {test} from "node:test"
import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {fitMenu, keepPicker, MENU_MAX, menuBox, pickerState, titleClipped, writeSelection} from "./picker_state.js"

const option = (value, textContent, more = {}) => ({value, textContent, disabled: false, parentElement: {tagName: "SELECT"}, ...more})
const select = (options, more = {}) => ({
  options, selectedOptions: [options[0]], multiple: false, required: false,
  name: "model", title: "Model", labels: [], matches: () => false,
  getAttribute: () => null, classList: {contains: () => false}, ...more,
})

test("LiveView keeps the enhanced field hidden while admitting new native options", () => {
  const options = [option("b", "New model")]
  const attrs = new Map()
  const incoming = {tagName: "SELECT", options, hidden: false, tabIndex: 0, setAttribute: (name, value) => attrs.set(name, value)}
  keepPicker({tagName: "SELECT", hasAttribute: name => name === "data-ixway-picker-native"}, incoming)
  assert.equal(incoming.hidden, true)
  assert.equal(incoming.tabIndex, -1)
  assert.equal(attrs.get("aria-hidden"), "true")
  assert.ok(attrs.has("data-ixway-picker-native"))
  assert.equal(incoming.options, options, "option updates remain owned by LiveView")
  const fallback = {tagName: "SELECT", hidden: false}
  keepPicker({tagName: "SELECT", hasAttribute: () => false}, fallback)
  assert.equal(fallback.hidden, false, "unenhanced selects keep their native UI")
})

test("reads the browser's selected default and refuses an invented empty choice", () => {
  const state = pickerState(select([option("a", "Model A"), option("b", "Model B")]), "models")
  assert.deepEqual(state.value, ["a"])
  assert.equal(state.config.clearable, false)
  assert.deepEqual(state.config.options.map(option => option.v), ["a", "b"])
})

test("keeps an explicit empty choice, groups and disabled options", () => {
  const state = pickerState(select([
    option("", "No preference"),
    option("a", "Model A", {parentElement: {tagName: "OPTGROUP", label: "Provider", disabled: true}}),
  ]), "models")
  assert.deepEqual(state.value, [])
  assert.equal(state.config.placeholder, "No preference")
  assert.equal(state.config.clearable, true)
  assert.equal(state.config.options[0].g, "Provider")
  assert.equal(state.config.options[0].d, true)
})

test("a filter with only its default offers that same choice as selected", () => {
  for (const multiple of [false, true]) {
    const state = pickerState(select([option("", "Any")], {multiple}), "units")
    const [choice] = state.config.options
    assert.ok(choice.v)
    assert.equal(choice.l, "Any")
    assert.deepEqual(state.value, [choice.v])
    const native = select([option("", "Any")], {multiple})
    writeSelection(native, state.value, false)
    assert.equal(native.options[0].selected, true)
    assert.equal(native.options[0].value, "")
    assert.equal(state.config.clearable, false)
  }
})

test("required, disabled, errors and descriptions reach the visible picker", () => {
  const state = pickerState(select([option("", "Choose")], {
    required: true, matches: () => true,
    getAttribute: name => ({"aria-labelledby": "model-label", "aria-describedby": "model-error", "aria-invalid": "true"}[name] || null),
  }), "models")
  assert.equal(state.config.rules.required, true)
  assert.equal(state.config.clearable, false)
  assert.equal(state.config.disabled, true)
  assert.equal(state.config.invalid, true)
  assert.equal(state.config.labelId, "model-label")
  assert.equal(state.config.describedBy, "model-error")
})

test("multiple choices and clearing notify the original form through its native field", () => {
  const options = [option("a", "A"), option("b", "B")]
  const events = []
  const field = select(options, {multiple: true, dispatchEvent: event => events.push([event.type, event.bubbles])})
  writeSelection(field, ["b"])
  assert.deepEqual(options.map(option => option.selected), [false, true])
  assert.deepEqual(events, [["input", true], ["change", true]])
  writeSelection(field, [])
  assert.deepEqual(options.map(option => option.selected), [false, false])
  events.length = 0
  writeSelection(field, ["a"], false)
  assert.deepEqual(options.map(option => option.selected), [true, false])
  assert.deepEqual(events, [], "reconciling a server patch cannot send another form change")
})

// An option menu as wide as its field cuts "One-shot" to "On…" and every
// definition mid-word.
const LONG_LABEL = "Pipeline run across every repository in the organization"
const LONG_HINT = "mechanical repetition of one task shape, run unattended over many sessions and repositories"

const node = (text, {fits = true} = {}) => {
  const attrs = new Map()
  return {
    textContent: text, clientWidth: 200, clientHeight: 32,
    scrollWidth: fits ? 200 : 900, scrollHeight: fits ? 32 : 64,
    setAttribute: (name, value) => attrs.set(name, value),
    removeAttribute: name => attrs.delete(name),
    get title() { return attrs.get("title") },
  }
}

const fakePopup = ({anchor, natural, rows = []}) => ({
  open: true, sheet: false,
  anchor: {getBoundingClientRect: () => anchor},
  el: {
    style: {},
    getBoundingClientRect() { return {width: this.style.width === "max-content" ? natural : parseFloat(this.style.width)} },
    querySelectorAll: () => rows,
  },
  // Erabi's own placement: the field's width, at least 224px.
  place() { this.el.style.width = `${Math.max(anchor.width, 224)}px`; this.el.style.left = `${anchor.left}px` },
  hide() { this.open = false },
})

const env = viewport => ({document: {documentElement: {clientWidth: viewport}}, getComputedStyle: () => ({direction: "ltr"})})

test("a menu of long labels and definitions grows past its narrow field, up to the cap", () => {
  const rows = [node(LONG_LABEL), node(LONG_HINT, {fits: false})]
  const popup = fakePopup({anchor: {left: 265, right: 450, width: 185}, natural: 720, rows})
  const restore = fitMenu(popup, env(1280))
  popup.place()
  assert.equal(popup.el.style.width, `${MENU_MAX}px`)
  assert.equal(popup.el.style.left, "265px", "opens under its field while it fits")
  assert.equal(rows[0].title, undefined, "a label that fits carries no tooltip")
  assert.equal(rows[1].title, LONG_HINT, "a clamped definition keeps its whole text as a tooltip")
  restore()
  assert.equal(Object.hasOwn(popup, "place"), false, "cleanup returns placement to Erabi")
})

test("a short menu stays as wide as its field, and never narrower", () => {
  assert.deepEqual(menuBox({anchor: {left: 40, right: 340, width: 300}, viewport: 1280, natural: 180}), {width: 300, left: 40})
  assert.deepEqual(menuBox({anchor: {left: 40, right: 140, width: 100}, viewport: 1280, natural: 120}), {width: 224, left: 40})
  assert.deepEqual(menuBox({anchor: {left: 0, right: 600, width: 600}, viewport: 1280, natural: 900}), {width: 600, left: 8})
})

test("a widened menu stays on screen at the right edge and on a phone", () => {
  assert.deepEqual(menuBox({anchor: {left: 1054, right: 1239, width: 185}, viewport: 1280, natural: 700}), {width: MENU_MAX, left: 1280 - MENU_MAX - 8})
  assert.deepEqual(menuBox({anchor: {left: 33, right: 357, width: 324}, viewport: 390, natural: 700}), {width: 374, left: 8})
  assert.deepEqual(menuBox({anchor: {left: 900, right: 1000, width: 100}, viewport: 1280, natural: 400, rtl: true}), {width: 400, left: 600})
})

test("the menu does not narrow while a search filters it, and resets when closed", () => {
  const popup = fakePopup({anchor: {left: 10, right: 200, width: 190}, natural: 400})
  fitMenu(popup, env(1280))
  popup.place()
  assert.equal(popup.el.style.width, "400px")
  popup.el.getBoundingClientRect = function () { return {width: this.style.width === "max-content" ? 250 : parseFloat(this.style.width)} }
  popup.place()
  assert.equal(popup.el.style.width, "400px")
  popup.hide()
  popup.open = true
  popup.place()
  assert.equal(popup.el.style.width, "250px")
})

test("a bottom sheet and an unknown Erabi keep Erabi's own sizing", () => {
  const popup = {...fakePopup({anchor: {left: 0, right: 390, width: 390}, natural: 900}), sheet: true}
  fitMenu(popup, env(390))
  popup.place()
  assert.equal(popup.el.style.width, "390px")
  assert.doesNotThrow(() => fitMenu({}, env(390))())
})

test("titleClipped clears a tooltip once the text fits again", () => {
  const hint = node(LONG_HINT, {fits: false})
  titleClipped([hint])
  assert.equal(hint.title, LONG_HINT)
  hint.scrollHeight = 32
  hint.scrollWidth = 200
  titleClipped([hint])
  assert.equal(hint.title, undefined)
})

test("option labels show in full and definitions wrap to two lines under them", () => {
  const css = readFileSync(new URL("../css/ui_engines.css", import.meta.url), "utf8")
  const rule = selector => css.match(new RegExp(`${selector}\\s*\\{([^}]*)\\}`))?.[1] ?? ""
  const label = rule("\\.erabi-rows:not\\(\\.erabi-virtual\\) > \\.erabi-option > \\.erabi-label")
  assert.match(label, /white-space: normal/)
  const hint = rule("\\.erabi-tick\\)\\)\\) > \\.erabi-hint")
  assert.match(hint, /white-space: normal/)
  assert.match(hint, /-webkit-line-clamp: 2/)
  assert.match(hint, /grid-area: hint/)
  assert.match(css, /\.erabi-popup:not\(\.erabi-sheet\) \{ max-width: calc\(100vw - 16px\); \}/)
})
