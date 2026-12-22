// Show-once credentials deserve focus when created, not on background patches.
// LiveView owns the receipt and its lifetime; no tokens are read or persisted here.
export default {
  mounted() {
    const heading = this.el.querySelector("[data-credential-heading]")
    if (!heading) return
    heading.scrollIntoView({block: "start", behavior: "instant"})
    heading.focus({preventScroll: true})
  },
}
