Explore's query builder, read as a sentence: show … of … by … over … where …

**In ixway:** `lib/ixway_web/live/explore_live.ex#render` (`/explore`).

## Usage

- Each slot is an `ix-slot` label that wraps a native `<select>`; the connecting words are muted text. "+ measure", "+ split" and "+ where" are dashed `is-add` slots. The select stays a select so the form's `phx-change` and the tests keep working; `ix-slot` only draws it as a slot.
- Where-clauses are `ix-chip`s with an `ix-chip-x` remove button.
- Advanced options stay behind an "Advanced" toggle.
- The answer panel carries the shape switcher (`ix-shape`, `aria-pressed` icon buttons, one per shape the spec offers), with the row count and elapsed time beneath.
- Keep the two forms (`#explore-builder`, `#explore-filters`) exactly as they are; this is styling only.

## LiveView

```heex
<form id="explore-builder" phx-change="builder">
  <div class="ix-sentence"><span>Show</span>
    <label class="ix-slot"><select name="entity" aria-label="entity">…</select></label>
  </div>
</form>
```
