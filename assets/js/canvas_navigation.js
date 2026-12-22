// Hakushi keeps selection, dragging and viewport rendering. This adapter
// makes embedded canvases consume wheel input only where their nodes overflow.
export function canvasBounds(root) {
  const frame = root.querySelector(".hakushi-viewport").getBoundingClientRect()
  const nodes = Array.from(root.querySelectorAll(".hakushi-node"), node => node.getBoundingClientRect())
    .filter(rect => rect.width > 0 && rect.height > 0)
  if (!nodes.length) return {frame, content: frame}
  return {frame, content: {
    left: Math.min(...nodes.map(rect => rect.left)), right: Math.max(...nodes.map(rect => rect.right)),
    top: Math.min(...nodes.map(rect => rect.top)), bottom: Math.max(...nodes.map(rect => rect.bottom)),
  }}
}

export function panDelta(event, {frame, content}) {
  const overflowX = content.left < frame.left - 2 || content.right > frame.right + 2
  const overflowY = content.top < frame.top - 2 || content.bottom > frame.bottom + 2
  if (!overflowX && !overflowY) return {x: 0, y: 0}
  const unit = event.deltaMode === 1 ? 16 : event.deltaMode === 2 ? frame.height : 1
  const slow = value => Math.max(-40, Math.min(40, value * unit * .35))
  let x = overflowX ? slow(event.deltaX) : 0
  let y = overflowY ? slow(event.deltaY) : 0
  if (overflowX && !overflowY && !x) x = slow(event.deltaY)
  if (event.shiftKey && overflowX && !event.deltaX) { x = slow(event.deltaY); y = 0 }
  const bounded = (delta, start, end, min, max) => delta > 0
    ? Math.min(delta, Math.max(0, end - max))
    : Math.max(delta, Math.min(0, start - min))
  const pan = {x: bounded(x, content.left, content.right, frame.left, frame.right),
    y: bounded(y, content.top, content.bottom, frame.top, frame.bottom)}
  // A picture wider and taller than its box: a mouse wheel (no deltaX) that
  // has panned to the bottom goes on to the right (and up, then to the
  // left), so a column beyond the box's edge is reached without Shift;
  // only then does the wheel go back to the page.
  if (!pan.x && !pan.y && y && overflowX && !event.deltaX && !event.shiftKey)
    pan.x = bounded(y, content.left, content.right, frame.left, frame.right)
  return pan
}

function changedEvent(event, values) {
  return new Proxy(event, {get(target, key) {
    if (key in values) return values[key]
    const value = Reflect.get(target, key, target)
    return typeof value === "function" ? value.bind(target) : value
  }})
}

// A canvas whose places are a person's own (data-no-tidy: the routing flow,
// with Reset layout above it) hides Hakushi's tidy up; its ⇧L shortcut is
// held back too, except in a field, where it is a capital L.
export function guardTidy(root) {
  const key = event => {
    if (event.key !== "L" || !event.shiftKey || event.ctrlKey || event.metaKey || event.altKey) return
    if (event.target.closest?.("input, textarea, select, [contenteditable], [data-hakushi-nodrag]")) return
    event.preventDefault()
    event.stopImmediatePropagation()
  }
  if (root.dataset?.noTidy === undefined) return () => {}
  root.addEventListener("keydown", key, true)
  return () => root.removeEventListener("keydown", key, true)
}

export function installCanvasNavigation(root, canvas) {
  const wheel = event => {
    event.stopImmediatePropagation()
    const control = event.target.closest("input, textarea, select, button, [role=combobox], .erabi-popup, .hakushi-controls")
    // A pinch or ctrl-wheel zooms the canvas wherever it starts in it, but a
    // menu's own (an open choice scrolls, never zooms the page behind it).
    if ((event.ctrlKey || event.metaKey) && control?.closest(".erabi-popup")) {
      event.preventDefault()
      return
    }
    if (control && !(event.ctrlKey || event.metaKey)) return
    if (event.ctrlKey || event.metaKey) {
      const unit = event.deltaMode === 1 ? 16 : event.deltaMode === 2 ? root.clientHeight : 1
      const deltaY = Math.max(-24, Math.min(24, event.deltaY * unit * .5))
      canvas.wheel(changedEvent(event, {deltaY, deltaMode: 0}))
      return
    }
    const {x, y} = panDelta(event, canvasBounds(root))
    if (x || y) canvas.wheel(changedEvent(event, {deltaX: x, deltaY: y, deltaMode: 0, shiftKey: false}))
  }
  const pointer = event => {
    if (event.pointerType === "touch" || event.pointerType === "pen") return
    if (event.button !== 0 || event.target.closest(".hakushi-node, .hakushi-edge, .hakushi-controls, .hakushi-tools, button, input, textarea, select")) return
    const {frame, content} = canvasBounds(root)
    event.stopImmediatePropagation()
    if (content.left < frame.left - 2 || content.right > frame.right + 2 || content.top < frame.top - 2 || content.bottom > frame.bottom + 2) {
      // Hakushi's middle-button path pans and preserves its pointer capture
      // and touch handling; node presses still use its original behavior.
      canvas.pointerDown(changedEvent(event, {button: 1}))
    }
  }
  root.addEventListener("wheel", wheel, {capture: true, passive: false})
  root.addEventListener("pointerdown", pointer, true)
  return () => {
    root.removeEventListener("wheel", wheel, true)
    root.removeEventListener("pointerdown", pointer, true)
  }
}
