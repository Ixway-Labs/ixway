// Palette additions copy a model; Narabe owns ordering within a branch. A
// row's Earlier, Later and Remove buttons keep the keyboard's place across
// the redraw (routing_focus.js), as the Models node's do.
import {keepFocus} from "./routing_focus.js"

export const MODEL_TYPE = "application/x-ixway-model"
export default {
  mounted() {
    this.accept = event => {
      if (this.el.dataset.palette !== "true" || ![...(event.dataTransfer?.types || [])].includes(MODEL_TYPE)) return
      event.preventDefault()
      if (event.type === "drop") this.pushEvent("profile_task", {op: "add_target", task: this.el.dataset.task, target: event.dataTransfer.getData(MODEL_TYPE)})
    }
    for (const name of ["dragenter", "dragover", "drop"]) this.el.addEventListener(name, this.accept)
    this.release = keepFocus(this.el)
  },
  destroyed() { this.release(); for (const name of ["dragenter", "dragover", "drop"]) this.el.removeEventListener(name, this.accept) },
}
