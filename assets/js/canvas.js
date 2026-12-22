import {Hakushi as Engine} from "hakushi"
import {guardTidy, installCanvasNavigation} from "./canvas_navigation"

export const Hakushi = {
  ...Engine,
  mounted() {
    Engine.mounted.call(this)
    this.removeNavigation = installCanvasNavigation(this.el.parentElement, this.canvas)
    this.removeTidyGuard = guardTidy(this.el.parentElement)
  },
  destroyed() {
    this.removeTidyGuard?.()
    this.removeNavigation?.()
    Engine.destroyed.call(this)
  },
}
