# Skills

**Skills** lists the skills your agents loaded: how often, what ran under
them, who used them, what they produced and an estimate of what they cost.

**Who can do this:** an organization-wide reader: Owner, Platform operator,
Finance, Leader or Security admin, unless the account is unit-scoped. People
are named only for a reader with **Identify people in reports**.

**What you need first:** agent traffic through ixway that derivation has
analysed. Nothing extra is captured. See
[why is this page empty?](why-is-this-page-empty.md)

## How ixway recognizes skills, workflows and agent types {: #recognition}

ixway reads each one from the traffic as it passes. Claude Code and Codex need
no setup.

| What the harness sends | Read as |
|---|---|
| A Claude Code `Skill` tool call | A skill activation, named by its `skill` input, plugin namespace included |
| A call that reads `skills/<name>/SKILL.md` (Codex and other file-based harnesses) | A skill activation named `<name>` |
| Injected skill text that opens with `Base directory for this skill:` | That skill's instructions, counted as **Skill text** |
| A typed slash command whose message carries that skill text | A skill activation named by the command, plugin namespace included. Built-in commands such as `/clear` inject no skill text and are not counted |
| A Claude Code `Workflow` call | A workflow, named by its script or saved name |
| A spawn call with a `subagent_type` | An agent type |

Only skills appear on this page. Workflows and agent types appear on
Composition's **By skill or workflow** panel and on a session's **Skills and
workflows** panel.

ixway keeps only the name, which is metadata like a tool name. Arguments,
workflow scripts and skill text are content and are not copied.

A skill loaded any other way is not seen. If your harness loads skills with a
differently named tool, add it to **Skill tools** in Settings › Intelligence.
See [classification rules](intelligence.md#classification-rules).

## What runs under a skill {: #attribution}

A start that both a slash command and a `Skill` call record counts once, as
the call: the model sometimes loads a skill again after you type it, and
Claude Code can deliver a `Skill` call's text with a command record.

A tool call belongs to the most recent activation earlier in the same turn,
whether that was a loading call or a slash command.
The next turn ends it, even though the skill text stays in context.
Calls in a subagent spawned under a skill inherit it. A call with no
activation stays unattributed; it is never spread across skills.

## Read the page {: #columns}

Open **Organization › Observe › Agents** and the **Skills** tab
(`/agents/skills`).

The tiles are **Skills used**, **Activations**, **Spend under skills**,
**Error rate**, **People** and **Outputs**. The **Skills** panel draws a chart
by **Tokens**, **Spend**, **Activations** or **People**, and lists one row per
skill:

| Column | What it counts |
|---|---|
| **Skill** | The name, with the harnesses that loaded it |
| **Activations** | Starts of the skill: calls that loaded it, plus slash commands that injected its text |
| **Tool calls** | Calls under the skill: the loading calls, calls later in the same turn, and calls in a subagent spawned under it. A slash command is not a tool call |
| **Error rate** | Calls under the skill whose result the harness marked as an error |
| **Top tools** | The tools those calls used most |
| **Sessions**, **People** | Distinct sessions, and people with their units |
| **Estimated spend** | The estimated cost of **Tokens under**, with unpriced tokens counted below it |
| **Tokens under** | The skill's injected text plus the tool-call tokens that ran under it |
| **Outputs** | Commits, pull requests and other outputs whose producing call ran under the skill |
| **Last used** | The latest activation or call |

Choose a row to open the skill (`/agents/skills/<name>`). Its **Cost and
footprint** panel adds **Skill text**, **Activation spend** (only the loading
call, its result and the text; for a slash command, the text alone) and
**Models**. Its **Tools** panel opens
Composition for those calls.

<figure class="ix-shot"><img class="ix-shot-light" src="images/skills-tiles-and-table-light.webp" alt="Skills for the last 7 days: the Attributed tokens, Activations, Estimated spend under skills, Error rate and People tiles, with the Skills panel shown as a table listing one row per skill." width="1440" loading="lazy"><img class="ix-shot-dark" src="images/skills-tiles-and-table-dark.webp" alt="Skills for the last 7 days: the Attributed tokens, Activations, Estimated spend under skills, Error rate and People tiles, with the Skills panel shown as a table listing one row per skill." width="1440" loading="lazy"></figure>

## Why spend understates {: #understates}

A skill changes what the model writes and thinks, but those tokens cannot be
split by skill. They stay in Composition's "not under a skill or workflow".
So **Tokens under** and **Estimated spend** are a lower bound on what a skill cost.

**Estimated spend** prices those tokens at each request's recorded cost, so it
follows your [pricing policy](pricing.md#undeclared-prices) and includes
$0.00-by-policy and estimated requests. It is an estimate, not an invoice.
Tokens with no recorded price show as unpriced tokens, never $0.

Unpriced subscription tokens show as "≈ $… at API rates": an illustration,
never added to spend and never a saving.

## If it's empty {: #empty}

An empty page does not mean no skill ran. Check that the harness loads skills
in one of the ways above, or add its tool to **Skill tools**. Calls stored
before skill recognition shipped stay unnamed until their history is sent
again.

## Related {: #related}

- [What your agents are made of](what-agents-are-made-of.md)
- [Classification rules](intelligence.md#classification-rules)
- [Pricing](pricing.md)
- [Metrics: skills](metrics.md)
