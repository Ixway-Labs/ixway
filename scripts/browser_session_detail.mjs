import assert from "node:assert/strict"

export async function exerciseSessionDetail({visit, evaluate, until, command}, sessionId) {
  await visit(`/sessions/${sessionId}?view=tree`)
  await until("session detail tables enhanced", () =>
    evaluate(`["tool-calls", "session-requests-table"].every(id =>
      document.querySelector("#" + id + " .masu-columns-button"))`))

  for (const width of [1610, 1440, 768, 390]) {
    await command("Emulation.setDeviceMetricsOverride", {width, height: 900, deviceScaleFactor: 1, mobile: false})
    const layout = await evaluate(`(() => {
      const tool = document.querySelector("#tool-calls-panel")
      const composition = document.querySelector("#session-composition-panel")
      const grid = tool.querySelector(".masu-grid")
      const requests = document.querySelector("#session-requests-table .masu-grid")
      const tables = [grid, requests]
      const clips = element => element.scrollWidth > element.clientWidth + 1
      const cells = (table, key) => {
        const header = table.querySelector('[role=columnheader][data-key="' + key + '"]')
        const index = header.getAttribute("aria-colindex")
        return [...table.querySelectorAll('[role=gridcell][aria-colindex="' + index + '"] .ix-grid-value')]
      }
      const resultCells = cells(grid, "result_chars")
      const requestTimes = cells(requests, "requested_at")

      return {
        sideBySide: composition.getBoundingClientRect().left > tool.getBoundingClientRect().left + 1,
        headerWidth: document.querySelector("#session-header").getBoundingClientRect().width,
        pageOverflow: document.documentElement.scrollWidth > innerWidth + 1,
        tableOverflow: tables.map(clips),
        clippedHeaders: tables.flatMap(table => [...table.querySelectorAll(".masu-label")]
          .filter(clips).map(label => label.textContent)),
        resultCount: resultCells.length,
        requestCount: requestTimes.length,
        clippedValues: [...resultCells, ...requestTimes].filter(clips).map(cell => cell.textContent.trim())
      }
    })()`)

    assert.equal(layout.sideBySide, width === 1610, `Session detail columns at ${width}px`)
    assert.equal(layout.pageOverflow, false, `Page overflow at ${width}px`)
    // The clock and Requests controls wrap below the heading rather than squeeze it.
    assert.ok(layout.headerWidth >= 300, `Session header width at ${width}px: ${layout.headerWidth}`)
    assert.deepEqual(layout.tableOverflow, [width === 390, width === 390], `Table overflow at ${width}px`)
    assert.deepEqual(layout.clippedHeaders, [], `Table headings at ${width}px`)
    assert.ok(layout.resultCount > 0)
    assert.ok(layout.requestCount > 0)
    assert.deepEqual(layout.clippedValues, [], `Result sizes and request times at ${width}px`)
  }

  await command("Emulation.clearDeviceMetricsOverride")
  console.log("Chrome verified session detail headings, tool result sizes and request times across screen widths.")
}
