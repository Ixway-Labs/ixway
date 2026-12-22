A page's filtered address kept under a name: the per-page control in the heading, the header's *Saved views* menu, and the save dialog (ADR-0217).

**In ixway:** `lib/ixway_web/components/saved_view_components.ex#heading_control` (drawn by `page_heading`'s `views` attr), `#header_menu` (in `Layouts.app`'s header) and `#rename_dialog`; state from `IxwayWeb.SavedViews.Hook`; the full list is `/views` (`IxwayWeb.SavedViewsLive`).

## Usage

- **The heading control** sits beside the title. Off a view it reads *Saved views* with an outline bookmark. On one it reads the view's name with a solid bookmark, and gains "· modified" once the URL differs. The title never changes (O9).
- Its menu leads with what to do: *Save this view…* off a view; on a modified one *Update "name"*, *Save as new view…* and *Revert to saved*; then *Rename…* and *Delete*; then the reader's views of this page as links, and *All saved views →*.
- **The header menu** replaces the Dashboards button: every view the reader has, each with its page and window (`Spend · 30d`), and a link to `/views`. A view whose page is gone reads "Page removed" and is not a link.
- Both are `<details class="dropdown">` menus: a border on `base-100`, **no shadow**, closed by a click elsewhere or Escape (`ixway:close-menu`). A button inside closes its menu before it sends.
- **The save dialog** is the Dialog card at its 36rem width (`editor_surface narrow`). It shows exactly what is kept: the page, the window and whether it is relative ("counted from when the view opens") or fixed, the filters as chips, that the page's defaults apply, every param the page ignored as "· not saved", and who sees it ("Only me").
- In a page's own menu an item reads its window only; in the header, its page and window (`Spend · 30d`, `Personal › Requests · 7d`). The view the page is on says "current" in words; its second line uses opacity, not a colour, because the menu draws a current item inverted.
- Control text is sans (ADR-0218): no mono in the menus, the dialog or `/views`.
- Opening a view is a link to its address, nothing else. Status is words: "modified", "current", "Page removed".

## LiveView

```heex
<.page_heading title="Spend" scope={…} views={@saved_views} current_scope={@current_scope} />
```
