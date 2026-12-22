# Review a session

A session is one reconstructed conversation: every request a coding tool or
app sent for one piece of work, with its subagents. Its page shows what it
was for, where the tokens went, when things happened and what was billed.

**Who can do this:** **Personal › Sessions** is open to everyone.
**Organization › Sessions** lists every session and needs organization-wide
**Read aggregate reports** and **Identify people in reports**. A session's
own page opens for owners and operators who read every project with every
disclosure, for you when every request in it ran on your keys, and for a
leader whose scope covers every request in it. A unit-scoped leader's scope
is the people in their units, so a session that crosses into another unit,
or holds unattributed traffic, stays closed. Without content access the page
shows metadata only.

**What you need first:** traffic from a client. Summaries and turn labels
also need labeling. See [Why is this page empty?](why-is-this-page-empty.md).

## Find the session {: #find}

- **Personal › Sessions** lists conversations with a request on your keys.
  A session someone else also sent requests in is listed, but its page is
  refused.
- **Organization › Sessions** lists the latest 200. Filter by model,
  archetype, outcome, person, unit, harness, repository or turn label. A
  default chip hides ixway's own labeling traffic; ✕ shows it.
- **Whole session** on a request's page, and **Recent sessions** on Personal
  **Overview**, open one directly.

Both lists also hide sessions of housekeeping alone, such as a title or
model check a harness sent under a session id of its own. The
**Housekeeping only: false** chip says so; ✕ shows them, and
`housekeeping_only=true` lists only those.

A row badged **pending** is not analysed yet, usually for a few seconds. It
opens the requests for its session id instead.

The **Session** column and the page's **Client session id** both show the
session id the client sent, not the page's own id. To send one, see
[send a session id](sessions-turns-and-threads.md#send-a-session-id).

## Read the header and summary {: #summary}

The header shows the request count, start time and cost, plus **Running**
while a request is in flight. Below it are **Client session id**,
**Harness**, **Project** and, once labeled, **Topics**. **Times** switches
every clock on the page between **Elapsed**, **UTC** and **Local**.

**Session Summary** says what the session was for, marked ✦. It is inferred
from turn labels: a summary, not a measurement. **Properties** lists the
project, activity, domain, archetype, outcome and keywords; each opens the
matching sessions or turns. A summary that is behind says "The session has
continued since this was written".

<figure class="ix-shot"><img class="ix-shot-light" src="images/session-summary-expanded-light.webp" alt="A session&#x27;s Session Summary panel, expanded: the inferred purpose and narrative marked ✦, and Properties opened to show its tags, such as Analyze, Documents, Focused task and Partial." width="1200" loading="lazy"><img class="ix-shot-dark" src="images/session-summary-expanded-dark.webp" alt="A session&#x27;s Session Summary panel, expanded: the inferred purpose and narrative marked ✦, and Properties opened to show its tags, such as Analyze, Documents, Focused task and Partial." width="1200" loading="lazy"></figure>

## Pick a tab {: #tabs}

A session with more than one agent opens on **Replay**; otherwise on
**Flame graph**.

| Tab | Answers | Shows |
|---|---|---|
| **Flame graph** | Where did the tokens accrue? | The **Conversation tree**; a frame's width is its tokens. Hover or focus a frame for details. **Largest frames**, **Reconciliation** and **Unplaced attribution** follow |
| **Timeline** | When did things happen? | **Wall clock**, **Upstream work**, **Overcommit** and **Peak in flight**; the turn path and outputs; **Requests over time**, one lane per agent; the slowest requests |
| **Replay** | Who did what, in what order? | Each agent as a card in its spawn tree, played back with a scrubber: model and route, running tool, token totals and turn label. Idle stretches are compressed |
| **Billed** | What did each request cost? | **Input**, **Output** and **Priced**, then **Billed tokens, request by request**. A filtered view adds a **Cost** tile for the matching requests |

**Overcommit** above 1× means requests overlapped. The flame graph counts
each unique block once, while **Billed** counts every re-send, so its total
is larger. **Input** counts every input token, uncached input plus cache
reads plus cache writes; **Output** includes reported reasoning. Under each request, the
billing tiers as the provider reported them are named **Uncached input**, **Cache read**, **Cache write**,
**Output, reasoning** and **Output, text** (with the cache-write tiers split by lifetime, where reported). Spend sums priced requests only;
the session heading carries it with the count of requests with no price. See
[Fix unpriced requests](fix-unpriced-requests.md).

<figure class="ix-shot"><img class="ix-shot-light" src="images/session-replay-multi-agent-light.webp" alt="A session&#x27;s Replay tab paused partway through: each agent as a card in its spawn tree with its model, running tool and token totals, the playhead on the track below with Play and the speed controls, and the Story beside it." width="1200" loading="lazy"><img class="ix-shot-dark" src="images/session-replay-multi-agent-dark.webp" alt="A session&#x27;s Replay tab paused partway through: each agent as a card in its spawn tree with its model, running tool and token totals, the playhead on the track below with Play and the speed controls, and the Story beside it." width="1200" loading="lazy"></figure>

### Filter the session {: #filter}

The filter bar under the tabs starts with **Backend**, **Status** and
**Class**. A note then says how the open tab responds; the flame graph, for
example, is recomputed from the matching requests only.

## Panels {: #panels}

Below **Flame graph**, **Timeline** and **Billed** (not **Replay**):

| Panel | Shows | More |
|---|---|---|
| **Tool calls** | Every call's result size and failures, and the subagent an agent call started. Ignores the filter | |
| **Requests** | The latest matching requests; each opens its page | [Find a request](find-a-request.md) |
| **Network** | Where the session's calls went | [Network destinations](network-destinations.md) |
| **MCP servers** | MCP servers the session called | [Observed MCP servers](observed-mcp-servers.md) |
| **Skills and workflows** | What the tool calls ran under | [Skills](skills.md) |
| **Composition** | The analysed token breakdown | [What agents are made of](what-agents-are-made-of.md) |

**Network**, **MCP servers** and **Skills and workflows** appear only when
the session has some.

## If it's not there yet {: #empty}

| You see | Meaning | Next |
|---|---|---|
| **pending** row, or **No tree yet** | Analysis runs in the background, usually within seconds | Wait. If it stays, **re-run analysis** (**Re-derive requests** on [Settings › Instance › Operations](instance.md#operations)) |
| A labeling or summary chip, such as **Labeling off** or **Summary pending** | No summary or turn labels yet | Follow the chip's link; each is explained in [labeling](why-is-this-page-empty.md#labeling) |
| A **Session** page with only **Requests** and **Content not disclosed** | Your access shows metadata only | Ask for **Read captured request content**, or **Own content** for your own requests |
| "This page is outside your permissions." | The session has a request outside your scope: someone else's key, or for a unit-scoped leader someone outside your units | Ask an owner or operator |

See [What spend was for](what-spend-was-for.md) for labels across sessions.

## Related {: #related}

- [Sessions, turns and threads](sessions-turns-and-threads.md)
- [Find a request](find-a-request.md)
- [Watch live traffic](watch-live-traffic.md#session)
- [Why is this page empty?](why-is-this-page-empty.md)
