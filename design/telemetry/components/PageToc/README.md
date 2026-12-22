An "On this page" index at the top of a long guide page: one link per major section, so a reader jumps straight to it.

**In ixway:** `lib/ixway_web/live/docs_live.ex#toc` (`#docs-toc` on `/docs/<page>`).

## Usage

- A `<details class="ix-group" open>` above the page's article, built from the page's `##` sections in reading order. `###` sections are left out, so it stays a short block.
- Only a page with three or more `##` sections gets one. A shorter page reads top to bottom without it.
- Each entry is a plain `link link-hover` to `#<section id>`, the same anchor Configure's Guide and Docs links address, so the index and every link into the page agree.
- Open by default. On a phone the reader folds it away with its summary, and LiveView keeps that choice across pages of the guide (ADR-0174); no hook manages `open`.
- One column on a phone, two from `sm`, three from `xl`; an entry never splits across columns.
- The summary says the count in words ("10 sections"), muted, 12px.

## LiveView

```heex
<.toc page={@page} />
```
