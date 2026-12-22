// Operator journeys use disposable accounts, a private mail sink, and one app credential.
import assert from "node:assert/strict"
import {randomUUID} from "node:crypto"

export async function exerciseAccountOperations({visit, fill, click, evaluate, until}, fixtures) {
  const {key, keyName, member, memberEmail, owner} = fixtures
  const exists = selector => evaluate(`!!document.querySelector(${JSON.stringify(selector)})`)
  const text = selector => evaluate(`document.querySelector(${JSON.stringify(selector)})?.innerText ?? ""`)
  const waitFor = (selector, value) => until(selector, async () => (await text(selector)).includes(value))

  await visit("/configure/instance?tab=integrations")
  await waitFor("#integration-mail", "private operator mailbox")
  assert.equal(await exists("#test-account-mail"), false)
  await click("#refresh-webhook-deliveries")
  await waitFor("#webhook-deliveries", "No delivery receipts yet.")

  await visit("/configure/access")
  await click("#access-invite-open")
  const address = "invite-" + randomUUID() + "@example.invalid"
  await fill('#access-invite input[type=email]', address)
  assert.equal(await exists("#access-email-invitation"), false)
  await click("#access-create-invitation")
  await until("private invitation available once", () => exists("#access-invitation-link"))
  await click("#access-dismiss-invitation")
  await until("one-time invitation dismissed", async () => !(await exists("#access-invitation-link")))
  await waitFor("#access-invitations-panel", address)

  await fill("#access-search input[type=search]", memberEmail)
  await click("#access-user-" + member + "-open")
  await click("#access-offboarding-open-" + member)
  await waitFor("#access-offboarding-summary", memberEmail)
  await waitFor("#access-offboarding-keys", keyName)
  await click("#access-handoff-" + key)
  await until("custody editor for the reviewed application key", () => exists("#key-editor[open] #edit-inference-custodian"))
  assert.equal(await evaluate("document.querySelector('#edit-inference-custodian').value"), member)
  await click("#edit-inference-custodian-picker [role=combobox]")
  await until("replacement custodian option", () => evaluate(
    `!![...document.querySelectorAll('#edit-inference-custodian-picker [role=option]')].find(el => el.textContent.includes(${JSON.stringify(fixtures.ownerEmail)}))`))
  await evaluate(`[...document.querySelectorAll('#edit-inference-custodian-picker [role=option]')].find(el => el.textContent.includes(${JSON.stringify(fixtures.ownerEmail)})).click()`)
  assert.equal(await evaluate("document.querySelector('#edit-inference-custodian').value"), owner)
  await click("#key-edit-form button[type=submit]")
  await until("custody editor saved", async () => !(await exists("#key-editor")))

  await visit("/me/keys")
  await fill("#api-key-filter input[type=search]", keyName)
  for (const action of ["rotate", "revoke"]) {
    await click("#key-" + action + "-" + key)
    await waitFor("#key-lifecycle-review[open]", keyName)
    await waitFor("#key-lifecycle-review", fixtures.ownerEmail)
    await click("#key-lifecycle-review-cancel")
    await until("credential review cancelled", async () => !(await exists("#key-lifecycle-review")))
  }
  assert.ok(await exists("#key-rotate-" + key))
  console.log("Chrome verified private mail, webhook history refresh, one-time invitation, app custody handoff and credential review cancellation.")
}
