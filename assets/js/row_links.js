// A table row that drills somewhere is clickable as a whole.
//
// The template marks the link that represents the row's subject with
// `data-row-link`; this one delegated listener turns a click anywhere else in
// that row into a click on the link. Going through `link.click()` rather than
// reading the href means LiveView's own `navigate`/`patch` handling runs, so
// the row behaves exactly as the link does. A `phx-click` on the `<tr>` used
// to do this and raced with the inner links: a click on one fired both.
//
// A click inside a popover (a row's ⋯ menu, an (i)) is left alone too: the
// popover renders in the top layer, away from the row, but its events still
// bubble through the row it sits in.
//
// Keyboard users already have the link itself, so the row gets no tabindex
// and no key handler. Only the first marked link of a row counts, and only
// one whose nearest `tr` is that row, so a nested table's marker never makes
// its outer row clickable.

export const INTERACTIVE =
  "a, button, input, select, textarea, label, summary, [role=button], [role=link], [contenteditable], [phx-click], [popover]"

// The row's link, or null. `target.closest` and `row.querySelectorAll` are the
// only DOM the core needs.
export function rowLink(target) {
  const row = target?.closest?.("tr")
  if (!row) return null
  for (const link of row.querySelectorAll("a[data-row-link]")) {
    if (link.closest("tr") === row) return {row, link}
  }
  return null
}

// What a click or auxclick should do: "navigate", "tab", or null (leave it).
export function rowAction(event, selection) {
  if (event.defaultPrevented) return null
  if (event.type === "auxclick" ? event.button !== 1 : event.button !== 0) return null
  if (event.target?.closest?.(INTERACTIVE)) return null
  const found = rowLink(event.target)
  if (!found) return null
  if (selection && !selection.isCollapsed && found.row.contains(selection.anchorNode)) return null
  if (event.type === "auxclick") return {...found, action: "tab"}
  return {...found, action: event.ctrlKey || event.metaKey ? "tab" : "navigate"}
}

export function handleRowClick(event, win = window) {
  const hit = rowAction(event, win.getSelection?.())
  if (!hit) return
  if (hit.action === "tab") {
    event.preventDefault()
    win.open(hit.link.getAttribute("href"), "_blank", "noopener")
  } else {
    hit.link.click()
  }
}

export function installRowLinks(doc = document) {
  doc.addEventListener("click", event => handleRowClick(event))
  doc.addEventListener("auxclick", event => handleRowClick(event))
}
