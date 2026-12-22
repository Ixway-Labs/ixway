// Exercise the undeclared-price policies on Settings › Model Pricing (ADR-0300).
import assert from "node:assert/strict"

const local = "#setting-pricing-local_tokens"
const subscription = "#setting-pricing-subscription_requests"

export async function exercisePricingPolicy({visit, click, evaluate, until}) {
  await visit("/configure/pricing?tab=prices")
  await until("both pricing policies", () => evaluate(
    `!!document.querySelector(${JSON.stringify(local)}) && !!document.querySelector(${JSON.stringify(subscription)})`))

  const checked = (row) => evaluate(
    `document.querySelector(${JSON.stringify(row)} + " input[type=radio]:checked")?.getAttribute("aria-label")`)
  assert.equal(await checked(local), "$0.00")
  assert.equal(await checked(subscription), "Unpriced")
  assert.equal(await evaluate(
    "document.querySelector('#prices-pricing-note-policy').innerText.includes('subscription requests are unpriced')"), true)

  await click(`${subscription} input[aria-label="Estimated API spend"]`)
  await until("the staged policy in the review bar", () => evaluate("!!document.querySelector('#review-bar-save')"))
  await click("#review-bar-save")
  await until("the saved subscription policy", () => evaluate(
    "document.querySelector('#prices-pricing-note-policy').innerText.includes(\"estimated at the model's API list price\")"))
  assert.equal(await checked(subscription), "Estimated API spend")
  console.log("Chrome staged and saved the subscription pricing policy from Model Pricing, and the pricing note followed it.")
}
