How a precedence rule is decided, drawn as a short ladder of levels instead of a paragraph: the levels in order, then the one or two rules that pick among them.

**In ixway:** not currently used. Gateway › Routing › Routing Policy moved its precedence order into the "About routing policy" (i) popover beside the Policies heading.

## Usage

- Use it where a page's answer depends on an order of levels the reader must hold in mind, such as which routing profile a plain model name gets. One ladder per page, above the table it explains.
- Levels read least specific first, left to right, joined by a muted `→` that is `aria-hidden`. Each level is a neutral `badge badge-sm ix-badge ix-badge-neutral` chip with its plain name ("Person or agent", not "principal"). The list is an `<ol>` with an `aria-label` that states the reading order.
- Under the levels, at most two one-line rules, each a sentence a reader could repeat. A rule that names a state shows the same badge the table uses for it (`Enforced`), so the legend and the rows match.
- A heading of a few words ("How it is decided") and a link to the guide section that has the full order. Exceptions and edge cases live in the guide or behind an (i), never under the ladder.
- It wraps at phone width; the chips never scroll sideways.
- No colour carries meaning here: every state is a word.

## LiveView

```heex
<ol id="routing-policy-ladder" aria-label="Levels, least specific first" class="flex flex-wrap items-center gap-1 text-xs">
  <li :for={{label, i} <- Enum.with_index(~w(Organization Project Team Key))} class="flex items-center gap-1">
    <span :if={i > 0} aria-hidden="true" class="text-muted">→</span>
    <span class="badge badge-sm badge-ghost ix-badge ix-badge-neutral">{label}</span>
  </li>
</ol>
```
