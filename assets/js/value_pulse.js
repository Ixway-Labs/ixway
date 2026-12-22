// Flashes a number when it changes, so a row that quietly updated says so.
//
// The sessions table folds settled requests into its rows in memory, which
// means counts and totals move under the reader with nothing marking the
// moment. A brief tint is the smallest thing that answers "did that just
// change, or have I been looking at a stale number?".
//
// ## Why the Web Animations API and not a CSS class
//
// The obvious version adds a class and lets a keyframe animation run. It does
// not survive here: this element is re-rendered by LiveView on every fold, and
// the DOM patch syncs `class` against what the server rendered — so a class
// added from JS is stripped by the very next patch, which on a busy session is
// milliseconds later and halfway through the animation.
//
// `el.animate()` touches no attributes, so there is nothing for a patch to
// disagree with.
//
// ## The cooldown is the point
//
// A conversation under fan-out settles a request every few hundred
// milliseconds. Without a floor between pulses the cell is permanently mid-
// animation, which reads as a broken element rather than as news. One pulse
// per `COOLDOWN_MS` at most; changes inside that window still update the text,
// they just do not re-trigger the flash.
const DURATION_MS = 900
const COOLDOWN_MS = 1400

export default {
  mounted() {
    this.previous = this.el.textContent
  },

  updated() {
    const current = this.el.textContent
    if (current === this.previous) return

    this.previous = current
    this.pulse()
  },

  pulse() {
    // A colour flash is not motion, but a reader who has asked for less of it
    // is better served by the number simply being correct.
    if (window.matchMedia("(prefers-reduced-motion: reduce)").matches) return

    const now = Date.now()
    if (this.until && now < this.until) return
    this.until = now + COOLDOWN_MS

    // Read at pulse time rather than at mount: the theme can change under us,
    // and `--color-info` is a different blue in each one.
    const tint = getComputedStyle(this.el).getPropertyValue("--color-info").trim()
    if (!tint) return

    // The empty final keyframe means "back to whatever this element normally
    // is", so nothing has to know what colour it started as.
    this.el.animate([{color: tint}, {color: tint, offset: 0.4}, {}], {
      duration: DURATION_MS,
      easing: "ease-out",
    })
  },
}
