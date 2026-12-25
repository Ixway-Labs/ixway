# See your own usage

The Personal space shows what your own keys did: spend, requests, sessions,
outputs and efficiency findings. "Mine" means requests sent on personal keys
you own, whatever your role.

**Who can do this:** anyone with an account.

**What you need first:** a personal key in use. Requests on shared service
keys, or on someone else's key, never appear here. See
[Get a key](get-a-key.md) and [Why is this page empty?](why-is-this-page-empty.md).

## Overview {: #overview}

**Personal › Overview** (`/me`) compares this period with the one before it.
Choose **24h**, **7d** or **30d**; **7d** is the default.

| Tile | Shows |
|---|---|
| **My spend** | Priced cost of your requests. Unpriced requests are counted beside it as a `+N`, never as $0 |
| **Tokens** | **Input** → **Output** of the requests on your keys that reported usage, with the share of Input read from cache. Your own keys only |
| **Requests** | Requests on your keys |
| **Saved vs baseline** | Baseline cost minus spend, over requests priced on both sides |
| **Outputs** | Commits, pull requests and other outputs your sessions produced |

When fewer than half your requests are priced, **Tokens** leads the row and
the spend tile reads **Spend, subtotal**, with how many of your requests are
priced.

**Saved vs baseline** compares your spend with a reference model. It is not
money returned to you. See [Measure savings](measure-savings.md).

Below the tiles:

- **Spend by model**: a donut of spend or tokens, or a table. A model opens
  your requests for it.
- **Recent sessions**: your five latest, by purpose where labeled.
- **Findings**: open findings last seen in the chosen period, linked to
  Personal **Findings** for the same period. Findings are kept for 30 days, so
  a longer period counts 30 days.

<figure class="ix-shot"><img class="ix-shot-light" src="images/personal-overview-populated-light.webp" alt="Personal › Overview for the last 7 days: the Tokens, Spend, Requests, Saved vs baseline and Outputs tiles, with Spend by model (Chart and Table switch), Recent sessions and Findings below them." width="1440" loading="lazy"><img class="ix-shot-dark" src="images/personal-overview-populated-dark.webp" alt="Personal › Overview for the last 7 days: the Tokens, Spend, Requests, Saved vs baseline and Outputs tiles, with Spend by model (Chart and Table switch), Recent sessions and Findings below them." width="1440" loading="lazy"></figure>

## Workspace {: #workspace}

**Personal › Workspace** (`/workspace`) shows the projects you belong to,
their recent model activity, and keys for them.

1. Choose a project in **Selected project**.
2. Read **Spend by model** for the last 7 days: **Requests**, **Spend**
   and **Unpriced requests** per model. It covers your personal keys, or the
   whole project where your access allows.
3. Under **Keys & connections**, name a **Personal inference key** and
   select **Create key**. Or, under **Connect a tool**, choose Claude Code,
   Codex or OpenAI Chat / SDK and select **Create connection**.
4. **Check:** the new key appears under **Project keys**.

**API keys** opens Keys & connections, and **Explore activity** opens Data
Explorer. Keys are covered in [Get a key](get-a-key.md).

<figure class="ix-shot"><img class="ix-shot-light" src="images/workspace-project-and-keys-light.webp" alt="Workspace with the Selected project picker, the request, spend and model tiles, Model activity for the last 7 days, and Keys &amp; connections offering a Personal inference key and Connect a tool." width="1440" loading="lazy"><img class="ix-shot-dark" src="images/workspace-project-and-keys-dark.webp" alt="Workspace with the Selected project picker, the request, spend and model tiles, Model activity for the last 7 days, and Keys &amp; connections offering a Personal inference key and Connect a tool." width="1440" loading="lazy"></figure>

## Requests {: #requests}

**Personal › Requests** (`/me/requests`) lists each call on your keys, with
**History** and **Live** modes. Its filters never name other people. See
[Find a request](find-a-request.md) and
[Watch live traffic](watch-live-traffic.md).

## Sessions {: #sessions}

**Personal › Sessions** (`/me/sessions`) lists conversations that include a
request on a key you own. Counts and cost cover your requests only. The
**Attributed** figure and work projects show only when nobody else sent a
request in the session. A row opens the session only in that case; see
[Review a session](review-a-session.md).

## Outputs {: #outputs}

**Personal › Outputs** (`/me/outputs`) lists what your sessions' tool calls
produced: **Outputs by kind**, **Outputs by repository**, then one row each.

- An output is yours when the request that started its turn ran on your key.
- Locators, titles, repositories and the **Repository** filter need **Own
  content** or **Read captured request content**.

Kinds and confidence are explained in
[What AI work produced](what-ai-work-produced.md).

## Findings {: #findings}

**Personal › Findings** (`/me/findings`) lists efficiency findings last seen
in your traffic: totals, **By type**, **Requests with findings per day**,
then each finding. Narrow it with **Finding type**.

You see findings about your own work whatever the organization's settings say
about showing people. When a new one appears, the notification bell says so for
seven days or until it is reviewed. The page opens on **7d**; a period longer
than 30 days shows 30.

A finding is a lead to review, not a measured saving. This page is
read-only. Reviews happen on **Efficiency › Findings**, which readers who may
open it reach through **Go to Efficiency**. See
[Efficiency findings](efficiency-findings.md).

## If it's empty {: #empty}

| You see | Why | Next |
|---|---|---|
| **Nothing on your keys in this window** | No request on a key you own in the window | Try **30d**, or open **Your keys** |
| **Connect your first provider** | You may add providers and none exist yet | [Connect a provider](connect-a-provider.md) |
| **No projects yet** | You belong to no project | Ask your organization owner for project access |
| **No outputs …** | No tool result in your sessions named an output, or its content was not kept | [Outputs](why-is-this-page-empty.md#content) |
| **No findings …** | No efficiency scan has found anything in your traffic | [Findings](why-is-this-page-empty.md#analysis) |

## Related {: #related}

- [Find your way around](find-your-way-around.md)
- [Track jobs](track-jobs.md)
- [Get a key](get-a-key.md)
- [People, projects and keys](people-projects-and-keys.md)
