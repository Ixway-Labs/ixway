// Everything that floats over the page and must never be clipped: a row's ⋯
// menu, an (i)'s definition, a term's or figure's hover tip (`data-tip`) and
// a `<details class="dropdown">` menu. The chart readouts (`flame_tip.js`)
// share the top layer through `reveal` and `conceal`.
//
// A table scrolls sideways inside `overflow-x-auto` and a panel clips its
// corners, so anything absolutely positioned inside either is cut off at the
// edge. These popovers use the native Popover API instead, which renders them
// in the top layer above every ancestor's overflow and stacking context. The
// top layer has no notion of "next to the button", so this file places each
// one against its button when it opens, and again on scroll or resize while
// it stays open.
//
// An (i) is `popover="manual"`: it opens on hover, focus or a tap and closes
// when the pointer and focus have both left it, on Escape, or on a tap
// elsewhere. A short delay lets the pointer cross the gap to the popover,
// which still counts as inside the (i) because its events bubble through it.
//
// The browser already gives a `popover="auto"` menu its button (`popovertarget`
// opens and closes it, Enter and Space included), Escape, light dismiss on an
// outside click, and focus back on the button when it closes with focus
// inside. What is added here: the placement, focus on the first item when it
// opens, the arrow keys between items, closing once an item runs, and Tab
// leaving the menu as it would leave a native one.
//
// A `data-tip` is the short text on a dotted term or a compact figure. It was
// daisyUI's `tooltip`, a CSS pseudo-element drawn inside the element, so every
// panel, table and scroller that clips its overflow cut it off. Now one shared
// `role="tooltip"` element in the top layer shows the text of whichever term
// the pointer rests on (after a delay, so reading down a column does not set
// off a chain of popups), the keyboard focuses, or a finger taps. Each term
// still carries its own accessible description; the tip is what sighted
// readers see.
//
// A `<details class="dropdown">` menu stays where it is in the DOM, so its
// click-away and the disclosure's kept open state (`disclosures.js`) work
// unchanged, but while it is open its content is pinned with
// `position: fixed` against its summary, which takes it out of every
// overflow-clipping ancestor.

const GAP = 4
const MARGIN = 8
const HIDE_DELAY = 120
const MENU = ".ix-row-menu-pop"
const INFO = ".ix-info"
const ITEM = "[role=menuitem]:not([disabled])"
const TIP = "[data-tip]"
const TIP_ID = "ix-hover-tip"
const TIP_DELAY = 900
const DROPDOWN = "details.dropdown"

// Where a popover of `size` goes against an `anchor` rect inside `view`: on
// the `prefer`red side (below unless told otherwise), on the other when it
// does not fit there and does fit there, and clamped sideways to the
// viewport. `align` "end" lines up right edges; "center" centres it.
export function place(anchor, size, view, align = "start", prefer = "below") {
  const wanted =
    align === "end" ? anchor.right - size.width
      : align === "center" ? (anchor.left + anchor.right - size.width) / 2
        : anchor.left
  const left = Math.max(MARGIN, Math.min(wanted, view.width - size.width - MARGIN))
  const below = anchor.bottom + GAP
  const above = anchor.top - GAP - size.height
  const fitsBelow = below + size.height <= view.height - MARGIN
  const fitsAbove = above >= MARGIN
  const side =
    prefer === "above"
      ? (fitsAbove || !fitsBelow ? "above" : "below")
      : (!fitsBelow && fitsAbove ? "above" : "below")
  return {top: side === "above" ? above : below, left, side}
}

// The item index a key moves to among `count` items, or null for any other key.
export function nextIndex(key, index, count) {
  if (count === 0) return null
  switch (key) {
    case "ArrowDown": return index < 0 ? 0 : (index + 1) % count
    case "ArrowUp": return index < 0 ? count - 1 : (index - 1 + count) % count
    case "Home": return 0
    case "End": return count - 1
    default: return null
  }
}

// Show and hide an element in the top layer, or by `hidden` in a browser
// without popovers. Both are safe to repeat.
export function reveal(el) {
  if (typeof el.showPopover !== "function") {
    el.hidden = false
  } else if (!el.matches(":popover-open")) {
    el.showPopover()
  }
}

export function conceal(el) {
  if (typeof el.hidePopover !== "function") {
    el.hidden = true
  } else if (el.matches(":popover-open")) {
    el.hidePopover()
  }
}

// LiveView patches an element to exactly what the template rendered, which
// has no placement: an open popover keeps the one it was given.
export function keepPopover(from, to) {
  if (!from.hasAttribute?.("popover") || !from.matches?.(":popover-open")) return
  for (const name of ["style", "data-side"]) {
    const value = from.getAttribute(name)
    if (value !== null) to.setAttribute(name, value)
  }
}

// The same for an open dropdown's pinned content.
export function keepFloat(from, to) {
  if (!from.classList?.contains("dropdown-content") || from.style?.position !== "fixed") return
  if (!from.parentElement?.matches?.(`${DROPDOWN}[open]`)) return
  to.setAttribute("style", from.getAttribute("style"))
}

const viewOf = win => ({width: win.innerWidth, height: win.innerHeight})
const anchorOf = pop => pop.parentElement?.querySelector(":scope > button")

function position(pop, win) {
  const anchor = anchorOf(pop)
  if (!anchor) return
  const size = {width: pop.offsetWidth, height: pop.offsetHeight}
  const {top, left, side} = place(anchor.getBoundingClientRect(), size, viewOf(win), pop.dataset.align)
  pop.style.top = `${top}px`
  pop.style.left = `${left}px`
  pop.dataset.side = side
}

const items = menu => [...menu.querySelectorAll(ITEM)]

function menuKey(event) {
  const menu = event.target.closest?.(MENU)
  if (!menu) return
  if (event.key === "Tab") {
    menu.hidePopover()
    return
  }
  const list = items(menu)
  const to = nextIndex(event.key, list.indexOf(event.target), list.length)
  if (to === null) return
  event.preventDefault()
  list[to].focus()
}

const infoPop = info => info.querySelector(":scope > .ix-info-pop")

// Open an (i)'s definition against its button. Its own place in the open set
// is what keeps it placed while the page scrolls.
export function showInfo(info, win, open) {
  const pop = infoPop(info)
  if (!pop?.showPopover) return
  win.clearTimeout(info.hideTimer)
  if (pop.matches(":popover-open")) return
  pop.showPopover()
  position(pop, win)
  open.add(pop)
}

export function hideInfo(info, open) {
  const pop = infoPop(info)
  if (!pop?.hidePopover || !pop.matches(":popover-open")) return
  pop.hidePopover()
  open.delete(pop)
}

// The shared hover tip, created once outside every LiveView container so no
// patch ever touches it.
export function tipElement(doc) {
  let tip = doc.getElementById(TIP_ID)
  if (tip) return tip
  tip = doc.createElement("div")
  tip.id = TIP_ID
  tip.className = "ix-hover-tip"
  tip.setAttribute("role", "tooltip")
  if (typeof tip.showPopover === "function") tip.setAttribute("popover", "manual")
  else tip.hidden = true
  doc.body.appendChild(tip)
  return tip
}

// Show `term`'s `data-tip` in `tip`, centred over the term, or under it when
// there is no room above. The text goes in as a text node, never as markup.
export function showTip(term, tip, win) {
  const text = term.getAttribute("data-tip")?.trim()
  if (!text) return false
  tip.textContent = text
  reveal(tip)
  placeTip(term, tip, win)
  return true
}

function placeTip(term, tip, win) {
  const size = {width: tip.offsetWidth, height: tip.offsetHeight}
  const spot = place(term.getBoundingClientRect(), size, viewOf(win), "center", "above")
  tip.style.top = `${spot.top}px`
  tip.style.left = `${spot.left}px`
  tip.dataset.side = spot.side
}

// Which term the hover tip describes and its pending delayed show, with one
// handler per event `installPopovers` routes to it.
export function hoverTips(doc, win) {
  const state = {term: null, timer: null}
  const termOf = target => target?.closest?.(TIP)

  const cancel = () => {
    win.clearTimeout(state.timer)
    state.timer = null
  }
  const hide = () => {
    cancel()
    if (state.term) conceal(tipElement(doc))
    state.term = null
  }
  const show = term => {
    cancel()
    if (showTip(term, tipElement(doc), win)) state.term = term
    else hide()
  }
  // Moving from one term straight to the next answers at once: the reader is
  // already asking.
  const later = term => {
    if (state.term) return show(term)
    cancel()
    state.timer = win.setTimeout(() => show(term), TIP_DELAY)
  }

  return {
    state,
    hide,
    over(event) {
      const term = termOf(event.target)
      if (term && term !== state.term) later(term)
    },
    out(event) {
      const term = termOf(event.target)
      if (!term || term.contains(event.relatedTarget)) return
      if (state.term === term) hide()
      else cancel()
    },
    // A keyboard user has already made the deliberate move, so focus is not
    // delayed; a mouse focusing a term by clicking it is handled as a tap.
    focus(event) {
      const term = termOf(event.target)
      if (term && event.target.matches?.(":focus-visible") !== false) show(term)
    },
    blur(event) {
      const term = termOf(event.target)
      if (term && state.term === term && !term.contains(event.relatedTarget)) hide()
    },
    tap(event) {
      const term = termOf(event.target)
      if (term && state.term !== term) show(term)
    },
    press(event) {
      if (state.term && !state.term.contains(event.target)) hide()
    },
    reposition() {
      if (!state.term) return
      if (state.term.isConnected) placeTip(state.term, tipElement(doc), win)
      else hide()
    },
  }
}

const dropdownParts = details => ({
  anchor: details.querySelector(":scope > summary"),
  content: details.querySelector(":scope > .dropdown-content"),
})

// Pin an open dropdown's content against its summary with `position: fixed`.
// It keeps the width it had in flow (a `w-full` menu would otherwise span the
// viewport), and the offset of any containing block a transformed ancestor
// makes (the mobile drawer) is measured rather than assumed to be zero.
// daisyUI's opening animation scales the content, which would skew both
// measurements, so a pinned menu opens without it.
export function floatDropdown(details, win) {
  const {anchor, content} = dropdownParts(details)
  if (!anchor || !content) return
  if (content.style.position !== "fixed") {
    const width = content.offsetWidth
    Object.assign(content.style, {
      animation: "none", scale: "1", position: "fixed", inset: "auto", margin: "0",
      top: "0px", left: "0px", width: `${width}px`,
    })
  }
  const box = content.getBoundingClientRect()
  const originX = box.left - parseFloat(content.style.left)
  const originY = box.top - parseFloat(content.style.top)
  const align = details.classList.contains("dropdown-end") ? "end" : "start"
  const prefer = details.classList.contains("dropdown-top") ? "above" : "below"
  const size = {width: content.offsetWidth, height: content.offsetHeight}
  const {top, left} = place(anchor.getBoundingClientRect(), size, viewOf(win), align, prefer)
  content.style.top = `${top - originY}px`
  content.style.left = `${left - originX}px`
}

export function sinkDropdown(details) {
  dropdownParts(details).content?.removeAttribute("style")
}

export function installPopovers(doc = document, win = window) {
  const open = new Set()
  const floats = new Set()
  const tips = hoverTips(doc, win)
  const infoOf = target => target?.closest?.(INFO)
  const later = info => {
    win.clearTimeout(info.hideTimer)
    info.hideTimer = win.setTimeout(() => {
      if (!info.matches(":hover") && !info.contains(doc.activeElement)) hideInfo(info, open)
    }, HIDE_DELAY)
  }

  doc.addEventListener("beforetoggle", event => {
    if (event.target.matches?.(MENU) && event.newState === "open") {
      event.target.classList.add("is-placing")
    }
  }, true)

  // `toggle` does not bubble; a capturing listener still sees every one.
  doc.addEventListener("toggle", event => {
    const pop = event.target
    if (pop.matches?.(DROPDOWN)) {
      if (pop.open) {
        floatDropdown(pop, win)
        floats.add(pop)
      } else {
        sinkDropdown(pop)
        floats.delete(pop)
      }
      return
    }
    if (!pop.matches?.(MENU)) return
    if (event.newState === "open") {
      position(pop, win)
      pop.classList.remove("is-placing")
      open.add(pop)
      items(pop)[0]?.focus()
    } else {
      open.delete(pop)
    }
  }, true)

  doc.addEventListener("click", event => {
    const item = event.target.closest?.(`${MENU} ${ITEM}`)
    if (item) item.closest(MENU).hidePopover()
    const info = infoOf(event.target)
    if (info) showInfo(info, win, open)
    tips.tap(event)
  })

  doc.addEventListener("keydown", event => {
    if (event.key === "Escape") {
      tips.hide()
      for (const pop of open) if (pop.matches(".ix-info-pop")) hideInfo(pop.parentElement, open)
    }
    menuKey(event)
  })

  doc.addEventListener("mouseover", event => {
    const info = infoOf(event.target)
    if (info) showInfo(info, win, open)
    tips.over(event)
  })
  doc.addEventListener("mouseout", event => {
    const info = infoOf(event.target)
    if (info && !info.contains(event.relatedTarget)) later(info)
    tips.out(event)
  })
  doc.addEventListener("focusin", event => {
    const info = infoOf(event.target)
    if (info) showInfo(info, win, open)
    tips.focus(event)
  })
  doc.addEventListener("focusout", event => {
    const info = infoOf(event.target)
    if (info && !info.contains(event.relatedTarget)) later(info)
    tips.blur(event)
  })
  doc.addEventListener("pointerdown", event => {
    tips.press(event)
    for (const pop of open) {
      const info = pop.matches(".ix-info-pop") && pop.parentElement
      if (info && !info.contains(event.target)) hideInfo(info, open)
    }
  })

  const reposition = () => {
    for (const pop of open) pop.isConnected ? position(pop, win) : open.delete(pop)
    for (const details of floats) {
      if (details.isConnected && details.open) floatDropdown(details, win)
      else floats.delete(details)
    }
    tips.reposition()
  }
  win.addEventListener("resize", reposition)
  win.addEventListener("scroll", reposition, {capture: true, passive: true})
}
