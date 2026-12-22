# See what AI work produced

Outputs lists the concrete things your sessions produced: commits, pull
requests, merges, files, deployments and more. Each output links to the
turn that made it and to what that turn cost.

**Who can do this:** **Organization › Observe › Work › Outputs**
(`/outputs`) needs organization-wide reporting with **Identify people in
reports** (`people_read`). Everyone has **Personal › Outputs**
(`/me/outputs`), which lists outputs from sessions on keys you own. An
output's own page opens for owners and operators who read every project
with every disclosure, for you when the output came from your key, and for
a leader whose scope covers its whole session. Other readers of `/outputs`
see the rows without a link.

**What you need first:** traffic on keys that capture content. Outputs are
read from tool calls and their results, so a key with capture off mints
none. See [why is this page empty?](why-is-this-page-empty.md#content).

## What counts as an output {: #kinds}

ixway reads outputs from tool results. No labeling model is involved.

| Kinds | Examples |
|---|---|
| Code | commit, pull request, merge, tag, release |
| Content | file, document, page, message, ticket |
| Systems | deployment, data change |

Each output has a **locator**: a commit hash, a URL, a repository-relative
path or, failing those, the command. Commit subjects and pull request
titles are kept while **Store output descriptions** is on (the default).

## Confidence {: #confidence}

Every output says how its locator was read:

| Confidence | Read from |
|---|---|
| **exact** | The producer's own result, such as `git commit` printing the hash |
| **inferred** | The tool input or a neighbouring line. Files are always inferred, because their paths come from tool input |
| **reported** | The client stated it |

## Read the Outputs page {: #read}

Open **Organization › Observe › Work › Outputs**. The window defaults to
7 days.

<figure class="ix-shot"><img class="ix-shot-light" src="images/outputs-grouped-by-pull-request-light.webp" alt="The Outputs page's Pull requests panel for the last 7 days: each pull request with its link, title, the role the session played and the commits under it." width="1440" loading="lazy"><img class="ix-shot-dark" src="images/outputs-grouped-by-pull-request-dark.webp" alt="The Outputs page's Pull requests panel for the last 7 days: each pull request with its link, title, the role the session played and the commits under it." width="1440" loading="lazy"></figure>

| Panel | Shows |
|---|---|
| **Outputs by kind** | Outputs by kind, files included. A kind narrows the page |
| **Outputs by repository** | Outputs by the repository their locator resolved to |
| **Pull requests** | Each pull request with the commits under it, and the role the session played |
| **Evidence quality** | Outputs by confidence, the share with a resolved repository, and **Keys with capture off** |
| **Work products** | What the labeler recorded as produced |
| **Outputs over time** | Outputs per period, by kind |
| **Outputs** | The list, newest first |

The commits under a pull request are a reading of the session: same branch
or repository, made before the pull request opened. They are not the
repository's own answer.

In the **Outputs** list:

1. Choose **List** or **By repository** to group the rows. The **Pull
   requests** panel groups commits under each pull request. **By repository** needs access to captured content.
2. Choose **Hide files** to drop file outputs from a busy list.
3. Select a badge to narrow the page to that kind, repository or
   confidence.
4. Select a row to open the output. Select its session cell to open the
   producing turn on the session timeline.

A locator links out of ixway only when an administrator turns on **Allow
links to captured URLs**. Otherwise it is shown as text. See
[outputs settings](data-and-privacy.md#outputs).

## Outputs and work products {: #work-products}

An **output** is durable: a detector read it from a tool result, so it
survives relabeling. A **work product** is the labeler's description of
what a turn produced. It needs labeling, and the labeler only titles it;
a detector still proves it exists.

## What an output cost {: #cost}

Open an output to see **Where it is**, **Properties**, **What it cost**,
**Where it was made**, **Timeline**, **Related outputs** and **The label's
view**.

**What it cost** shows two figures:

| Figure | Covers |
|---|---|
| **Turn cost** | The requests that served the turn that produced it |
| **Session cost to this turn** | Every request in the session up to the end of that turn |

These are two figures, never a share of the session: five commits do not
split a session's cost five ways. If a request was unpriced, the figure
says how many and is partial. See [pricing](pricing.md).

## Who sees titles and locators {: #disclosure}

- Without access to captured content, you see every output's kind,
  confidence, session and time. The locator, title and link are withheld.
- On a named person's rows, titles follow the person-level narratives
  switch, which is off by default. See
  [person-level visibility](data-and-privacy.md#person-visibility).

## If it's empty {: #empty}

| You see | Why | Do this |
|---|---|---|
| `Outputs are minted from tool results while content is retained` | No outputs in the window | Choose **Show 30 days** |
| **Keys with capture off** is above zero | Those keys mint no outputs | Send the work through a key that captures; see [capture](capture-and-privacy.md#capture) |
| **Work products** is empty | Labeling is off or has not reached these turns | See [turn on labeling](what-spend-was-for.md#labeling) |
| Rows read `content not disclosed` | You lack content access | Ask an administrator for the grant |

## Related {: #related}

- [See what spend was for](what-spend-was-for.md)
- [Review a session](review-a-session.md)
- [Capture, privacy and insight](capture-and-privacy.md)
- [Outputs settings](data-and-privacy.md#outputs)
- [Why is this page empty?](why-is-this-page-empty.md)
