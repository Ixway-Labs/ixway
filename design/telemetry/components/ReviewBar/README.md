The one save convention for a Configure page: what is staged, and the way to save it.

**In ixway:** `lib/ixway_web/live/configure/review.ex#bar` and `#dialog` (the dialog is `editor_surface`, narrow). The bar is `ix-review-bar`; its buttons are daisyUI `btn`. Hook `ReviewGuard` in `assets/js/review_guard.js`.

## Usage

- Editing a setting stages it; nothing saves on its own, toggles included (ADR-0248 decision 2). A staged row shows its new value, `● unsaved` and Undo.
- The bar appears only while the page holds a draft. It says the count as a word ("● 3 unsaved changes"), where the draft lives, and how many more are staged on the area's other tabs. Then Discard (ghost), Review (outline) and Save (primary, last).
- The draft belongs to one page (area and tab). Moving between tabs keeps it, and the tab list marks a page that holds one. Leaving Configure asks first.
- Review opens the dialog: each change as before → after in the control's own terms (on/off, 7 days, No limit), and Unstage. A destructive or wide-reaching change names its consequence under it, in the warning colour with a word, never colour alone.
- An editor of its own (a typed form, a price row, a route price) stages through the same draft: `Review.stage_value/4` for a setting it builds, `Review.stage_object/2` for anything else (`IxwayWeb.Configure.ReviewObject`). Its changes look and save like any other; there is no second Save on the editor.
- Settings › Access is not a `SettingsLive` page, so its Projects tab keeps a draft of its own (`IxwayWeb.Configure.ProjectsTab`) and draws this bar and dialog with the same events; its Save runs the draft as one checked command and carries it through sign-in the same way.
- Save commits the whole draft through the checked write path as one. If one change is refused, nothing is saved, the dialog names that change, and the draft stays as it was.
- A lapsed sign-in turns the dialog's Save into its verification step: password and authenticator code, or the identity provider. The draft is carried through sign-in and saved after it.
- The bar is sticky at the bottom of the page and wraps at phone width; never fixed over the page's own controls.

## LiveView

```heex
<Review.bar :if={@draft != %{}} count={map_size(@draft)} label="Instance › System" others={1} />
<Review.dialog :if={@review} mode={@review} entries={Review.entries(@draft)}
  refusal={@review_refusal} return_to={@review_return} trigger={@review_trigger} scope={@current_scope} />
```
