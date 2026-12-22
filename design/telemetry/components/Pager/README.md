Page through long lists: a range summary, page controls and a page size.

**In ixway:** `lib/ixway_web/components/pagination.ex#pager`.

## Usage

- Left: "1–25 of 400" in tabular figures.
- Right: first, previous, "Page N of M", next and last as icon buttons in a daisy `join`, then a "Rows" select. The ends are disabled rather than removed, so the buttons never shift under the cursor.
- The strip is not numbered. A numbered strip needs an elision rule that is arbitrary at a few hundred rows; "Page 3 of 19" reads the same at any size. (The card's first draft numbered pages.)
- Pages are `phx-click` events, not `patch` links, so a page is not a URL. The state lives in the LiveView.
- The control renders only when the list is longer than the smallest page size.

## LiveView

```heex
<.pager meta={@meta} table="requests" />
```
`meta` comes from `Pagination.meta/2`.
