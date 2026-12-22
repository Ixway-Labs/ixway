A row's ⋯ menu: every act a row offers beyond its primary action, named.

**In ixway:** `lib/ixway_web/components/controls.ex#row_menu` (a native popover; placement, arrow keys and closing on an item in `assets/js/popovers.js`).

## The row-interaction rule

Every table and list of rows works the same way:

- **A row's click runs its primary action.** An editable row opens its editor; a row that drills opens its subject (`data-row-link`, see DataTable). A row never navigates somewhere its click did not announce.
- **Everything else goes in ⋯.** Secondary acts (rotate, disable, revoke) and any second destination ("View requests", "Open in Data Explorer") are named items in this menu. A navigation is an item, not a hidden row click.
- **No inline button clusters in rows.** At most the ⋯ button sits in the row's last cell. A single drill glyph (`drill/1`) may stay where the row has no other action.

## Usage

- The trigger is `btn btn-ghost btn-xs btn-square` with `hero-ellipsis-horizontal`, named by the required `label` ("Actions for key ci-runner"), which also names the menu. Use the horizontal ellipsis everywhere, never the vertical one.
- The menu is a daisyUI `menu menu-sm` on a `popover="auto"` list, so it renders in the top layer: a table's `overflow-x-auto`, a panel's corners or a dialog never clip it. It hangs from the button's end edge by default (`align={:start}` for the start edge), opens below, and flips above near the bottom of the viewport.
- Keyboard: Enter or Space opens it and focuses the first item; the arrow keys, Home and End move between items; Escape closes it and focus returns to the button; Tab closes it and moves on from the button. An outside click closes it.
- Items are real `<button>`s (`click`, `values`, `target`) or links (`navigate`, `href`). Running one closes the menu.
- Clicks inside the menu never reach the row: `assets/js/row_links.js` leaves popovers alone.
- Every item has an icon column. An item without `icon` renders an icon-width spacer (`ix-row-menu-gap`), so labels align in a mixed menu.
- A `danger` item reads in the error colour, and its label names the act ("Revoke key", "Delete route"), so the word carries it, not colour alone. Give it a `confirm` question where the act cannot be undone.
- A `disabled` item stays listed so the reader sees what exists; say why somewhere on the row.
- No shadow: a `line-strong` border on `base-100`, like an InfoTip.

## LiveView

```heex
<Controls.row_menu id={"key-#{key.id}-menu"} label={"Actions for key #{key.name}"}>
  <:item label="View requests" icon="hero-magnifying-glass" navigate={Drill.to({:key, key.id})} />
  <:item label="Rotate" click="rotate" values={%{id: key.id}} />
  <:item label="Revoke key" click="revoke" values={%{id: key.id}} danger confirm={"Revoke #{key.name}?"} />
</Controls.row_menu>
```
