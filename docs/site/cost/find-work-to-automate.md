# Find work to automate

**Recurring work** finds work done again and again, by two methods. Its
**Candidates** method says which repeated requests a script, a cached
answer or a narrower model call could replace, with what they cost. Its
**Repeats** method shows exact repeats, similar work and tool calls made
twice, in counts and tokens, never a price. It is under
**Organization › Money › Efficiency**.

**Who can do this:** an organization-wide account that reads aggregates and
holds **Identify people in reports** (`people_read`), such as the Leader and
Platform operator presets.

**What you need first:** captured content for the turns, within the stored
text window. See
[why is this page empty](why-is-this-page-empty.md) and
[capture and privacy](capture-and-privacy.md).

<figure class="ix-shot"><img class="ix-shot-light" src="images/recurring-work-candidates-light.webp" alt="Recurring work&#x27;s Candidates method, the Recurring tasks table: one row per recurring request with its sample text, kind, runs, sessions, same-steps share and spend." width="1200" loading="lazy"><img class="ix-shot-dark" src="images/recurring-work-candidates-dark.webp" alt="Recurring work&#x27;s Candidates method, the Recurring tasks table: one row per recurring request with its sample text, kind, runs, sessions, same-steps share and spend." width="1200" loading="lazy"></figure>

## Recurring work {: #recurring-work}

Open **Recurring work** (`/inference-debt`). It reads a month by default
and opens on **Candidates**; the **Candidates | Repeats** switch beside the
heading changes method and keeps the window and any filter both methods
read. The method is part of the address (`method=repeats`), so Back, a
reload and a saved view return to it. The old Repetition address,
`/efficiency/repetition`, opens **Repeats**, keeping its query and, when it
named no window, the week it used to read.

### Candidates {: #candidates}

A recurring task is a template: turns whose opening user text matches once
numbers, paths, ticket keys and quoted or code spans are set aside. It must
appear at least three times across at least two sessions. **Recurring-work
minimum** changes the count, not the two sessions; see
[inference debt](intelligence.md#inference-debt).

### Kinds {: #kinds}

Each task is classified from what its runs did, never from wording alone.

| Kind | What the runs did | What it suggests |
|---|---|---|
| **Script** | The same tool steps on different inputs, writing nothing | A script, command or CI job |
| **Workflow + model step** | The same tool steps, but a step writes content or the result is prose | Script the data steps; keep a narrow model call |
| **Duplicate work** | The same steps on the same inputs, or the same standalone question | Cache or reuse the result |
| **Model work** | Different steps each run | A shared prompt or a cheaper model; not software |
| **Follow-up** | A conversational step that depends on the session | Nothing to replace |

The first three are **Software candidates**.

### Read the page {: #read-recurring}

The scope line under the heading counts the turns the report examined.

| Tile | Meaning |
|---|---|
| **Spend in candidates** | What the candidate tasks' requests cost. Not a saving: building and running a replacement has unknown cost |
| **Software candidates** | Tasks classified as Script, Workflow + model step or Duplicate work |

**Recurring tasks** lists every task, by spend: a sample request with its
tool steps beneath, the kind, runs, sessions, **Same steps** (the share of
runs that took the same steps) and spend. Select a row to open its turns.
**What each kind suggests** repeats the table above. **Harness automation**
lists status lines, compactions, recaps and reviewers a coding tool sends on
its own, with their spend; tune those in the tool.

Spend here is each request's settled cost, the same figure Spend shows,
so it follows the
[pricing policy](how-ixway-computes-cost.md#local-and-subscription): a local
model at $0.00 by policy reads $0.00, and an estimate is labelled **incl. $X
estimated, not billed**. One unpriced request leaves its task's spend
unknown; **Spend in candidates** then sums only priced tasks and shows how
many it left out beside the amount.

A **Model work** row's downgrade line is a hypothetical priced at the
candidate model's rate, not a saving. It is withheld when the current cost
was supplied by the pricing policy, since a saving against a cost nobody
declared is not one.

## Repeats {: #repetition}

Choose **Repeats** on **Recurring work** (`/inference-debt?method=repeats`).
Each report names how it matched. **Repeat runs** counts the turns after
the first in every repeated task, and **Billed tokens in repeats** their
tokens.

### Repeated tasks {: #repeated-tasks}

Turns whose first real user message is byte-identical. **Reach** reads
**shared** when two or more people repeat it, a candidate for a shared
skill, **personal** for one person's habit, or **unattributed**. A
**harness** badge marks text a coding tool wrote. **Tokens in repeats** is
never priced.

The method list states what was left out: **Too slight** (very short or
"ok", "yes", "continue"), **Harness markup**, **Slash commands** and **Not
retained**, where the text was not stored.

### Commonality clusters {: #clusters}

An exploratory view of turns that read alike. The chip names the method:
**embedding** when [local intelligence](intelligence.md#local-intelligence)
has fingerprinted turns, otherwise **approximate**, a word-overlap fold of
turn summaries. A cluster often mixes different tasks written alike.

### Work done twice {: #work-done-twice}

Byte-identical tool calls, split into two findings that are never added
together:

- **Loops**: one agent made the same call twice and got the same answer,
  with the first answer still in its prompt.
- **Fan-out**: several agents in one session each made the same call. Pass
  content down to child agents instead.

**Re-sent** counts how many times later turns carried the duplicate again.
Matching is exact, so zero loops is not proof of no loops.

## If it's empty {: #empty}

- **Candidates and Repeated tasks are empty:** capture was off, the
  stored text expired, or no task met the minimum.
- **Commonality clusters says "Nothing labeled yet":** turn labeling has not
  run. See [labeling backend](intelligence.md#labeling-backends).
- **Work done twice shows only a token floor:** the tokenizer has not
  counted every result yet, or the result text was not stored. Calls and
  re-sends are found with capture off; token counts need stored text.

## Related {: #related}

- [Find waste](find-waste.md)
- [Review efficiency findings](efficiency-findings.md)
- [Intelligence](intelligence.md)
