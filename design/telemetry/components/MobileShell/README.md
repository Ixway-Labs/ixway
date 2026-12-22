The app below 64rem: header with menu button, drawer navigation, stacked tiles, sideways-scrolling tables, Ask full-screen.

**In ixway:** `lib/ixway_web/components/layouts.ex#app` (the daisyUI `drawer` that is `lg:drawer-open`).

## Usage

- **Header:** a sticky bar with the menu button (`#nav-open`) below `lg`. In One Space the space switcher sits below the logo in the navigation drawer. The global tools, including Search / Ask, Data Explorer, Saved views, Notifications and Docs, show their labels at `xl`. Icon-only tools retain accessible names. At wider widths the bar is 52px. There is no separate `ix-topbar`.
- **Navigation:** the sidebar (`ix-nav`) slides in as a daisy drawer over its overlay. Focus moves into it on open and back to the menu button on close. Visibility changes immediately so keyboard focus can enter; opacity animates the opening, while closing hides the drawer and its backdrop immediately.
- **Content:** one column at 16px padding. The hero stat spans the full width; other tiles go two-up. Window pickers sit on their own row.
- **Tables:** keep their columns and scroll sideways inside `ix-scroll-x`. Never squash mono ids.
- **Wide canvases** (traffic map, flame graph, replay) keep their minimum widths and scroll the same way.
- **Ask:** takes the whole screen below 64rem and closes back to the page.
- **Settings:** the section nav becomes a two-column grid above the section (`sm:grid-cols-2`).
