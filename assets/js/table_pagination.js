// Progressive paging for native tables. DataTable and backend-paged tables
// explicitly opt out with data-pagination="server". All rows remain in DOM,
// so server sorting/filtering still runs over the same full population.
export function rowGroups(rows) {
  const groups = []
  for (const row of rows) {
    const detail = row.cells?.length === 1 && row.cells[0].colSpan > 1
    if (detail && groups.length) groups.at(-1).push(row)
    else groups.push([row])
  }
  return groups
}

export function pageGroups(groups, page, size) {
  const pages = Math.max(1, Math.ceil(groups.length / size))
  page = Math.max(1, Math.min(page, pages))
  return {page, pages, visible: new Set(groups.slice((page - 1) * size, page * size).flat())}
}

// LiveView may update only a row's classes; preserve the browser's slice
// until a changed population is observed and paged again.
export function keepTablePage(from, to) {
  if (from.tagName === "TR" && to.tagName === "TR" && from.classList.contains("ix-page-hidden")) {
    to.classList.add("ix-page-hidden")
  }
}

export function installTablePagination(doc = document) {
  const states = new Map()
  const dirty = new Set(doc.querySelectorAll("table:not([data-pagination])"))
  let queued = false
  const refresh = () => {
    queued = false
    for (const [table, state] of states) {
      if (!table.isConnected || table.hasAttribute("data-pagination")) {
        state.nav.remove()
        for (const row of Array.from(table.tBodies).flatMap(body => Array.from(body.rows))) row.classList.remove("ix-page-hidden")
        states.delete(table)
      } else if (!state.nav.isConnected) dirty.add(table)
    }
    const tables = Array.from(dirty)
    dirty.clear()
    for (const table of tables) {
      if (!table.isConnected || table.hasAttribute("data-pagination")) continue
      const rows = Array.from(table.tBodies).flatMap(body => Array.from(body.rows))
      const groups = rowGroups(rows)
      let state = states.get(table)
      if (!state && groups.length <= 25) continue
      if (!state) {
        const nav = doc.createElement("nav")
        nav.className = "ix-pager flex-wrap border-t border-base-300 px-4 py-3"
        nav.dataset.nativePager = ""
        nav.setAttribute("aria-label", `${table.getAttribute("aria-label") || table.id || "Table"} pages`)
        state = {page: 1, size: 25, nav, signature: null}
        states.set(table, state)
        const button = (label, step) => {
          const el = doc.createElement("button")
          el.type = "button"
          el.className = "btn btn-sm"
          el.textContent = label
          el.addEventListener("click", () => { state.page += step; dirty.add(table); refresh() })
          nav.append(el)
          return el
        }
        state.prev = button("Previous", -1)
        state.label = doc.createElement("span")
        state.label.className = "text-sm tabular-nums"
        state.label.setAttribute("aria-live", "polite")
        nav.append(state.label)
        state.next = button("Next", 1)
        const label = doc.createElement("div")
        label.className = "flex items-center gap-2 text-sm"
        label.setAttribute("role", "group")
        label.setAttribute("aria-label", "Rows per page")
        label.append("Rows")
        state.sizes = []
        for (const size of [25, 50, 100]) {
          const choice = doc.createElement("button")
          choice.type = "button"
          choice.className = "btn btn-sm"
          choice.textContent = size
          choice.addEventListener("click", () => { state.size = size; state.page = 1; dirty.add(table); refresh() })
          state.sizes.push([choice, size])
          label.append(choice)
        }
        nav.append(label)
      }
      const signature = rows.map(row => `${row.id}:${row.textContent}`).join("\u0000")
      if (signature !== state.signature) state.page = 1
      state.signature = signature
      const result = pageGroups(groups, state.page, state.size)
      state.page = result.page
      for (const row of rows) row.classList.toggle("ix-page-hidden", !result.visible.has(row))
      const hidden = groups.length <= 25
      if (state.nav.hidden !== hidden) state.nav.hidden = hidden
      if (state.nav.parentElement !== table.parentElement) table.after(state.nav)
      const first = result.page === 1
      const last = result.page === result.pages
      if (state.prev.disabled !== first) state.prev.disabled = first
      if (state.next.disabled !== last) state.next.disabled = last
      for (const [choice, size] of state.sizes) {
        const pressed = String(size === state.size)
        if (choice.getAttribute("aria-pressed") !== pressed) choice.setAttribute("aria-pressed", pressed)
      }
      const text = `${(result.page - 1) * state.size + 1}–${Math.min(result.page * state.size, groups.length)} of ${groups.length} · Page ${result.page} of ${result.pages}`
      if (state.label.textContent !== text) state.label.textContent = text
    }
  }
  const observer = new MutationObserver(changes => {
    for (const change of changes) {
      const target = change.target.nodeType === 1 ? change.target : change.target.parentElement
      // Masu owns its virtual rows. Scrolling a grid must not make the native
      // fallback traverse every inserted cell looking for another table.
      if (target?.closest("[data-native-pager]") || target?.closest("[data-masu]")) continue
      const table = target?.closest("table:not([data-pagination])")
      if (table) dirty.add(table)
      for (const node of change.addedNodes) {
        if (node.nodeType !== 1 || node.hasAttribute("data-native-pager") || node.hasAttribute("data-masu")) continue
        if (node.matches("table:not([data-pagination])")) dirty.add(node)
        for (const child of node.querySelectorAll("table:not([data-pagination])")) dirty.add(child)
      }
    }
    if (!queued && (dirty.size || Array.from(states).some(([table, state]) => !table.isConnected || !state.nav.isConnected || table.hasAttribute("data-pagination")))) {
      queued = true
      queueMicrotask(refresh)
    }
  })
  observer.observe(doc.body, {childList: true, subtree: true, characterData: true, attributes: true, attributeFilter: ["data-pagination"]})
  refresh()
}
