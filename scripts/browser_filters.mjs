import assert from "node:assert/strict"

export async function exerciseFilters({visit, click, evaluate, until, command}) {
  const picker = "#filter-archetype-picker"
  const geometry = () => evaluate(`(() => {
    const form = document.querySelector("#session-filters")
    const field = form.querySelector("#filter-archetype-picker .erabi-field")
    return [form.offsetHeight, field.offsetWidth, field.offsetHeight]
  })()`)

  for (const [width, theme] of [[1440, "dark"], [390, "light"]]) {
    await command("Emulation.setDeviceMetricsOverride", {width, height: 900, deviceScaleFactor: 1, mobile: false})
    await visit("/me/sessions")
    await click("#theme-" + theme)
    await until("session filters ready", () => evaluate(
      `document.documentElement.dataset.theme === "${theme}" && !!document.querySelector("${picker} .erabi-field")`))
    const initial = await geometry()
    assert.ok(initial[1] <= 200, "Session selectors should remain compact")
    await evaluate("document.querySelector('#filter-custom-range > summary').focus()")
    for (const open of [true, false]) {
      const enter = {key: "Enter", code: "Enter", windowsVirtualKeyCode: 13}
      await command("Input.dispatchKeyEvent", {type: "keyDown", ...enter, text: "\r"})
      await command("Input.dispatchKeyEvent", {type: "keyUp", ...enter})
      await until("keyboard toggles the date range", () => evaluate(
        `document.querySelector('#filter-custom-range').open === ${open}`))
      assert.equal(await evaluate("document.documentElement.scrollWidth <= innerWidth"), true)
    }
    await click(picker + " [role=combobox]")
    await click(picker + " [role=option]")
    await until("first archetype applied", () => evaluate("location.search.includes('archetype')"))
    await until("second archetype is available", () => evaluate(
      `!!document.querySelector('${picker} [role=option][aria-selected=false]')`))
    await click(picker + " [role=option][aria-selected=false]")
    await until("two archetypes applied", () => evaluate(
      "new URLSearchParams(location.search).getAll('archetype[]').length === 2"))
    assert.deepEqual(await geometry(), initial, "Choosing filters moved the controls")
    await click("#filter-clear")
    await until("clear filters", () => evaluate("!location.search.includes('archetype')"))
    assert.deepEqual(await geometry(), initial)
  }
  await command("Emulation.clearDeviceMetricsOverride")
  console.log("Chrome verified stable session filter dimensions, multi-selection and keyboard date-range disclosure.")
}
