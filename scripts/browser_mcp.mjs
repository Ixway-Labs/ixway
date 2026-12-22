// A server declared to a provider, on the MCP pages, in both themes and at phone width.
import assert from "node:assert/strict"

export async function exerciseMCP({visit, click, evaluate, until, command}) {
  const row = "#mcp-servers-table a[href^='/agents/mcp-servers/~anthropic-']"

  for (const [width, theme] of [[1440, "dark"], [390, "light"]]) {
    await command("Emulation.setDeviceMetricsOverride", {width, height: 900, deviceScaleFactor: 1, mobile: false})
    await visit("/agents/mcp-servers")
    await click("#theme-" + theme)
    await until("declared server listed", () => evaluate(
      `document.documentElement.dataset.theme === "${theme}" &&
        document.querySelector("#mcp-servers-table")?.innerText.includes("Declared to Anthropic") &&
        !!document.querySelector("${row}")`))
    assert.equal(await evaluate(
      `document.querySelector("#mcp-servers-table").innerText.includes("https://mcp.browser-fixture.example")`), true)
    assert.equal(await evaluate("document.body.innerText.includes('browser-fixture-token')"), false)
    assert.equal(await evaluate("document.documentElement.scrollWidth <= innerWidth"), true,
      "The servers page scrolls sideways at " + width + "px")

    await click(row)
    await until("declared server page", () => evaluate(
      `location.pathname.startsWith("/agents/mcp-servers/~anthropic-") &&
        !!document.querySelector("#mcp-server-connection-0")`))
    const line = await evaluate(`document.querySelector("#mcp-server-connection-0").innerText`)
    for (const part of ["Declared to Anthropic", "https://mcp.browser-fixture.example", "public",
      "token sent", "no provider call seen"]) {
      assert.ok(line.includes(part), "Connection line lacks " + part + ": " + line)
    }
    assert.equal(await evaluate(
      "document.querySelector('#mcp-server-figures').innerText.toLowerCase().includes('connected')"), false)
    assert.equal(await evaluate("document.body.innerText.includes('/mcp?')"), false)
    assert.equal(await evaluate("document.documentElement.scrollWidth <= innerWidth"), true,
      "The server page scrolls sideways at " + width + "px")

    // The way back is a keyboard-reachable link.
    await evaluate("document.querySelector('#mcp-server-back').focus()")
    assert.equal(await evaluate("document.activeElement.id"), "mcp-server-back")
  }
  await command("Emulation.clearDeviceMetricsOverride")
  console.log("Chrome verified a provider-declared MCP server's row and page in both themes and at phone width.")
}
