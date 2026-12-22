The main navigation column: wordmark, space overviews, grouped links and Settings.

**In ixway:** `lib/ixway_web/components/layouts.ex#app` (the `ix-nav` sidebar), with the private `#nav_link` and `#brand`.

## Usage

- Width `sidebar-width` (14rem). Groups are titled `ix-nav-group` in mono uppercase; links are a daisy `menu`.
- Page popovers (InfoTip, RowMenu) render in the top layer, above the sidebar and its open drawer.
- The current page is `aria-current="page"` with `menu-active`: a lime pill in both themes. An entry that groups several pages (it owns the tab strip) is `aria-current="true"` while one of its tabs is current, and gets the same pill.
- The One Space sidebar’s space switcher (`ix-space-switcher`, a dropdown of space links) marks the selected space with `aria-current="location"`. The current page has its own highlight below the picker. In Configure no space is current.
- The sidebar footer opens Settings. The top-right account menu contains personal settings, theme, sidebar preferences and the account’s default home section.
- A space name expands its links and opens its overview. In All Spaces the adjacent chevron toggles the links and points down while expanded.
- Brand: the Shortest x mark in a 22px lime chip beside the drawn wordmark, 1.1em tall (`IxwayWeb.Logo`). Both are inline SVG in `currentColor`; the kit is `design/telemetry/brand/`.

## LiveView

```heex
<.link navigate={@href} aria-current={@current} class={@current && "menu-active"}>
  <.icon name={@entry.icon} class="size-4 shrink-0" />
  <span class="flex-1 truncate">{@entry.label}</span>
</.link>
```
