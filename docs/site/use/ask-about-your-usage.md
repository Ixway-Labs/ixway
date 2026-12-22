# Ask about your usage

Ask answers a plain-language question about this gateway's data or
configuration, citing a query you can re-run or a guide section.

**Who can do this:** any signed-in account can use `/ask`, which answers
only from data you may read. The drawer is on every page for owners and
operators who read every project with every disclosure. Other Settings
users, such as finance, get it only in the Settings areas they may open.
Setting Ask up needs the **Intelligence** area of Settings.

**What you need first:** Ask turned on by an operator; it is off by
default. See [set up Ask](#setup) and
[why is this page empty?](why-is-this-page-empty.md#features).

## Ask from any page {: #drawer}

1. Select **Search / Ask** in the header, or press ⌘K (Ctrl+K).
2. Choose **Ask about this page**. Or type your question first and choose
   the **Ask: …** result.
3. In the **Ask about this page** drawer, type or edit the question.
4. Select **Ask**, or press ⌘↵ (Ctrl+↵).
5. **Check:** the status line shows what Ask is doing, such as **Querying
   data**, then the answer appears.

The drawer keeps your question and answer when closed. It tells the model
where you are: the page, its subject, the window and each filter. **Ask Details** lists these as chips under **Your
question will say where you are:**; select ✕ on one to leave it out.

## Ask on the full page {: #page}

`/ask` asks about the whole gateway, with no page context. It has no
sidebar or search entry: open it from the drawer's **Full page** link, or
from **ask in your own words** under Data Explorer's **Questions to start
from**.

**Your recent questions** puts one back in the box. Each question starts
fresh; transcripts are not kept.

<figure class="ix-shot"><img class="ix-shot-light" src="images/ask-drawer-cited-answer-light.webp" alt="The Ask about this page drawer over Sessions: the question, the Answer card with cited ids, and Ask Details open showing the page-context chips under Your question will say where you are and the cited queries." width="432" loading="lazy"><img class="ix-shot-dark" src="images/ask-drawer-cited-answer-dark.webp" alt="The Ask about this page drawer over Sessions: the question, the Answer card with cited ids, and Ask Details open showing the page-context chips under Your question will say where you are and the cited queries." width="432" loading="lazy"></figure>

## Read an answer {: #answer}

An id in the **Answer** links only when a query returned it. **Ask
Details** holds the evidence:

| Part | Shows |
|---|---|
| **Scope and disclosure** | What Ask sends and where, and the most one question may spend |
| **Asked from** | The page context the question carried |
| **Result** cards | Each query's rows, row count and time. **Inspect returned rows** shows the table |
| Charts | Drawn from a named result. The title is the model's; every number is the query's |
| **Evidence and sources** | Every call Ask made, with a badge for each |

Badges on each citation:

- **N rows**: a data query. **Re-run** repeats it; **Open in explorer**
  opens it in [Data Explorer](build-a-query.md).
- **doc**: a guide section, giving defaults, not this installation's values.
- **N settings**: this installation's current values.
- **N blocks read**: stored content was read and sent to the model.

**Nothing below is cited, and any numbers in it cannot be trusted.** means
no query backed the answer; treat it as unverified. **Answered by a single
query.** means ixway ran one validated query and wrote the answer itself.

## What the model sees {: #model-sees}

The model sees query results (numbers, ids, labels, model, backend and key
names), the schema and session summaries. It sees prompt or response bodies
only when an operator turns on **Let Ask read stored content**, and each
read is badged. The model may be remote; **What Ask sends, and where**
names it. See [what Ask sees](intelligence.md#ask-sees).

## What a question costs {: #cost}

Each question runs as gateway requests on Ask's own key, priced like any
client's. **Spending stop threshold (USD)**, $0.25 by default, stops a
question between calls, so the total can run slightly over. A model with
no price cannot be bounded. See [what it costs](intelligence.md#ask-cost).

## Set up Ask {: #setup}

With Ask off, `/ask` shows a checklist: **Turn Ask on**, **Enable Data
Explorer and the query API**, **Choose the model that answers**, **Create
an Ask key**, **Route the model to a backend** and **Use a backend that
calls tools**.

1. Open **Settings › Intelligence** and the **Ask** tab, or select **Open
   Ask settings** on the checklist.
2. Turn on **Enable Ask**.
3. Choose the **Ask model**.
4. Follow the link on each remaining item.
5. **Check:** reload `/ask`. The checklist is replaced by the question box.

Conditions and limits: [Ask settings](intelligence.md#ask).

## If it's empty {: #empty}

| You see | Why | Do this |
|---|---|---|
| A checklist, or `Ask is not set up yet.` | A prerequisite is unmet | [Set up Ask](#setup), or ask your operator |
| `Data Explorer and the query API are off.` | Queries are turned off | Turn on **Enable Explore and query API**; see [query bounds](intelligence.md#query-bounds) |
| No **Search / Ask** label, only **Search** | The drawer is not offered to you here | Use `/ask` |
| `Stopped at the cost ceiling for this question.` | The question hit its spending limit | Ask a narrower question |

## Related {: #related}

- [Build a query](build-a-query.md)
- [Ask settings](intelligence.md#ask)
- [Ask in depth](ask.md)
- [Why is this page empty?](why-is-this-page-empty.md)
