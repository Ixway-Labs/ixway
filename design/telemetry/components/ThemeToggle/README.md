The three-way theme switch: system, light, dark.

**In ixway:** `lib/ixway_web/components/layouts.ex#theme_toggle` with `assets/js/theme.js`.

## Usage

- Segmented pill on `base-150`; the pressed segment is a raised `base-100` chip. System is pressed whenever `data-theme-source="system"`.
- Uses the `hero-computer-desktop-micro`, `hero-sun-micro` and `hero-moon-micro` icons; the preview uses glyphs only because it has no icon set.
- Lives at the foot of the sidebar, not in the header. Signed-out pages put it under the card.
- Keep `aria-pressed` and `aria-label` on each button. The theme lives in the browser, so the server renders "system" pressed and `app.js` corrects it; `phx-update="ignore"` is what lets that stand.

## LiveView

```heex
<div id="theme-toggle" class="ix-theme" role="group" aria-label="Theme" phx-update="ignore">
  <button id="theme-system" type="button" phx-click={JS.dispatch("phx:set-theme")} data-phx-theme="system" aria-label="System theme" aria-pressed="true">…</button>
</div>
```
