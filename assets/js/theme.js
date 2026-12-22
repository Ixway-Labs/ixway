// Applies the light/dark theme before first paint.
//
// This lives in its own bundle rather than inline in root.html.heex, and that
// is not a style choice. The router sends `default-src 'self'` with no
// `script-src` directive (lib/ixway_web/router.ex), and `default-src` is the
// fallback for scripts — under CSP, `'self'` never authorizes an inline
// `<script>`. The stock phx.new theme script was therefore silently dead from
// the day the CSP was added: no console error server-side, no failing test,
// just a toggle that did nothing. A same-origin file satisfies `'self'`.
//
// It is also deliberately NOT part of app.js: app.js is deferred, and a theme
// applied after first paint is a flash of the wrong theme on every page load.
(() => {
  const systemTheme = () =>
    matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light"

  const setTheme = (theme) => {
    if (theme === "system") {
      localStorage.removeItem("phx:theme")
      document.documentElement.setAttribute("data-theme", systemTheme())
      document.documentElement.setAttribute("data-theme-source", "system")
    } else {
      localStorage.setItem("phx:theme", theme)
      document.documentElement.setAttribute("data-theme", theme)
      document.documentElement.setAttribute("data-theme-source", "user")
    }
  }

  if (!document.documentElement.hasAttribute("data-theme")) {
    setTheme(localStorage.getItem("phx:theme") || "system")
  }

  // Cross-tab sync.
  window.addEventListener(
    "storage",
    (e) => e.key === "phx:theme" && setTheme(e.newValue || "system")
  )

  // Dispatched by Layouts.theme_toggle/1 via JS.dispatch, which fires the
  // event on the clicked button, so e.target carries data-phx-theme.
  window.addEventListener("phx:set-theme", (e) => setTheme(e.target.dataset.phxTheme))

  matchMedia("(prefers-color-scheme: dark)").addEventListener("change", () => {
    if (document.documentElement.getAttribute("data-theme-source") === "system") {
      document.documentElement.setAttribute("data-theme", systemTheme())
    }
  })
})()
