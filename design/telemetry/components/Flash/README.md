A toast notice in the bottom-right corner. Every toast dismisses after 4.5 seconds and uses a contrasting surface in both themes.

**In ixway:** `lib/ixway_web/components/core_components.ex#flash`, drawn by `lib/ixway_web/components/layouts.ex#flash_group`.

## Usage

- `ix-flash-info` (◌) and `ix-flash-error` (✕, error border). The glyph is the class's `::before`; the title carries the word and the message uses the contrasting text color. Don't add a glyph in the template.
- Errors use `role="alert"`; info uses `role="status"`.
- Click anywhere to dismiss, as before (`lv:clear-flash`). There is also a close button.

## LiveView

```heex
<.flash kind={:error} title="Provider unreachable" flash={@flash} />
```
