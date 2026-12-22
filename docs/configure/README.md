# Writing the configuration guide

The pages in this directory are the configuration guide. ixway embeds them at
compile time (`Ixway.Docs`), serves them at `/docs/<page>`, and Ask reads them
by section. ExDoc publishes them as the **Configuration guide** group, on both
the contributor build and the public site. `docs/site/markdown.exs` renders
diagrams, unwraps `:::standalone` blocks and drops review notes there, as the
app does. This file is not a page on the public site; it owns the authoring rules
enforced by the parser and drift tests.

A page that breaks a structural rule fails the build at its file and line. The
rules that span files (keys, links, sizes) are drift tests in
`test/ixway/docs_test.exs`.

## File

- `docs/configure/<slug>.md`. The slug is the page's address: `/docs/<slug>`.
- One `#` title, before anything else but prose.

## Grammar

Only this renders; anything else shows as the text it is.

- `##` and `###` headings. Nothing deeper.
- Paragraphs, separated by blank lines.
- Bullet (`-`) and numbered (`1.`) lists, nested one level by indenting the
  child items. An indented line under an item continues its text.
- Pipe tables with a divider row.
- Fenced code with three backticks.
- Inline code, `**bold**` and `*emphasis*`. Use asterisks, not underscores.
- Links (see below).
- `> ` notes.
- `:::standalone` … `:::` blocks for prose that applies only to a standalone
  install. A managed install drops them. A block holds no heading, and blocks
  do not nest.

No raw HTML and no images. The only comments are the metadata comment and
review comments.

## Ids

- Every `##` and `###` heading ends with an explicit id:
  `## Locked defaults {: #locked-defaults}`.
- An id is kebab-case (lowercase words and digits) and unique within its page.
  The legacy `{#id}` spelling is still accepted for existing content. New pages
  use the standard Markdown attribute form above so ExDoc shares the same anchor.
- Its full id is `<slug>#<id>`, which is both the link anchor and Ask's
  `docs:<id>` citation.
- Never rename an id once it ships. Add a new section instead. Settings
  links to ids: each area's and tab's Docs button opens the first entry of
  its row in `Ixway.Docs`'s area map, and each setting row's Guide link opens
  the section whose `keys` name it.
- A page with three or more `##` sections opens with an "On this page" index
  of them, so a `##` title reads well out of context.

## Sections and metadata

Every `##` and `###` heading starts a section. A section runs to the next
heading of either level, so a `##` section's text stops at its first `###`.
That unit is what Ask reads, and it is at most 8 KB.

The line after each `##` heading is its metadata comment:

```
<!-- doc: summary="One sentence, under 160 characters." keys="ask.mode ask.model" keywords="tools single query" access="configure_intelligence" -->
```

- `summary` is required on a `##`.
- `keys` lists the setting keys the section explains, separated by spaces.
  Every key in `Ixway.Operator.Settings` belongs to exactly one section across
  the guide, and every key listed must be a setting.
- `keywords` are the words a search should find the section by.
- `access` names the action the subject needs (an `Ixway.Access` action, such
  as `configure_gateway`), or is blank.
- Values are in double quotes, and no field is given twice.

A `###` inherits its `##`'s summary, keywords and access, and owns no keys. It
may carry its own metadata comment on the next line, which overrides the fields
it names; `keys` is how a `###` owns a setting.

## Review comments

`<!-- review: what to check -->` marks a claim for a reviewer, on its own line
or at the end of one. The parser drops it from every rendering and from Ask's
text, and counts them per page.

## Links

- To another page: relative, `[routing policy](routing-policy.md#locked-defaults)`
  or `[pricing](pricing.md)`.
- Within the page: `[below](#links)`.
- Every link must resolve to a page and, when it names one, a section.
- Cite operator guides by name in plain text ("the deployment guide"),
  never as a link.
- Never cite ADRs or other repository material in a page: write the decision's
  effect in prose. ADR numbers stay in the decision registry, not the copy.
- No external URLs. A link in any other form renders as its text.

## Voice and accuracy

- Write like an instrument: short, concrete sentences, no emoji
  (`design/telemetry/README.md`).
- Use the interface labels, giving the code name once.
- State defaults ("defaults to 0.25"), never an installation's values.
- Explain what a setting affects downstream and what it interacts with.
- Describe concepts, not the buttons of editors still being rebuilt.
- Every claim must be checkable against the code; checking it is the
  reviewer's job, not a citation in the copy. Mark an uncertain one with a
  review comment rather than guessing.
- A page runs 800 to 2,500 words.

## The settings reference

`settings-reference.md` holds the reference's introduction. `/docs/settings-reference`
renders it and then a table generated from `Ixway.Operator.Settings.definitions/0`
(`Ixway.Docs.SettingsReference`). Each row's anchor is its key, so
`/docs/settings-reference#ask.mode` lands on it. Don't write the table by hand.
