A compact definition list: several facts about one thing, in place of a sentence of joined facts.

**In ixway:** `lib/ixway_web/components/dashboard_components.ex#fact_list`.

## Usage

- A fact list replaces `"a; b; c"` and `"x · y · z"` run-on text. Each fact is a label and a value, so it can be scanned and compared.
- Labels are muted mono caps; values are tabular mono. One column narrow, two at 40rem, three at 64rem.
- An absent value is `"—"`, never 0 or blank. An optional `hint` adds a muted line under the value.
- It is a real `<dl>`, so assistive tech reads label/value pairs.

## LiveView

```heex
<.fact_list>
  <:item label="Tier">premium</:item>
  <:item label="Floor" hint="requested">large</:item>
  <:item label="Fallback">—</:item>
</.fact_list>
```
