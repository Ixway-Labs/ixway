// Exercise the publisher's review and the archive as the signed-in operator.
import assert from "node:assert/strict"
import {randomUUID} from "node:crypto"

export async function exerciseNews({visit, fill, click, evaluate, until}) {
  await visit("/me")
  const badge = "#product-news-open .tayori-badge"
  const initial = await until("outstanding notifications", () =>
    evaluate(`document.querySelector(${JSON.stringify(badge)})?.textContent.trim()`))
  assert.ok(Number(initial) > 0)
  await evaluate(`
    window.dashboardHeader = document.getElementById("top-bar")
    window.dashboardSidebar = document.getElementById("nav-sidebar")
    window.notificationBadge = document.querySelector(${JSON.stringify(badge)})
    window.badgeChanges = new Set()
    const badgeObserver = new MutationObserver(() => {
      window.badgeChanges.add(document.querySelector(${JSON.stringify(badge)})?.textContent.trim() ?? null)
    })
    badgeObserver.observe(document.body, {childList: true, subtree: true, characterData: true})
  `)
  assert.equal(await evaluate(`
    !!window.dashboardHeader && !!window.dashboardSidebar &&
    !document.getElementById("explore-open").hasAttribute("aria-current")
  `), true)
  await click("#explore-open")
  await until("live navigation to Explore", () => evaluate(
    "location.pathname === '/explore' && !!document.querySelector('[data-phx-main].phx-connected')"))
  assert.equal(await evaluate(`
    window.dashboardHeader === document.getElementById("top-bar") &&
    window.dashboardSidebar === document.getElementById("nav-sidebar") &&
    document.getElementById("explore-open").getAttribute("aria-current") === "page"
  `), true, "the mounted shell marks Explore as the current page")
  assert.deepEqual(await evaluate("Array.from(window.badgeChanges)"), [initial])

  assert.equal(await evaluate(`window.notificationBadge === document.querySelector(${JSON.stringify(badge)})`), true)
  await click("#product-news-open")
  await until("destination notifications open", () => evaluate(
    "document.querySelector('#product-news-open').getAttribute('aria-expanded') === 'true'"))

  const title = "Maintenance " + randomUUID()
  await visit("/news")
  await fill('#publish-news [name="news[title]"]', title)
  await fill('#publish-news [name="news[body]"]', "**Drain** the gateway.")
  await click("#publish-news button[type=submit]")
  await until("formatted news preview", () => evaluate(
    "document.querySelector('#news-preview strong')?.textContent === 'Drain'"))
  assert.equal(await evaluate("document.querySelector('#news-preview').innerText.includes('All signed-in readers')"), true)
  assert.equal(await evaluate(`document.querySelector('#news-archive').textContent.includes(${JSON.stringify(title)})`), false)
  await click("#confirm-publish-news")
  await until("published update in the readers' archive", () => evaluate(
    `document.querySelector('#news-archive').textContent.includes(${JSON.stringify(title)})`))
  console.log("Chrome verified the rendered preview, audience and publication of an operator update.")
}
