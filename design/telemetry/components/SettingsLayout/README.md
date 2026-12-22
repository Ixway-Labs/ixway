The Configure workspace: task-area tabs, a staged-review bar and a re-authentication banner for sensitive changes.

**In ixway:** `lib/ixway_web/live/settings_live.ex#render` (`/configure/<area>?tab=…`) with the `SettingsNavigation` hook (`assets/js/settings_navigation.js`). The section nav is `lib/ixway_web/live/configure/tab_nav.ex#nav`, which Access (`access_live.ex`) draws too.

## Usage

- At 80rem and above, two columns: a sticky 13rem `ix-settings-nav` and the section. Below that (laptop width included, where the app sidebar leaves a table about 500px), the nav stacks above the section and scrolls normally, so its links cannot overlap the form. The current section is `aria-current="page"` with a 3px lime bar (ink in light) on a `base-100` pill — not a filled lime block, so it reads differently from the main sidebar.
- Routing, Providers & Models and Optimization use horizontal tabs above their contents.
- Search / Ask in the header finds permitted pages, tabs, settings and configured objects. A book icon next to the area title opens the guide for the current tab.
- `ix-reauth` (`#settings-reauthenticate`) appears when the sign-in is older than the assurance window: warning edge, the rule in words (the window in minutes, whether an authenticator is needed), "Sign in again" and "Account security".
- Groups (`ix-group`) are `<details>`; the summary shows a status tag. Each group is a size container: its rows stack below 600px wide.
- The banner states the rule once; each row the viewer cannot change also says why on the row itself (see `SettingRow`).
- Tabs show their staged-change counts. The review bar belongs to the current area/tab; switching tabs keeps each draft. History Restore and specialist actions retain their own checked flows.
- No Configure page scrolls sideways at 390px. Tables scroll inside their card; a picker's list scrolls inside its panel.

## LiveView

```heex
<nav id="settings-sections" class="ix-settings-nav" aria-label="Settings sections">
  <.link :for={tab <- @area_meta.tabs} patch={IxwayWeb.Configure.tab_path(@area, tab.id)} aria-current={if(@tab == tab.id, do: "page", else: nil)}>
    {tab.label}
  </.link>
</nav>
```
