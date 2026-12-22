A bordered section with a header row, optional collapse and actions.

**In ixway:** `lib/ixway_web/components/dashboard_components.ex#panel`.

## Usage

- `ix-panel rounded-box` > `ix-panel-head` (title `ix-panel-title`, scope `ix-panel-sub`) > the body. `rounded-box` stays because tests assert it.
- When collapsible the whole heading is the button (`aria-expanded`), with a chevron inside it. The body stays in the DOM, hidden, so re-opening keeps scroll and streams.
- The subtitle is scope ("By model · 7d"), six words at most. A plain-string subtitle also rides as the `title` attribute, so a truncated one can still be read.
- The `:info` slot draws an InfoTip in the header: definitions and caveats go there, not in the subtitle.
- Header actions go in the `:actions` slot, usually ghost small buttons. A list a reader can add to puts its "Add <thing>" button here (AddButton).
- No shadows: panels separate by `base-300` borders on a `base-200` ground.

## LiveView

```heex
<.panel title="Routing decision" subtitle={@request.id} collapsible toggle_event="toggle">
  <:info label="About routing decisions">Why this target was picked.</:info>
  <:actions><.button class="btn btn-ghost btn-sm">Copy JSON</.button></:actions>
  …
</.panel>
```

Use the shared empty state for a panel with no rows. Wrap standalone prose and actions in `ix-panel-body` so they inherit the panel’s horizontal and vertical padding. Tables and grids can use the full panel width.
