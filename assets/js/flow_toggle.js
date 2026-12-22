// A branch's Edit / Done button on the routing flow's canvas
// (IxwayWeb.RoutingFlowComponents). Which branch is open is the server's
// (`profile_branch`); the press redraws the branch, and Hakushi then puts
// the redrawn node back in its layer, which drops the focus (the button may
// also be a new element with the same id). The button pressed takes the
// focus back once the redraw settles, so a keyboard user stays on the
// toggle they pressed. Only the press just made counts, and only while
// nothing else has the focus.

const WINDOW_MS = 3000
let pressed = null
let at = 0

// Whether the toggle with `id` should take the focus back: it is the one
// pressed last, and nothing else took the focus meanwhile.
export function shouldRefocus(id, last, active, body) {
  return id !== null && id === last && (active === null || active === body)
}

export default {
  mounted() {
    this.onClick = () => {
      pressed = this.el.id
      at = Date.now()
    }
    this.el.addEventListener("click", this.onClick)
    this.restore()
  },
  updated() {
    this.restore()
  },
  destroyed() {
    this.el.removeEventListener("click", this.onClick)
  },
  restore() {
    if (Date.now() - at > WINDOW_MS) return
    // After this patch and Hakushi's own redraw of the node.
    requestAnimationFrame(() =>
      requestAnimationFrame(() => {
        const el = document.getElementById(this.el.id)
        if (el && shouldRefocus(el.id, pressed, document.activeElement, document.body)) {
          el.focus()
          pressed = null
        }
      }),
    )
  },
}
