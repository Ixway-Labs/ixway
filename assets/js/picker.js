import {mountErabi} from "erabi"

import {fitMenu, pickerState, writeSelection} from "./picker_state"

let sequence = 0

function enhance(select, host) {
  const id = host.id || `ixway-picker-${++sequence}`
  const messages = JSON.parse(document.body.dataset.pickerMessages || "{}")
  const locale = document.body.dataset.pickerLocale || "en"
  let root, engine, builtConfig, unfit = () => {}
  let active = true
  const invalid = event => { event.preventDefault(); engine.focus() }
  const focusLabel = event => {
    // Prevent a wrapping label from activating the hidden field after a
    // click on Erabi. If native activation did not move focus into the
    // picker, move it explicitly; otherwise preserve Erabi's search input.
    event.preventDefault()
    if (!root.contains(event.target) || !root.contains(document.activeElement)) engine.focus()
  }
  const labels = Array.from(select.labels || [])
  labels.forEach(label => label.addEventListener("click", focusLabel))
  const choose = event => {
    writeSelection(select, event.detail.value)
    if (select.value === "__other__") queueMicrotask(() => select.closest("[data-other-picker]")?.querySelector("[data-picker-other-input]")?.focus())
  }
  select.addEventListener("invalid", invalid)
  const nativeChange = () => engine.set(pickerState(select, root.id).value)
  select.addEventListener("change", nativeChange)
  const form = select.form
  const reset = () => queueMicrotask(() => {
    if (!active) return
    engine.set(pickerState(select, root.id).value)
    update()
  })
  form?.addEventListener("reset", reset)
  function update() {
    if (!active) return
    // A wrapping label also contains the native option texts and our
    // generated UI. Neither belongs in the field's accessible name.
    const label = labels[0]?.cloneNode(true)
    label?.querySelectorAll("select, .ix-native-picker, [data-picker-control], small, [aria-hidden=true]").forEach(node => node.remove())
    const state = pickerState(select, `${id}-engine`, label?.textContent.trim())
    Object.assign(state.config, {messages, locale})
    const {options: _options, ...shape} = state.config
    const configKey = JSON.stringify(shape)
    // Erabi.update refreshes values/options. Its control's ARIA, disabled
    // state and filter input are built once, so changes to those need a new
    // control. Reuse the open picker on ordinary options/value patches.
    if (configKey !== builtConfig) {
      unfit()
      engine?.destroy()
      root?.remove()
      root = document.createElement("div")
      root.id = `${id}-engine`
      root.className = `erabi erabi-${state.config.kind}`
      root.setAttribute("phx-hook", "Erabi")
      root.dataset.config = JSON.stringify(state.config)
      root.dataset.value = JSON.stringify(state.value)
      host.append(root)
      ;[engine] = mountErabi(host)
      unfit = fitMenu(engine.popup)
      // This client-created mount has its lifecycle owned by this bridge,
      // so LiveView must not try to mount a second hook inside it later.
      root.removeAttribute("phx-hook")
      root.addEventListener("erabi:change", choose)
      builtConfig = configKey
    }
    root.dataset.config = JSON.stringify(state.config)
    root.dataset.value = JSON.stringify(state.value)
    engine.update()
    // Erabi ignores an older echo of a choice while a newer one is pending.
    // Keep the submitted field in step with that visible choice, without
    // sending another change event. A dependent field whose options removed
    // the choice must instead accept the server's new default.
    const allowed = new Set(state.config.options.map(option => option.v))
    if (engine.get().some(value => !allowed.has(value))) engine.set(state.value)
    writeSelection(select, engine.get(), false)
    root.querySelector('[role="combobox"]').setAttribute("aria-required", String(select.required))
    select.hidden = true
    select.dataset.ixwayPickerNative = ""
    select.tabIndex = -1
    select.setAttribute("aria-hidden", "true")
    host.hidden = false
  }
  update()
  return {
    update,
    destroy() {
      active = false
      unfit()
      engine.destroy()
      root.removeEventListener("erabi:change", choose)
      select.removeEventListener("invalid", invalid)
      select.removeEventListener("change", nativeChange)
      form?.removeEventListener("reset", reset)
      labels.forEach(label => label.removeEventListener("click", focusLabel))
      // LiveView owns removal of this hook's element. Keep its presentation
      // intact until then: removing the UI or revealing the native field
      // changes the old page's geometry during navigation.
    },
  }
}

export const IxwayPicker = {
  mounted() { this.control = enhance(this.el.querySelector("select"), this.el.querySelector("[data-picker-control]")) },
  updated() { this.control.update() },
  destroyed() { this.control.destroy() },
}
