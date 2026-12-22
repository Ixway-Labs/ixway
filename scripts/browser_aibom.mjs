import assert from "node:assert/strict"
import {mkdir, mkdtemp, readdir, readFile, rm, writeFile} from "node:fs/promises"
import {tmpdir} from "node:os"
import {join} from "node:path"

// Organization › Observe › Agents › Bill of materials over the tree corpus the
// fixture seeds (dated 2026-08-03, so `window=all`): the kind picker and the
// Export chooser by keyboard, the component panel's inset, the filter bar
// wrapping whole across widths, a model's provider-report (i) by pointer, a
// filter change that keeps the kind, each file downloaded through the chooser
// with and without private host names, in light and dark and at a phone width without sideways
// scrolling.
export async function exerciseBillOfMaterials({visit, click, evaluate, until, command}) {
  const page = "/agents/bill-of-materials?window=all"
  const tab = {key: "Tab", code: "Tab", windowsVirtualKeyCode: 9}
  const enter = {key: "Enter", code: "Enter", windowsVirtualKeyCode: 13}

  async function press(key) {
    await command("Input.dispatchKeyEvent", {type: "keyDown", ...key, text: key.text ?? (key === enter ? "\r" : undefined)})
    await command("Input.dispatchKeyEvent", {type: "keyUp", ...key})
  }

  // Tab from the top of the page until `id` has focus: reachable by keyboard.
  async function tabTo(id) {
    await evaluate("document.activeElement?.blur(); window.scrollTo(0, 0)")
    for (let presses = 0; presses < 400; presses++) {
      await press(tab)
      if (await evaluate(`document.activeElement?.id === ${JSON.stringify(id)}`)) return presses + 1
    }
    throw new Error("Tab never reached #" + id)
  }

  for (const [width, theme] of [[1440, "dark"], [390, "light"]]) {
    await command("Emulation.setDeviceMetricsOverride", {width, height: 900, deviceScaleFactor: 1, mobile: false})
    await visit(page)
    await click("#theme-" + theme)
    await until("bill figures in " + theme, () => evaluate(
      `document.documentElement.dataset.theme === "${theme}" && !!document.querySelector("#aibom-figures")`))
    assert.equal(await evaluate("document.documentElement.scrollWidth <= innerWidth"), true,
      `the bill scrolls sideways at ${width}px`)
    // The theme is drawn, not just named: the page's ground is dark in dark
    // and light in light, and the table's text contrasts with it.
    const [ground, ink] = await evaluate(`(() => {
      // Computed colours may be oklch(); a canvas resolves any of them to sRGB.
      const context = document.createElement("canvas").getContext("2d", {willReadFrequently: true})
      const sum = color => {
        context.clearRect(0, 0, 1, 1)
        context.fillStyle = color
        context.fillRect(0, 0, 1, 1)
        const [r, g, b] = context.getImageData(0, 0, 1, 1).data
        return r + g + b
      }
      return [sum(getComputedStyle(document.body).backgroundColor),
        sum(getComputedStyle(document.querySelector("#aibom-components")).color)]
    })()`)
    if (theme === "dark") assert.ok(ground < 384 && ink > ground, "dark theme ground and ink")
    else assert.ok(ground > 384 && ink < ground, "light theme ground and ink")

    await tabTo("aibom-export-open")
    // The kind is the shared picker in the component panel's header: Tab to
    // it, type, choose with the keyboard.
    await pickByKeyboard("#aibom-kind-picker", "Models")
    await until("kind=model by keyboard", () => evaluate(
      `new URLSearchParams(location.search).get("kind") === "model" &&
        document.querySelector('#aibom-kind option[value="model"]')?.selected`))
    assert.equal(await evaluate("document.documentElement.scrollWidth <= innerWidth"), true)

    // Everything in the component panel shares its header's inset: the
    // notes sit as far from the panel's left edge as its title does.
    const insets = await evaluate(`(() => {
      const panel = document.querySelector("#aibom-components").getBoundingClientRect().left
      const at = selector => Math.round(document.querySelector(selector).getBoundingClientRect().left - panel)
      return {title: at("#aibom-components .ix-panel-title"), note: at("#aibom-dispatched-note")}
    })()`)
    assert.ok(insets.note > 0 && insets.note === insets.title, `panel insets ${JSON.stringify(insets)}`)
  }

  // Tab from the top until focus is inside `picker`, then type and choose.
  async function pickByKeyboard(picker, text) {
    await evaluate("document.activeElement?.blur(); window.scrollTo(0, 0)")
    let reached = false
    for (let presses = 0; presses < 400 && !reached; presses++) {
      await press(tab)
      reached = await evaluate(`!!document.activeElement?.closest(${JSON.stringify(picker)})`)
    }
    assert.ok(reached, "Tab reaches " + picker)
    // A single picker has no search box: the arrows walk its options.
    const down = {key: "ArrowDown", code: "ArrowDown", windowsVirtualKeyCode: 40}
    await press(down)
    await until(text + " offered", () => evaluate(
      `[...document.querySelectorAll(${JSON.stringify(picker + " [role=option]")})].some(o => o.textContent.includes(${JSON.stringify(text)}))`))
    const active = () => evaluate(`(() => {
      const id = document.activeElement?.getAttribute("aria-activedescendant")
      return (id && document.getElementById(id)?.textContent) || ""
    })()`)
    for (let step = 0; step < 20 && !(await active()).includes(text); step++) await press(down)
    assert.ok((await active()).includes(text), "the arrows reach " + text)
    await press(enter)
  }
  // The filter bar's controls wrap as a whole: at widths where they once
  // split beside the window into ragged rows (one control left alone), the
  // four (person, unit, project, harness) share one row, or two even rows,
  // and Clear shares a line with them or, narrow, the window.
  await visit(page)
  const primary = await evaluate(`[...document.querySelectorAll("#aibom-filters > .ix-filter-controls > .ix-filter-grid select")].map(s => s.id)`)
  assert.deepEqual(primary, ["filter-principal", "filter-org_unit", "filter-project", "filter-harness"])
  for (const width of [1500, 1340, 1260, 1020, 900, 700]) {
    await command("Emulation.setDeviceMetricsOverride", {width, height: 900, deviceScaleFactor: 1, mobile: false})
    await until("filter bar laid out at " + width, () => evaluate("!!document.querySelector('#aibom-filters .ix-filter-grid')"))
    const layout = await evaluate(`(() => {
      const grid = document.querySelector("#aibom-filters > .ix-filter-controls > .ix-filter-grid")
      const perRow = {}
      for (const c of grid.children) {
        const top = Math.round(c.getBoundingClientRect().top)
        perRow[top] = (perRow[top] || 0) + 1
      }
      const clear = document.querySelector("#filter-clear").getBoundingClientRect()
      const window = document.querySelector("#aibom-filters > .ix-filter-window").getBoundingClientRect()
      const near = box => Math.abs(clear.bottom - box.bottom) < 4
      const counts = Object.values(perRow)
      return {even: Math.max(...counts) - Math.min(...counts) === 0 && counts.length <= 2,
        clearOnRow: near(grid.getBoundingClientRect()) || near(window), counts}
    })()`)
    assert.ok(layout.even && layout.clearOnRow, "filter bar at " + width + "px " + JSON.stringify(layout))
  }
  await command("Emulation.clearDeviceMetricsOverride")

  // A model row says how much of its traffic carries a provider answer, and
  // a pointer click on its (i) opens the ids and the requests by source
  // without following the row's drill.
  await visit(page + "&kind=model")
  const info = `#aibom-table button[aria-label="Provider reports for claude-sonnet-5"]`
  await until("model coverage (i)", () => evaluate(`!!document.querySelector(${JSON.stringify(info)})`))
  const [x, y] = await evaluate(`(() => {
    const button = document.querySelector(${JSON.stringify(info)})
    button.scrollIntoView({block: "center", inline: "center", behavior: "instant"})
    const box = button.getBoundingClientRect()
    return [box.x + box.width / 2, box.y + box.height / 2]
  })()`)
  for (const type of ["mousePressed", "mouseReleased"]) {
    await command("Input.dispatchMouseEvent", {type, x, y, button: "left", clickCount: 1})
  }
  await until("provider reports open", () => evaluate(`(() => {
    const button = document.querySelector(${JSON.stringify(info)})
    const pop = button && document.getElementById(button.getAttribute("aria-describedby"))
    return !!pop?.matches(":popover-open") && pop.textContent.includes("Requests by source")
  })()`))
  const reports = await evaluate(`(() => {
    const button = document.querySelector(${JSON.stringify(info)})
    const pop = document.getElementById(button.getAttribute("aria-describedby"))
    return {line: button.closest(".ix-info").parentElement.textContent, pop: pop.textContent, path: location.pathname}
  })()`)
  assert.equal(reports.path, "/agents/bill-of-materials", "the (i) does not follow the row's drill")
  assert.match(reports.line, /\d+ of \d+ requests? provider-reported/)
  assert.match(reports.pop, /Provider-reported ids/)
  assert.doesNotMatch(reports.line + reports.pop, /\bserved\b/i)

  // Its facts (i), beside the kind, opens without following the drill and
  // reads its timing and availability as measures.
  const facts = `#aibom-table button[aria-label="Facts for claude-sonnet-5"]`
  const [fx, fy] = await evaluate(`(() => {
    const button = document.querySelector(${JSON.stringify(facts)})
    button.scrollIntoView({block: "center", inline: "center", behavior: "instant"})
    const box = button.getBoundingClientRect()
    return [box.x + box.width / 2, box.y + box.height / 2]
  })()`)
  for (const type of ["mousePressed", "mouseReleased"]) {
    await command("Input.dispatchMouseEvent", {type, x: fx, y: fy, button: "left", clickCount: 1})
  }
  await until("model facts open", () => evaluate(`(() => {
    const button = document.querySelector(${JSON.stringify(facts)})
    const pop = button && document.getElementById(button.getAttribute("aria-describedby"))
    return !!pop?.matches(":popover-open") && pop.textContent.includes("Availability")
  })()`))
  const factText = await evaluate(`(() => {
    const button = document.querySelector(${JSON.stringify(facts)})
    return {pop: document.getElementById(button.getAttribute("aria-describedby")).textContent, path: location.pathname}
  })()`)
  assert.equal(factText.path, "/agents/bill-of-materials", "the facts (i) does not follow the row's drill")
  assert.match(factText.pop, /\d+\.\d%/)
  assert.doesNotMatch(factText.pop, /_/)

  // A server declared to a provider says so under its kind.
  await visit(page + "&kind=mcp-server")
  await until("declared server row", () => evaluate(
    `[...document.querySelectorAll("#aibom-table [role=row]")].some(row => row.textContent.includes("browser-declared") && row.textContent.includes("Declared, no provider call seen"))`))

  // A filter change keeps the page's own kind and narrows the bill: the
  // corpus is older than thirty days, the widest Organization preset.
  await visit(page + "&kind=tool")
  await until("bill figures", () => evaluate("!!document.querySelector('#aibom-figures')"))
  await click("#filter-window-month")
  await until("thirty-day window keeps the kind", () => evaluate(
    `(() => {
      const query = new URLSearchParams(location.search)
      // A rerun of the journey also finds the previous run's labeling
      // request in the window, which called no tool.
      return query.get("window") === "month" && query.get("kind") === "tool" &&
        !!document.querySelector("#aibom-empty, #aibom-view-empty")
    })()`))

  // Project by pointer and harness by keyboard, each through the bar's own
  // picker; the fixture puts the corpus's first half in project browser-beta
  // and its one session in Claude Code. The page's CSV link carries its
  // filter, so the model requests it reports are the bill's as filtered now.
  const requests = async () => {
    const {result: {value}} = await command("Runtime.evaluate", {awaitPromise: true, returnByValue: true,
      expression: `(async () => {
        const form = document.querySelector("#aibom-export-form")
        if (!form) return null
        const params = new URLSearchParams(new FormData(form))
        params.set("file", "components")
        const href = form.action + "?" + params
        const [header, ...rows] = (await (await fetch(href)).text()).trim().split("\\n").map(line => line.split(","))
        const kind = header.indexOf("kind"), count = header.indexOf("count")
        return rows.filter(row => row[kind] === "model").reduce((sum, row) => sum + Number(row[count]), 0)
      })()`})
    return value
  }
  await visit(page + "&kind=model&model=claude-sonnet-5")
  await until("model row", () => requests())
  const whole = await requests()

  await click("#filter-project-picker [role=combobox]")
  await until("project options", () => evaluate(
    `[...document.querySelectorAll("#filter-project-picker [role=option]")].some(o => o.textContent.includes("Browser beta"))`))
  await evaluate(`[...document.querySelectorAll("#filter-project-picker [role=option]")]
    .find(o => o.textContent.includes("Browser beta")).click()`)
  await until("project in the address", () => evaluate(
    `new URLSearchParams(location.search).getAll("project[]").includes("browser-beta")`))
  await until("bill narrowed to the project", async () => {
    const narrowed = await requests()
    return narrowed && narrowed < whole
  })
  const inProject = await requests()
  assert.ok(await evaluate(`new URLSearchParams(location.search).get("kind") === "model"`),
    "a filter change keeps the kind")

  // Tab to the harness picker, type, choose with the keyboard.
  await evaluate("document.activeElement?.blur(); window.scrollTo(0, 0)")
  let reached = false
  for (let presses = 0; presses < 400 && !reached; presses++) {
    await press(tab)
    reached = await evaluate(`!!document.activeElement?.closest("#filter-harness-picker")`)
  }
  assert.ok(reached, "Tab reaches the harness picker")
  await press({key: "ArrowDown", code: "ArrowDown", windowsVirtualKeyCode: 40})
  await command("Input.insertText", {text: "Claude"})
  await until("Claude Code offered", () => evaluate(
    `[...document.querySelectorAll("#filter-harness-picker [role=option]")].some(o => /claude code/i.test(o.textContent))`))
  await press({key: "ArrowDown", code: "ArrowDown", windowsVirtualKeyCode: 40})
  await press(enter)
  await until("harness in the address", () => evaluate(
    `new URLSearchParams(location.search).getAll("harness[]").includes("claude_code")`))
  await until("bill under project and harness", async () => (await requests()) === inProject)

  // Composition also reads project and harness. Each tab carries its own
  // supported filters.
  await visit(page + "&project=browser-beta&harness=codex")
  await until("no traffic in that harness", () => evaluate("!!document.querySelector('#aibom-empty')"))
  const tabs = await evaluate(`[...document.querySelectorAll("#page-tabs a")]
    .map(a => a.getAttribute("href")).filter(href => !href.startsWith("/agents/bill") && href !== "/applications")`)
  assert.ok(tabs.length >= 4, "other Agents tabs")
  for (const href of tabs) {
    const url = new URL(href, "http://localhost")
    const composition = url.pathname === "/agents/composition"
    assert.equal(url.searchParams.get("window"), "all", href)
    assert.equal(url.searchParams.get("project"), composition ? "browser-beta" : null, href)
    assert.equal(url.searchParams.get("harness"), composition ? "codex" : null, href)
  }

  // The Export chooser, by keyboard: open it from its summary, walk the file
  // radios with the arrows, toggle the private-host option with Space and
  // Download with Enter. Chrome saves each file (the controller answers with
  // an attachment) and the LiveView stays where it was.
  const downloads = await mkdtemp(join(tmpdir(), "ixway-aibom-downloads-"))
  await command("Browser.setDownloadBehavior", {behavior: "allow", downloadPath: downloads})
  await visit(page)
  await until("export chooser", () => evaluate("!!document.querySelector('#aibom-export-open') && !!document.querySelector('#aibom-figures')"))

  // The marking starts at the declared default, AMBER when none is.
  assert.equal(await evaluate("document.querySelector('#aibom-export-tlp').value"), "AMBER")

  async function download(file, include, tlp = "AMBER") {
    for (const name of await readdir(downloads)) await rm(join(downloads, name), {force: true})
    await tabTo("aibom-export-open")
    await press(enter)
    await until("chooser open", () => evaluate("document.querySelector('#aibom-export').open"))
    // The next Tab lands on the checked file.
    await press(tab)
    assert.equal(await evaluate(`document.activeElement?.name`), "file", "Tab reaches the file choice")
    const down = {key: "ArrowDown", code: "ArrowDown", windowsVirtualKeyCode: 40}
    for (let step = 0; step < 8 && !(await evaluate(`document.querySelector("#aibom-export-file-${file}").checked`)); step++) {
      await press(down)
    }
    assert.ok(await evaluate(`document.querySelector("#aibom-export-file-${file}").checked`), "the arrows reach " + file)
    await press(tab)
    assert.equal(await evaluate("document.activeElement?.id"), "aibom-export-hosts")
    if ((await evaluate("document.activeElement.checked")) !== include) {
      await press({key: " ", code: "Space", windowsVirtualKeyCode: 32, text: " "})
    }
    assert.equal(await evaluate("document.querySelector('#aibom-export-hosts').checked"), include)
    await press(tab)
    assert.equal(await evaluate("document.activeElement?.id"), "aibom-export-tlp", "Tab reaches the marking")
    if ((await evaluate("document.activeElement.value")) !== tlp) {
      await evaluate(`(() => {
        const select = document.activeElement
        select.value = ${JSON.stringify(tlp)}
        select.dispatchEvent(new Event("change", {bubbles: true}))
      })()`)
    }
    await press(tab)
    assert.equal(await evaluate("document.activeElement?.id"), "aibom-export-download")
    // A marker a navigation would lose: the page is still this one after.
    await evaluate("window.__aibomStayed = true")
    await press(enter)
    // Only the export's own file counts. The download directory is browser
    // wide, so Chrome's background component fetches (CRX packages saved as
    // `downloads.html`) can land in it too; taking whichever finished first
    // made the journey fail intermittently.
    const saved = await until(file + " downloaded", async () => {
      const names = (await readdir(downloads))
        .filter(name => name.startsWith("ixway-aibom-") && !name.endsWith(".crdownload"))
      return names.length === 1 && names[0]
    })
    assert.equal(await evaluate("window.__aibomStayed === true && location.pathname"), "/agents/bill-of-materials",
      "a download leaves the page as it was")
    // The LiveView is still live: Escape closes the chooser through its
    // binding, and the page answers a refresh.
    await press({key: "Escape", code: "Escape", windowsVirtualKeyCode: 27})
    await until("chooser closed", () => evaluate("!document.querySelector('#aibom-export').open"))
    assert.ok(await evaluate("liveSocket.isConnected() && !liveSocket.isUnloaded()"), "the page keeps its connection")
    return {name: saved, body: await readFile(join(downloads, saved), "utf8")}
  }

  const withheld = await download("cyclonedx", false, "GREEN")
  assert.match(withheld.name, /^ixway-aibom-start-to-\d{4}-\d{2}-\d{2}\.cdx\.json$/)
  const bom = JSON.parse(withheld.body)
  assert.equal(bom.bomFormat, "CycloneDX")
  assert.equal(bom.specVersion, "1.7")
  assert.equal(bom.metadata.distributionConstraints.tlp, "GREEN", "the chosen marking is in the file")
  assert.ok(bom.services.some(service => service["bom-ref"] === "gateway:ixway" && !service.endpoints),
    "Ixway itself is a service with no endpoint")
  assert.ok(bom.components.some(component => component.type === "machine-learning-model"))
  assert.ok(!withheld.body.includes("bomwiki.internal"), "a private host is withheld by default")
  assert.ok(withheld.body.includes("urn:ixway:withheld-host:private"))

  const included = await download("cyclonedx", true)
  assert.ok(included.body.includes("bomwiki.internal"), "the include option keeps it")

  for (const [file, head] of [["components", "kind,client_type,id,name,name_source,"],
    ["unknowns", "subject_id,subject_kind,subject_name,field,reason,detail"],
    ["relationships", "from_id,from_name,type,to_id,to_name"]]) {
    const csv = await download(file, false)
    assert.match(csv.name, new RegExp("^ixway-aibom-" + file + "-start-to-"))
    assert.ok(csv.body.startsWith(head), file)
    assert.ok(!csv.body.includes("bomwiki.internal"), file + " withholds the private host")
  }
  await rm(downloads, {recursive: true, force: true})

  // A refused export says so: a marking the export does not take makes the
  // frame load the refusal instead of a file, and the page reports it in its
  // flash without leaving or losing its connection.
  await visit(page)
  await until("export chooser", () => evaluate("!!document.querySelector('#aibom-export-open') && !!document.querySelector('#aibom-figures')"))
  await click("#aibom-export-open")
  await until("chooser open", () => evaluate("document.querySelector('#aibom-export').open"))
  await evaluate(`(() => {
    const select = document.querySelector("#aibom-export-tlp")
    select.add(new Option("Not a marking", "WHITE", true, true))
    window.__aibomStayed = true
  })()`)
  await click("#aibom-export-download")
  await until("refusal reported", () => evaluate(
    `document.body.innerText.includes("The export was not downloaded.") && document.body.innerText.includes("tlp must be one of")`))
  assert.equal(await evaluate("window.__aibomStayed === true && location.pathname"), "/agents/bill-of-materials")
  assert.ok(await evaluate("liveSocket.isConnected()"), "the page keeps its connection after a refusal")

  // Ixway itself is a row of its own kind, its controls behind its (i).
  await visit(page + "&kind=gateway")
  const gatewayFacts = `#aibom-table button[aria-label="Facts for Ixway"]`
  await until("gateway row", () => evaluate(`!!document.querySelector(${JSON.stringify(gatewayFacts)})`))
  await evaluate(`document.querySelector(${JSON.stringify(gatewayFacts)}).click()`)
  await until("gateway facts open", () => evaluate(`(() => {
    const button = document.querySelector(${JSON.stringify(gatewayFacts)})
    const pop = button && document.getElementById(button.getAttribute("aria-describedby"))
    return !!pop?.matches(":popover-open") && pop.textContent.includes("Caller authentication")
  })()`))
  const gatewayText = await evaluate(`(() => {
    const button = document.querySelector(${JSON.stringify(gatewayFacts)})
    return document.getElementById(button.getAttribute("aria-describedby")).textContent
  })()`)
  assert.match(gatewayText, /not a hard dollar ceiling/)
  assert.doesNotMatch(gatewayText, /_/)

  await exerciseDeclarations({visit, click, evaluate, until, command, page})

  console.log("Chrome verified the bill of materials in light and dark at 1440 and 390 px, " +
    "keyboard use of its kind picker, Export chooser and harness picker, the panel inset and " +
    "the filter bar wrapping whole, a model's " +
    "provider-report coverage and its (i), a facts (i) that stays on the page, a declared " +
    "MCP server's wording, a project and a " +
    "harness narrowing the bill, a filter change, all four files downloaded through the chooser with private hosts withheld and included " +
    "and a chosen sharing marking, a refused export reported on the page, Ixway's own row and its controls, and declarations " +
    "staged and saved on Settings and shown in the bill's About section.")
}

// Settings › Data & Privacy › Bill of materials: stage the author, subject
// and marking and one supplier declaration, save them through the review
// bar, and see the bill's About section and export chooser follow. With
// IXWAY_BROWSER_EVIDENCE set to a directory, screenshots of the editor, the
// About section and the export chooser are saved there at 1440 and 390 px in
// both themes.
async function exerciseDeclarations({visit, click, evaluate, until, command, page}) {
  async function type(selector, text) {
    await evaluate(`(() => {
      const input = document.querySelector(${JSON.stringify(selector)})
      input.scrollIntoView({block: "center", behavior: "instant"})
      input.focus()
      input.select?.()
    })()`)
    await command("Input.insertText", {text})
  }

  await command("Emulation.clearDeviceMetricsOverride")
  await visit("/configure/data")
  await until("declarations editor", () => evaluate("!!document.querySelector('#bill-of-materials #aibom-document-form')"))
  await type("#aibom-org-name", "Browser Org")
  await type("#aibom-org-url", "https://browser.example")
  await type("#aibom-subject-name", "Browser assistant")
  await type("#aibom-subject-version", "2026.12")
  await evaluate(`(() => {
    const select = document.querySelector("#aibom-default-tlp")
    select.value = "GREEN"
    select.dispatchEvent(new Event("change", {bubbles: true}))
  })()`)
  await click("#aibom-document-stage")
  await until("document staged", () => evaluate("!!document.querySelector('#review-bar-save')"))

  // The hosted backend's row opens, and its region and evidence stage too.
  const row = await evaluate(`(() => {
    const item = [...document.querySelectorAll("#aibom-suppliers > li")]
      .find(li => li.querySelector("summary")?.textContent.includes("browser-hosted"))
    item.querySelector("details").open = true
    return item.querySelector("form").id
  })()`)
  const suffix = row.replace("aibom-supplier-form-", "")
  // The fixture's backend is not in the topology: its declaration stays,
  // marked as such.
  assert.match(await evaluate(`document.querySelector("#aibom-supplier-orphan-${suffix}")?.textContent || ""`),
    /No longer configured/)
  await type(`#aibom-region-${suffix}`, "eu-west-1")
  await type(`#aibom-region-ref-${suffix}`, "DOC-1")
  await click(`#aibom-supplier-stage-${suffix}`)
  await until("two changes staged", () => evaluate("/2/.test(document.querySelector('#review-bar-count')?.textContent || '')"))

  const evidence = process.env.IXWAY_BROWSER_EVIDENCE
  async function shoot(name) {
    if (!evidence) return
    await mkdir(evidence, {recursive: true})
    const {data} = await command("Page.captureScreenshot", {format: "png", captureBeyondViewport: false})
    await writeFile(join(evidence, name + ".png"), Buffer.from(data, "base64"))
  }

  async function at(width, theme) {
    await command("Emulation.setDeviceMetricsOverride", {width, height: 900, deviceScaleFactor: 1, mobile: false})
    await click("#theme-" + theme)
    await until(theme + " theme", () => evaluate(`document.documentElement.dataset.theme === "${theme}"`))
    assert.equal(await evaluate("document.documentElement.scrollWidth <= innerWidth"), true,
      `no sideways scroll at ${width}px`)
  }

  for (const [width, theme] of [[1440, "light"], [1440, "dark"], [390, "light"], [390, "dark"]]) {
    await at(width, theme)
    await evaluate("document.querySelector('#bill-of-materials').scrollIntoView({block: 'start', behavior: 'instant'})")
    await shoot(`editor-${width}-${theme}`)
  }
  await command("Emulation.clearDeviceMetricsOverride")

  await click("#review-bar-save")
  await until("declarations saved", () => evaluate(
    "!document.querySelector('#review-bar-save') && document.querySelector('#aibom-org-name')?.value === 'Browser Org'"))

  await visit(page)
  await until("about this bill", () => evaluate(
    "document.querySelector('#aibom-about-author')?.textContent.includes('Browser Org')"))
  assert.match(await evaluate("document.querySelector('#aibom-about-subject').textContent"), /Browser assistant 2026\.12/)
  assert.match(await evaluate("document.querySelector('#aibom-about-tlp').textContent"), /TLP:GREEN/)
  assert.ok(await evaluate("!!document.querySelector('#aibom-edit-declarations')"), "the owner may edit them")
  assert.equal(await evaluate("document.querySelector('#aibom-export-tlp').value"), "GREEN",
    "the chooser starts at the declared marking")

  for (const [width, theme] of [[1440, "light"], [1440, "dark"], [390, "light"], [390, "dark"]]) {
    await at(width, theme)
    await evaluate("document.querySelector('#aibom-about').scrollIntoView({block: 'start', behavior: 'instant'})")
    await shoot(`about-${width}-${theme}`)
    await evaluate("document.querySelector('#aibom-export').scrollIntoView({block: 'start', behavior: 'instant'})")
    await click("#aibom-export-open")
    await until("chooser open", () => evaluate("document.querySelector('#aibom-export').open"))
    await shoot(`export-chooser-${width}-${theme}`)
    await evaluate("document.querySelector('#aibom-export').open = false")
  }
  await command("Emulation.clearDeviceMetricsOverride")
}
