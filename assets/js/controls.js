// The control kit's number stepper, unit rescaling and slider readout.
// Delegated listeners also cover controls added by a LiveView patch.

// The next value of a stepper: one increment up or down, kept inside the
// input's bounds and rounded to the increment's places so 0.1 + 0.2 reads 0.3.
export function stepped(value, {direction, increment, min, max}) {
  const step = Number(increment) || 1
  const start = Number(value === "" || value == null ? (min ?? 0) : value)
  if (Number.isNaN(start)) return value
  let next = start + direction * step
  if (min != null && min !== "" && next < Number(min)) next = Number(min)
  if (max != null && max !== "" && next > Number(max)) next = Number(max)
  const places = (String(step).split(".")[1] ?? "").length
  return String(Number(next.toFixed(places)))
}

// The bounds a duration or size input should carry once its unit is
// `factor` times the base unit: the base bounds divided, and a fractional
// step once the unit is larger than the base.
export function rescaled({baseMin, baseMax, factor}) {
  const f = Number(factor) || 1
  const scale = bound => (bound === "" || bound == null ? "" : String(Number((Number(bound) / f).toFixed(4))))
  return {min: scale(baseMin), max: scale(baseMax), step: f === 1 ? "1" : "any"}
}

export function readout(value, format) {
  const n = Number(value)
  if (Number.isNaN(n)) return ""
  return format === "percent" ? `${Math.round(n * 100)}%` : n.toFixed(2)
}

const fire = (el, type) => el.dispatchEvent(new Event(type, {bubbles: true}))

function onInput(event) {
  const target = event.target
  if (target.matches?.(".ix-scaled .ix-none input[type=checkbox]") && !target.disabled) {
    const fields = target.closest(".ix-scaled").querySelector("[data-scaled-fields]")
    fields.inert = target.checked
    fields.querySelector("input[type=number]").disabled = target.checked
  }
  if (target.matches?.("input[type=range][data-readout]")) {
    const out = document.getElementById(target.dataset.readout)
    if (out) out.textContent = readout(target.value, target.dataset.format)
  }
}

function onChange(event) {
  const target = event.target
  if (target.matches?.("select[data-unit-for]")) {
    const input = document.getElementById(target.dataset.unitFor)
    const factor = target.selectedOptions[0]?.dataset.factor
    if (!input) return
    const {min, max, step} = rescaled({baseMin: input.dataset.baseMin, baseMax: input.dataset.baseMax, factor})
    min === "" ? input.removeAttribute("min") : input.setAttribute("min", min)
    max === "" ? input.removeAttribute("max") : input.setAttribute("max", max)
    input.setAttribute("step", step)
    return
  }
}

function onClick(event) {
  const button = event.target.closest?.("[data-step]")
  if (!button || button.disabled) return
  const input = document.getElementById(button.dataset.stepFor)
  if (!input || input.disabled || input.readOnly) return
  input.value = stepped(input.value, {
    direction: Number(button.dataset.step),
    increment: input.dataset.increment || input.step,
    min: input.getAttribute("min"),
    max: input.getAttribute("max"),
  })
  fire(input, "input")
  fire(input, "change")
  // A field that stages on blur (phx-debounce="blur") was never focused by
  // a stepper click, so tell it the edit is finished.
  if (input.getAttribute("phx-debounce") === "blur" && document.activeElement !== input) fire(input, "blur")
}

export function installControls(root = document) {
  root.addEventListener("input", onInput)
  root.addEventListener("change", onChange)
  root.addEventListener("click", onClick)
}
