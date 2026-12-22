Settings › Organization: the unit tree, the people, and the activity no one is assigned.

**In ixway:** three tab modules hosted by `lib/ixway_web/live/configure/organization_area.ex`: `org_units.ex` (Units), `org_people.ex` (People) and `org_unassigned.ex` (Unassigned Activity), over one read in `org_directory.ex`. Account roles, grants and invitations are separate under Settings › Access.

## Usage

- Each tab is one `.panel` with an Add button in its header (AddButton) and a `table table-sm` whose rows follow the RowMenu rule: a row's click opens its editor dialog (`editor_surface`), and everything else is a named ⋯ item. Navigation to Workforce is the item "Open on Workforce", never the row click.
- **Units** is the tree as expandable rows: top-level units first, a chevron button (`aria-expanded`) shows or hides a unit's children, indented beneath it. Columns: Name, Kind, Members (direct, with "N incl. sub-units" muted beneath), Spend and Requests over 30 days (sub-units included), Roster as a word ("Full list" or "Partial list") with an InfoTip in the header, and ⋯.
- **People**: a filter row (search, unit, kind, Show retired), then Name with its kind word, Unit as a path ("Engineering › Platform"), Sign-in account, Linked identities, Spend 30 days, Status as a word, ⋯. The Edit person dialog holds the unit (a move from today, said in a sentence under the picker), the sign-in account and the linked identities.
- **Unassigned Activity**: identity (kind in words, value in mono), Requests, Spend, Last seen, ⋯ with "Assign to person…". Empty reads "All activity is attributed".
- Every picker in the dialogs is `Controls.field_picker`, so Kind and Parent behave alike.
- A reader without `configure_organization` sees the tables and can open a dialog; its fields sit in a disabled `fieldset` and the write items are disabled.

## LiveView

```heex
<tr id={"unit-#{unit.id}"}>
  <td>
    <button id={"unit-#{unit.id}-toggle"} aria-expanded="true" phx-click="org_toggle_unit">…</button>
    <.link id={"unit-#{unit.id}-edit"} data-row-link phx-click="org_edit_unit" phx-value-id={unit.id}>{unit.name}</.link>
  </td>
  …
  <td><Controls.row_menu id={"unit-#{unit.id}-menu"} label={"Actions for #{unit.name}"}>…</Controls.row_menu></td>
</tr>
```
