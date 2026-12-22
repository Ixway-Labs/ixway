A panel's "Add <thing>" button, which opens the thing's form in a dialog.

**In ixway:** `lib/ixway_web/components/controls.ex#add_button`, in a panel's `:actions` slot, opening an `editor_surface` (see Dialog).

## Usage

- A list a reader can add to shows its table and, in the panel header, one `btn btn-sm` with `hero-plus` and the words "Add <thing>" ("Add feed", "Add route tariff"). The label is the whole visible text.
- It opens the form in the Dialog card's `editor_surface`. Cancel closes it and drops the draft; a staged save closes it. A row's own click (or its ⋯ Edit item) opens the same dialog filled from the row.
- A panel never keeps an always-open add form at its foot, and never a `<details>` "Add …" disclosure: those pushed the list down and read as a second editor.
- On the page's own background rather than a panel (Providers & Models' Add provider), pass `class="btn-outline"`: the plain button is the page's colour there and reads as text.
- Disable it, with the reason on the page, when the list is locked (a topology pinned by the environment).
- Settings › Model Pricing › Prices is the reference: route tariffs, price feeds and overrides each open their editor this way.

## LiveView

```heex
<.panel title="Price feeds" subtitle="time-limited rates over HTTPS">
  <:actions>
    <Controls.add_button id="feed-add" label="Add feed" click="pricing_add" values={%{form: "feed"}} />
  </:actions>
  …
</.panel>
<.editor_surface id="feed-editor" title="Add a feed" cancel={JS.push("pricing_cancel")}>…</.editor_surface>
```
