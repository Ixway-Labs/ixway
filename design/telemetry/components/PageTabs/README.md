Tabs that switch between pages of one subject (a group of related dashboard pages).

**In ixway:** `lib/ixway_web/components/layouts.ex#page_tabs`.

## Usage

- A `<nav id="page-tabs" class="tabs ix-tabs" aria-label="… pages">` of links. Each tab is its own page, so tabs are `navigate` links.
- They are navigation links, not ARIA tabs, so the current one carries `aria-current="page"` and daisy `tab-active`, not `aria-selected`. `aria-selected` is not valid on a plain link. `app.css` gives `.ix-tab[aria-current="page"]` the same underline as `[aria-selected="true"]`: 3px lime (dark) / ink (light).
- The strip is derived from the sidebar's group, so a page's tabs and its sidebar entry always agree. The group's entry in the sidebar is `aria-current="true"` while a tab is current.
- Pass `current_scope` for a group with different disclosure requirements. Its tabs follow the same admission as the sidebar; a single available page needs no strip.
- Where tabs are real ARIA tabs of one page, as on the session page, use `role="tablist"` and `aria-selected`.

## LiveView

```heex
<Layouts.page_tabs active={:turns} filter={@filter} />
```
