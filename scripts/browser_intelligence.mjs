import assert from "node:assert/strict"
import {createServer} from "node:http"

export async function exerciseIntelligence({visit, fill, click, evaluate, until, command}, checkKeyState) {
  const name = "browser-" + crypto.randomUUID()
  const model = "fixture-chat"
  const requests = []
  const engine = createServer(async (req, res) => {
    const path = new URL(req.url, "http://localhost").pathname
    requests.push([req.method, path])
    res.setHeader("Content-Type", "application/json")
    if (req.method === "GET" && path === "/v1/models") {
      res.end(JSON.stringify({data: [{id: model}]}))
    } else if (req.method === "POST" && path === "/v1/chat/completions") {
      const chunks = []
      for await (const chunk of req) chunks.push(chunk)
      const input = JSON.parse(Buffer.concat(chunks))
      const message = {role: "assistant", content: JSON.stringify({p_solve: 0.8})}
      res.end(JSON.stringify({id: "chatcmpl-browser", object: "chat.completion", model: input.model,
        choices: [{index: 0, message, finish_reason: "stop"}],
        usage: {prompt_tokens: 35, completion_tokens: 8, total_tokens: 43}}))
    } else {
      res.writeHead(404)
      res.end("{}")
    }
  })
  await new Promise(resolve => engine.listen(0, "127.0.0.1", resolve))
  const address = "http://127.0.0.1:" + engine.address().port
  try {
    await visit("/configure/setup")
    await click("#setup-where-labeling")
    await until("Intelligence overview", () => evaluate("!!document.querySelector('#intel-feature-ask')"))
    await click("#theme-system")
    await command("Emulation.setDeviceMetricsOverride", {width: 390, height: 844, deviceScaleFactor: 1, mobile: true})
    for (const theme of ["dark", "light"]) {
      await command("Emulation.setEmulatedMedia", {features: [{name: "prefers-color-scheme", value: theme}]})
      await until(theme + " overview", () => evaluate(`document.documentElement.dataset.theme === ${JSON.stringify(theme)}`))
      assert.equal(await evaluate("document.documentElement.scrollWidth <= innerWidth"), true)
      assert.equal(await evaluate("(t => t.scrollWidth <= t.clientWidth)(document.querySelector('#intelligence-status').parentElement)"), true,
        "The status table must fit a phone without sideways scrolling")
      assert.ok(await evaluate("document.querySelector('#intel-open-labels').getBoundingClientRect().right <= innerWidth"),
        "Each row's Settings control must stay on screen on a phone")
    }
    // Choose connection is in the Ask row's ⋯ menu; reach it by keyboard.
    // A button activates on a key press that carries text; a link on the raw key down.
    const enter = async type => {
      await command("Input.dispatchKeyEvent", {type, key: "Enter", code: "Enter", windowsVirtualKeyCode: 13,
        ...(type === "keyDown" ? {text: "\r"} : {})})
      await command("Input.dispatchKeyEvent", {type: "keyUp", key: "Enter", code: "Enter", windowsVirtualKeyCode: 13})
    }
    await evaluate("document.querySelector('#intel-menu-ask-button').focus()")
    await enter("keyDown")
    // Opening the menu moves focus to its first item, Choose connection.
    await until("Ask row menu", () => evaluate("document.activeElement?.id === 'intel-choose-ask'"))
    await enter("rawKeyDown")
    await click("#intel-kind-network")
    await fill("#intel-name", name)
    await fill("#intel-endpoint", address)
    await until("model discovery enabled", () => evaluate("!document.querySelector('#intel-list-models').disabled"))
    await click("#intel-list-models")
    await until("served model", () => evaluate("!!document.querySelector('#intel-discovered-models option[value=fixture-chat]')"))
    await fill("#intel-model", model)
    assert.equal(await evaluate("document.querySelector('input[value=ask]').checked"), true)
    await click("input[value=ask]")
    await click("#intel-review")
    await until("connection review", () => evaluate("!!document.querySelector('#review-dialog-save')"))
    assert.equal(await evaluate("document.querySelector('#review-dialog').innerText.includes(" + JSON.stringify(address) + ")"), true)
    await click("#review-dialog-save")
    await click(`#intel-sources a[href*="use=${name}"]`)
    assert.ok(["missing", "ready"].includes(checkKeyState), "Fixture check-key authority is unavailable")
    if (checkKeyState === "missing") {
      await click("#intel-prepare-check")
      await until("check key review", () => evaluate("document.querySelector('#review-dialog')?.innerText.includes('six synthetic calls')"))
      assert.deepEqual(requests, [["GET", "/v1/models"]])
      await click("#review-dialog-save")
    }
    await until("compatibility checks prepared", () => evaluate("document.querySelector('#intel-check-routing')?.disabled === false"))
    assert.deepEqual(requests, [["GET", "/v1/models"]])
    await click("#intel-check-routing")
    await until("settled synthetic forecast", () => evaluate("document.querySelector('#intel-checks')?.innerText.includes('valid classifier forecast')"))
    assert.deepEqual(requests, [["GET", "/v1/models"], ["POST", "/v1/chat/completions"]])
    await command("Emulation.clearDeviceMetricsOverride")
    await click("input[value=ask]")
    await click("#intel-review")
    await until("Ask consent", () => evaluate("document.querySelector('#review-dialog')?.innerText.includes('Stored-content access is off')"))
    await click("#review-dialog-save")
    await until("Ask assignment saved", () => evaluate("!document.querySelector('#review-dialog') && !document.querySelector('#review-bar-save')"))
    await visit("/configure/intelligence")
    assert.equal(await evaluate("document.querySelector('#intel-feature-ask').innerText.includes('Off')"), false)
    assert.equal(requests.length, 2, "Activation made an unexpected inference call")
    await command("Emulation.setEmulatedMedia", {features: []})
    console.log("Chrome verified Intelligence discovery, private connection review, synthetic routing check and Ask activation.")

    // Local fingerprinting: choosing a listed model from the picker stages
    // the commit it is pinned to beside it; nothing is saved here.
    await visit("/configure/intelligence?tab=local")
    await until("local readiness line", () => evaluate("!!document.querySelector('#settings-readiness-intel')"))
    await click("#setting-intel-model_repo [role=combobox]")
    await until("listed models", () => evaluate(
      "[...document.querySelectorAll('#setting-intel-model_repo [role=option]')].some(o => o.innerText.includes('all-MiniLM-L12-v2'))"))
    await evaluate("[...document.querySelectorAll('#setting-intel-model_repo [role=option]')].find(o => o.innerText.includes('all-MiniLM-L12-v2')).click()")
    await until("pinned revision staged", () => evaluate(
      "document.querySelector('#setting-intel-model_revision')?.dataset.dirty === 'true' && document.querySelector('#setting-intel-model_revision select').value === 'a50ef00143b4d5391434df20ae11632588ac25be'"))
    assert.equal(await evaluate("document.documentElement.scrollWidth <= innerWidth"), true)
    await click("#review-bar-discard")
    await until("draft discarded", () => evaluate("!document.querySelector('#review-bar-save')"))
    console.log("Chrome verified the embedding model picker stages its pinned revision.")
  } catch (error) {
    const detail = await evaluate("document.querySelector('#intel-form-error')?.innerText || document.querySelector('#intel-checks')?.innerText || document.querySelector('#intel-model-help')?.innerText")
    throw new Error([error.message, detail, JSON.stringify(requests)].filter(Boolean).join(" · "), {cause: error})
  } finally {
    engine.closeAllConnections()
    await new Promise(resolve => engine.close(resolve))
  }
}
