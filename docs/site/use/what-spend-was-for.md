# See what spend was for

Purpose shows what your AI spend bought: spend and turns by activity, the
shape of each session, and recurring keywords. Turns lists the turns behind
those numbers.

**Who can do this:** Purpose needs organization-wide reporting with
**Identify people in reports** (`people_read`). Turns opens only for owners
and operators who read every project with every disclosure; other Purpose
readers are refused its drills.

**What you need first:** labeled turns. Labeling is off until an operator
chooses a model for it. See [why is this page empty?](why-is-this-page-empty.md#labeling).

## Open Purpose {: #open}

Open **Organization › Observe › Work › Purpose** (`/insights`). It covers
the last 7 days by default; every panel reads the same filters.

<figure class="ix-shot"><img class="ix-shot-light" src="images/purpose-money-7d-light.webp" alt="Purpose for the last 7 days: the filter bar, the Spend, Outputs and Labeled turns tiles, the coverage line with sessions summarized and the labeling model, and the Spend by purpose panel on Money charting spend by activity." width="1440" loading="lazy"><img class="ix-shot-dark" src="images/purpose-money-7d-dark.webp" alt="Purpose for the last 7 days: the filter bar, the Spend, Outputs and Labeled turns tiles, the coverage line with sessions summarized and the labeling model, and the Spend by purpose panel on Money charting spend by activity." width="1440" loading="lazy"></figure>

## Read the coverage line {: #coverage}

The line under the filters gives the denominators:

```text
412 sessions · 3,906 turns · 3,511 labeled · 380 of 412 sessions summarized, 32 pending · measured by <MODEL> · taxonomy <VERSION>
```

`<MODEL>` is the labeling model and `<VERSION>` its label vocabulary.
Compare **labeled** with **turns** first: a low labeled count is a labeling
gap, not quiet work.

## Purpose by money or turns {: #purpose}

The **Purpose** panel switches between **Money** and **Turns**.

- **Money** attributes each request to the purpose of the turn it served.
  **Overhead** is harness utility calls, compaction and the labeler's own
  requests. **Unplaced** is conversational traffic with no turn boundary.
  Every request lands in one row, so the rows add up to the window's spend.
- **Turns** counts labeled turns by activity and domain, one activity per
  turn.

The line above the chart gives the share of spend placed to a purpose and
how many requests were unpriced. Unpriced requests are counted, never
priced at $0; see [pricing](pricing.md).

## Session archetypes {: #archetypes}

**Session archetypes** puts every session in exactly one row, by shape,
such as a one-shot exchange or a debug loop. A ✦ marks a model's label. **Unsummarized** holds
settled sessions no labeling pass has reached yet.

| Column | Shows |
|---|---|
| **Sessions** | How many sessions have this shape |
| **Spend** | What those sessions cost |
| **Median turns** | The typical length |
| **Outputs** | Detector-proven outputs, never the labeler's work products |
| **Outcomes** | Counts of delivered, answered, partial, blocked and inconclusive |

There is deliberately no success rate. Select an archetype or outcome
badge to open those sessions.

## Keywords {: #keywords}

**Keywords** ranks keywords by labeled turns. A turn carries up to five,
so they overlap. Select one to open its turns. Work products are on
[Outputs](what-ai-work-produced.md#work-products); repeated tasks are on
**Recurring work**, under **Repeats**.

## Drill into turns {: #turns}

An activity or keyword opens **Turns** (`/turns`), filtered to match. A
turn is one user ask plus the agent's work on it; see
[turns](sessions-turns-and-threads.md#turns).

1. Read the heading line, for example `1,204 labeled of 1,310 turns`. Only
   the 500 most recent are listed.
2. Scan **Turn**, **Activity · domain**, **Tokens**, **Spend**,
   **Work products**, **Started** and **Keywords**. An unpriced badge on
   **Spend** means that total is partial.
3. Select a badge to narrow this list in place.
4. Select a row to open the turn on its session's timeline.

## Turn on labeling and label earlier turns {: #labeling}

This needs the **Intelligence** area of Settings (`configure_intelligence`).

> #### Labeling sends prompt text to a model {: .warning}
>
> Real prompt and tool-result text goes to the model you choose, even a
> remote one, and each call costs tokens. Choose a model you trust with
> that content. See [content consents](intelligence.md#content-consents).

1. Open **Settings › Intelligence**.
2. In **Features**, find **Turn & tool-call labels** and choose
   **Settings**.
3. Set **Labeling backend** to **Through ixway**, then choose a
   **Labeling route**.
4. Review and save.
5. To label earlier turns, open **Settings › Instance › Operations** and
   run **Extract insights**. The **Label earlier turns** link opens the
   same card. It spends tokens, so it asks first.
6. **Check:** after a turn has been quiet for two minutes, the **labeled**
   count on Purpose's coverage line rises.

Session summaries are a separate permission (**Allow session summaries**),
on by default. See [labeling backend](intelligence.md#labeling-backends),
[labeling tiers](intelligence.md#labeling-tiers) and
[operations](instance.md#operations).

## If it's empty {: #empty}

| You see | Why | Do this |
|---|---|---|
| **Labeling off** banner | No labeling backend is configured | [Turn on labeling](#labeling) |
| `N turns here, none labeled yet` | Turns predate labeling | **Label earlier turns** |
| **Unsummarized** archetype row | Sessions not summarized yet, or summaries are off | Wait for the session to go quiet, or allow session summaries |
| **No spend recorded yet** | No requests in the window | Widen the window |
| Nothing from one key | The key or its project is in privacy mode, which gets no labels | See [privacy mode](capture-and-privacy.md#privacy-mode) |

## Related {: #related}

- [See what AI work produced](what-ai-work-produced.md)
- [Review a session](review-a-session.md)
- [Sessions, turns and threads](sessions-turns-and-threads.md)
- [Why is this page empty?](why-is-this-page-empty.md)
- [Intelligence settings](intelligence.md)
