A modal editor for one row — an alias, a key, a provider.

**In ixway:** `lib/ixway_web/components/dashboard_components.ex#editor_surface` (native `<dialog>`, hook `EditDialog` in `assets/js/edit_dialog.js`).

## Usage

- `ix-dialog` on a native `<dialog>`; the backdrop is `backdrop:bg-black/50`. Title in the wide face (`ix-dialog-title`), subtitle names the subject.
- The header is sticky and carries Cancel (`cancel_label="Close"` for a read-only dialog). Width is `max-w-4xl`, not the card's 36rem: the editors hold wide forms. A dialog of a field or two (saving a view, renaming one) passes `narrow` for the card's 36rem (`max-w-xl`).
- A dialog taller than the viewport scrolls under its sticky header; `ix-dialog` clips only sideways. At phone width it keeps a 16px gutter each side.
- Fields are `<.input>`, which wraps itself in `ix-field`.
- Escape, Cancel and backdrop clicks are guarded when fields changed: the header shows "Discard your unsaved changes?" with Keep editing and Discard changes. The hook does this; keep `data-editor-cancel`, `data-editor-keep` and `data-editor-confirm`.
- A list opens its add form here from an "Add <thing>" button in the panel header (AddButton), never from a form kept open under the list.
- A failed save puts the message in an `alert alert-error` at the top of the body and leaves the dialog open.

## LiveView

```heex
<.editor_surface id="alias-editor" title="Edit alias" subtitle="fast · used by 4 keys">…</.editor_surface>
```
