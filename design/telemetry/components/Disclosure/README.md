A collapsed `<details>` that moves texty detail (methodology, caveats, long lists) out of the way, instead of a paragraph on the page.

**In ixway:** `lib/ixway_web/components/dashboard_components.ex#disclosure`.

## Usage

- Use it for methodology and caveats that do not fit an (i) (more than about two sentences), and for secondary lists. Short definitions still go in `:info`.
- Never put the only evidence for a claim behind it; the evidence is the page, the explanation is behind the disclosure.
- Native `<details>`/`<summary>`: keyboard-operable (Enter/Space), no hook. Open state belongs to the reader (`assets/js/disclosures.js`); `open` only asks for it open.
- The summary is a short muted label, 12px, with a chevron that rotates when open. `count` draws a small mono badge (how many items are inside).
- No shadow, no bare `text-primary`.

## LiveView

```heex
<.disclosure summary="How this is computed" count={3}>
  Tokens are weighted by provider usage.
</.disclosure>
```
