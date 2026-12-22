// The Models node of the routing flow's canvas (IxwayWeb.RoutingFlowComponents):
// each primary model's row can be dragged onto a task branch, whose FlowDrop
// hook reports the drop as "profile_task" with op "add_target". The list
// only says which model travels; it changes nothing itself, and a branch that
// does not take models ignores it. Each branch's Add choice adds a model
// without a drag.
//
// A row's Earlier and Later buttons (profile_move) are taken out of the page
// while the server's render moves the row; the button pressed last is focused
// again afterwards by the shared focus helper (or, after Remove, the first
// button left).

import {MODEL_TYPE} from "./flow_drop.js"
import {keepFocus} from "./routing_focus.js"

export default {
  mounted() {
    this.onDragStart = event => {
      const row = event.target.closest?.("li[data-model]")
      if (!row) return
      event.dataTransfer.effectAllowed = "copy"
      event.dataTransfer.setData(MODEL_TYPE, row.dataset.model)
      row.classList.add("is-dragging")
    }
    this.onDragEnd = event => event.target.closest?.("li[data-model]")?.classList.remove("is-dragging")
    this.release = keepFocus(this.el)
    this.el.addEventListener("dragstart", this.onDragStart)
    this.el.addEventListener("dragend", this.onDragEnd)
  },
  destroyed() {
    this.release()
    this.el.removeEventListener("dragstart", this.onDragStart)
    this.el.removeEventListener("dragend", this.onDragEnd)
  },
}
