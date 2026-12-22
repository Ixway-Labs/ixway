// The routing flow's model rows are redrawn by the server after each of
// their buttons (Earlier, Later, Remove), which drops the focus. The button
// pressed is focused again once the redraw lands; one now disabled hands it
// to an enabled button of its row, and one gone with its row (Remove) to
// the first enabled button left in the list.

export function refocus(buttons, label) {
  const same = buttons.find(button => button.getAttribute("aria-label") === label)
  if (!same) return buttons.find(button => !button.disabled) ?? null
  if (!same.disabled) return same
  // A row is the Models node's <li>, or a branch's Narabe item.
  const rowOf = button => button.closest?.("li, [data-narabe-item]") ?? null
  const row = rowOf(same)
  if (!row) return null
  return buttons.find(button => !button.disabled && rowOf(button) === row) ?? null
}

// Keeps a keyboard user on the row buttons inside `el` across redraws:
// returns a cleanup. Only a press inside `el` counts, and only while nothing
// else took the focus meanwhile.
export function keepFocus(el, doc = globalThis.document, Observer = globalThis.MutationObserver) {
  if (!doc || typeof Observer !== "function") return () => {}
  let pressed = null
  const onClick = event => {
    const button = event.target.closest?.("button[aria-label]")
    pressed = button ? button.getAttribute("aria-label") : null
  }
  const onAway = event => {
    if (!el.contains(event.target)) pressed = null
  }
  const restore = () => {
    const active = doc.activeElement
    if (!pressed || (active && active !== doc.body)) return
    refocus([...el.querySelectorAll("button")], pressed)?.focus()
  }
  const observer = new Observer(restore)
  observer.observe(el, {childList: true, subtree: true})
  el.addEventListener("click", onClick)
  doc.addEventListener("pointerdown", onAway, true)
  doc.addEventListener("focusin", onAway, true)
  return () => {
    observer.disconnect()
    el.removeEventListener("click", onClick)
    doc.removeEventListener("pointerdown", onAway, true)
    doc.removeEventListener("focusin", onAway, true)
  }
}
