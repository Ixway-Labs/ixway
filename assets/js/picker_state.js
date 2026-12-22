// Native fields stay owned by LiveView. Only this empty sibling is
// Erabi's: ignoring the select itself would freeze cascading model choices.
// Read the actual native options rather than reinterpreting Phoenix's option
// syntax (keyword lists have a different meaning in Erabi).
export function keepPicker(from, to) {
  if (from.tagName !== "SELECT" || to.tagName !== "SELECT" || !from.hasAttribute("data-ixway-picker-native")) return
  // Keep the native form field server-owned, including new options/values,
  // without revealing it beside the enhanced control during a patch.
  to.hidden = true
  to.tabIndex = -1
  to.setAttribute("aria-hidden", "true")
  to.setAttribute("data-ixway-picker-native", "")
}

// Erabi reserves the empty string for clearing. Its single-choice default
// needs a nonempty value in the menu, while the native form submits "".
const DEFAULT_CHOICE = "__ixway_filter_default__"
const hasOnlyDefault = select =>
  !select.required && select.options.length === 1 && select.options[0].value === ""

export function pickerState(select, id, label) {
  const empty = Array.from(select.options).find(option => option.value === "")
  const onlyDefault = hasOnlyDefault(select)
  const multiple = select.multiple && !onlyDefault
  const options = Array.from(select.options).filter(option => onlyDefault || option.value !== "").map(option => ({
    v: onlyDefault ? DEFAULT_CHOICE : option.value,
    l: option.textContent.trim(),
    h: option.dataset?.hint || option.title || undefined,
    g: option.parentElement?.tagName === "OPTGROUP" ? option.parentElement.label : undefined,
    d: option.disabled || option.parentElement?.disabled || false,
  }))
  return {
    config: {
      v: 1, id, kind: multiple ? "multi_select" : "select", multiple,
      options, filter: options.length >= 10, rules: {required: select.required},
      disabled: select.matches(":disabled"), clearable: !!empty && !onlyDefault && !select.required,
      placeholder: empty?.textContent.trim(),
      labelId: select.getAttribute("aria-labelledby") || undefined,
      label: select.getAttribute("aria-label") || label || select.title || select.name,
      describedBy: select.getAttribute("aria-describedby"),
      invalid: select.getAttribute("aria-invalid") === "true" || select.classList.contains("select-error"),
    },
    value: onlyDefault ? [DEFAULT_CHOICE] : Array.from(select.selectedOptions, option => option.value).filter(Boolean),
  }
}

export function writeSelection(select, values, notify = true) {
  const chosen = new Set(hasOnlyDefault(select) ? [""] : values)
  for (const option of select.options) option.selected = chosen.has(option.value) || (values.length === 0 && option.value === "")
  if (notify) {
    select.dispatchEvent(new Event("input", {bubbles: true}))
    select.dispatchEvent(new Event("change", {bubbles: true}))
  }
}

// Erabi sizes its popup to the field it opens from (at least 224px), so a
// narrow filter field cut every option label and definition to a few
// letters. The menu is instead as wide as its widest option, never
// narrower than the field, at most MENU_MAX, and always inside the viewport
// with Erabi's own 8px gutter.
export const MENU_GUTTER = 8
export const MENU_MIN = 224
export const MENU_MAX = 448

export function menuBox({anchor, viewport, natural, rtl = false}) {
  const room = Math.max(0, viewport - MENU_GUTTER * 2)
  const floor = Math.min(Math.max(anchor.width, MENU_MIN), room)
  const ceiling = Math.max(floor, Math.min(MENU_MAX, room))
  const width = Math.round(Math.min(Math.max(natural, floor), ceiling))
  const start = rtl ? anchor.right - width : anchor.left
  const left = Math.round(Math.max(MENU_GUTTER, Math.min(start, viewport - width - MENU_GUTTER)))
  return {width, left}
}

// A label or definition the menu still has to clamp keeps its whole text
// as a tooltip; one that fits carries none.
export function titleClipped(nodes) {
  for (const node of nodes) {
    const clipped = node.scrollHeight > node.clientHeight + 1 || node.scrollWidth > node.clientWidth + 1
    if (clipped) node.setAttribute("title", node.textContent.trim())
    else node.removeAttribute("title")
  }
}

const CLAMPABLE = ".erabi-option > .erabi-label, .erabi-option > .erabi-hint"

// Wrap Erabi's own placement: it still chooses the side, height and sheet;
// this widens the floating menu to its content and re-clamps it on screen.
// The width only grows while the menu is open, so typing a search does not
// make it jump narrower under the pointer. Returns a cleanup function.
export function fitMenu(popup, env = globalThis) {
  if (!popup || typeof popup.place !== "function" || typeof popup.hide !== "function") return () => {}
  const place = popup.place.bind(popup)
  const hide = popup.hide.bind(popup)
  let widest = 0
  const titles = () => titleClipped(popup.el.querySelectorAll(CLAMPABLE))
  popup.place = () => {
    place()
    if (!popup.open || popup.sheet) return
    const style = popup.el.style
    style.width = "max-content"
    widest = Math.max(widest, Math.ceil(popup.el.getBoundingClientRect().width))
    const {width, left} = menuBox({
      anchor: popup.anchor.getBoundingClientRect(),
      viewport: env.document.documentElement.clientWidth,
      natural: widest,
      rtl: env.getComputedStyle(popup.anchor).direction === "rtl",
    })
    style.width = `${width}px`
    style.left = `${left}px`
    titles()
  }
  popup.hide = () => {
    widest = 0
    hide()
  }
  // Erabi redraws rows on hover, keys and scrolling without placing again.
  const observer = env.MutationObserver ? new env.MutationObserver(() => popup.open && titles()) : null
  observer?.observe(popup.el, {childList: true, subtree: true})
  return () => {
    observer?.disconnect()
    delete popup.place
    delete popup.hide
  }
}
