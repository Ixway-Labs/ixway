import assert from "node:assert/strict"
import {test} from "node:test"
import CredentialReceipt from "./credential_receipt.js"

test("a new receipt scrolls its heading into view before focusing it", () => {
  const calls = []
  const heading = {
    scrollIntoView: options => calls.push(["scroll", options]),
    focus: options => calls.push(["focus", options]),
  }
  CredentialReceipt.mounted.call({el: {querySelector: selector => {
    assert.equal(selector, "[data-credential-heading]")
    return heading
  }}})
  assert.deepEqual(calls, [
    ["scroll", {block: "start", behavior: "instant"}],
    ["focus", {preventScroll: true}],
  ])
  assert.equal(CredentialReceipt.updated, undefined)
})

test("a removed or incomplete receipt does not focus unrelated controls", () => {
  assert.doesNotThrow(() => CredentialReceipt.mounted.call({el: {querySelector: () => null}}))
})
