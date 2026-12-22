What a page or panel shows when it has nothing to show — and how to get something.

**In ixway:** `lib/ixway_web/components/dashboard_components.ex#empty_state`.

## Usage

- Set the reason (`:filtered`, `:window`, `:none_yet`, `:pending`, `:withheld` or `:none`). It supplies the icon. Use a short title that tells the reader what is missing.
- Add a sentence if it explains the cause. Put one next step in the `:action` slot when the reader can do something about it. Filtered results offer Clear filters by default.

## LiveView

```heex
<.empty_state reason={:filtered} title="No matching requests" />
```
