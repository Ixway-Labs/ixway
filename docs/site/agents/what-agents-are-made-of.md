# What your agents are made of

**Composition** shows what every attributed token was across all sessions in
a window: system prompts, tool definitions, tool results, thinking and the
rest. Use it to find what fills your agents' context and what that costs.

**Who can do this:** an organization-wide reader: Owner, Platform operator,
Finance, Leader or Security admin, unless the account is unit-scoped.

**What you need first:** traffic through ixway that background derivation has
analysed. Capture is not required. See
[why is this page empty?](why-is-this-page-empty.md)

## Open Composition {: #open}

Open **Organization › Observe › Agents**. **Composition** is the first tab
(`/agents/composition`); **Skills**, **MCP servers**, **Network**,
**Applications** and **Bill of materials** sit beside it.

The window starts at the last 7 days. You can choose **24h**, **7d**, **30d**
or **All**, and narrow by bucket, model, backend, person or unit. The filter
is the URL, so a narrowed view is a link you can share.

The page is read when you open it, not updated live. The scope line says
when; the refresh button beside the heading reads it again.

<figure class="ix-shot"><img class="ix-shot-light" src="images/composition-tool-breakdown-expanded-light.webp" alt="Composition for the last 7 days, the Tokens by tool panel in its Table view: one row per tool with Placement, Attributed tokens and Share, and the first tool expanded to the sessions its tokens came from." width="1200" loading="lazy"><img class="ix-shot-dark" src="images/composition-tool-breakdown-expanded-dark.webp" alt="Composition for the last 7 days, the Tokens by tool panel in its Table view: one row per tool with Placement, Attributed tokens and Share, and the first tool expanded to the sessions its tokens came from." width="1200" loading="lazy"></figure>

## Drill in from Spend {: #from-spend}

1. Open **Organization › Money › Spend**.
2. In **By model and backend**, choose a model's name.
3. **Check:** Composition opens over the same window, with a chip for that
   model and, when the row named one, its backend.

The **Spend by composition** panel on Spend links here too, through
**Composition**. A tool name on a session page opens that tool's focus here.

## Read the panels {: #panels}

Every panel comes from one reading, so they cannot disagree, and each one's
rows sum to the same total.

| Panel | What it shows |
|---|---|
| **Input, output and cache** | Provider usage for the whole requests that carry attributed content, and their recorded tier spend. **Cached** is cache reads, not added to input again. Choose a part to list its requests |
| **Buckets** | Every attributed token in exactly one bucket. The parts sum to the total, and that is checked, not assumed |
| **Skill and workflow activation costs** | The calls that loaded a skill or workflow, their results and the injected skill instructions |
| **By agent** | Main loops, the subagents they spawned, and tokens outside any thread |
| **By skill or workflow** | Tool-call tokens that ran under each skill, workflow or agent type, plus a skill's own text. See [skills](skills.md) |
| **Tool breakdown** | One row per tool: its definitions, calls and results, by bucket |

The buckets are **system prompt**, **tool definitions**, **tool results**,
**user**, **assistant text**, **thinking**, **tool calls**, **utility** and
**other**. **Utility** holds harness side requests that ixway classifies as
utility, such as Claude Code's per-command security check.

**Measured exactly** is the share of a bucket's tokens taken from a count the
provider reported. The rest is apportioned by each block's length, which is an
estimate.

**Estimated spend** spreads each request's recorded price across its buckets
by attribution weight, including $0.00-by-policy and estimated prices. It is
an estimate, never a bill. Tokens on a request with no price are counted as
unpriced, never as $0.

## Find what one tool costs {: #tool}

1. In **Tool breakdown**, select a tool's row. The sessions its tokens sat in
   open beneath it, with calls, failures and tokens.
2. Choose a session to open that conversation.
3. Choose the tool's name to open its focus panel, **Tool: `<NAME>`**, where
   `<NAME>` is the tool. It lists the tool's sessions under the same filter.
4. **Check:** the address ends in `?tool=<NAME>` and **Clear** closes the
   panel.

With labeling on, the focus panel also splits the tool's tokens by the labeled
activity of each turn. **What the largest labeled calls were doing** lists
per-call summaries, which need **Read captured request content** on every
project. See [labeling tiers](intelligence.md#labeling-tiers).

## If it's empty {: #empty}

**Nothing analysed in this window** means no request in the window has been
attributed yet. Choose **Show 30 days**, or wait for derivation to reach new
traffic. A gateway request appears here only after it has been analysed.

**By skill or workflow** is hidden until a call is attributed to a skill,
workflow or agent type. Calls stored before skill recognition shipped gain
names when their history is sent again, or when an operator rebuilds the
session from retained content; see
[safe operations](operability.md#safe-operations).

## Related {: #related}

- [See what you spent](see-what-you-spent.md)
- [Skills](skills.md)
- [MCP servers your agents use](observed-mcp-servers.md)
- [Sessions, turns and threads](sessions-turns-and-threads.md)
- [Capture, privacy and insight](capture-and-privacy.md#prerequisites)
- [Metrics: session token views](metrics.md)
