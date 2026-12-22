import {Koyomi as Engine} from "koyomi"

// Koyomi 0.2 rebuilds its visible control when constraints change, but its
// ignored native field retains the original required/disabled attributes.
// Keep the submitted field in step with the server's current configuration.
function constraints(root) {
  const config = JSON.parse(root.dataset.config)
  for (const input of root.querySelectorAll('input[data-part="value"][name]')) {
    input.disabled = !!config.disabled
    input.required = !!config.required
    input.readOnly = !!config.readonly
  }
}

export const Koyomi = {
  ...Engine,
  mounted() {
    Engine.mounted.call(this)
    constraints(this.el)
  },
  updated() {
    Engine.updated.call(this)
    constraints(this.el)
  },
}
