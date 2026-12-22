# Find your way around

Every page sits in one of three spaces, under the same header. What a page
shows depends on what your account may read, so two people can open the same
address and see different things.

**Who can do this:** anyone with an account.

## Spaces and Settings {: #spaces}

| Space | Who sees it | What it holds |
|---|---|---|
| **Personal** | Everyone | **Overview** and **Workspace**; under **Work**, **Sessions**, **Requests**, **Outputs** and **Findings**; under **Build**, **Jobs** and **Keys & connections** |
| **Organization** | Readers of aggregate reports across the organization or their units | **Overview**; under **Observe**, **People**, **Sessions**, **Work** and **Agents**; under **Money**, **Spend**, **Savings** and **Efficiency** |
| **Gateway** | Readers of organization reports, or holders of gateway or pricing settings. **Requests**, **Jobs** and **Providers** also need **Read operator data** | **Gateway overview**, **Routing**, **Requests**, **Jobs**, **Providers & Models** (with **Providers** as a tab) and **Optimization** |

Project-scoped readers and owners of traced applications get a short
**Organization overview** with only **View project workload** or **View my
applications**.

**Settings** is not a space. Its link sits at the foot of the sidebar when
you may open any settings area, and its sidebar starts with **Back to** the
space you came from. Settings addresses start with `/configure/`.

The sidebar lists only what you may open. A grouped entry, such as **Work**
or **Efficiency**, shows a tab strip under each page's title; tabs keep your
time window and shared filters.

<figure class="ix-shot"><img class="ix-shot-light" src="images/shell-one-space-personal-light.webp" alt="The Personal Overview inside the shell: the top bar with Search / Ask, Data Explorer and the account menu, and the sidebar in One space mode with the space switcher set to Personal above Home, Workspace, Work and Build." width="1440" loading="lazy"><img class="ix-shot-dark" src="images/shell-one-space-personal-dark.webp" alt="The Personal Overview inside the shell: the top bar with Search / Ask, Data Explorer and the account menu, and the sidebar in One space mode with the space switcher set to Personal above Home, Workspace, Work and Build." width="1440" loading="lazy"></figure>

### One space or all spaces {: #sidebar-mode}

Open the account menu (the person icon, top right):

- **Sidebar**: **One space** puts a space switcher at the top of the
  sidebar; **All spaces** lists each space as a collapsible group. An
  instance with one active account and at most one project starts on **All
  spaces**.
- **Home section** is where the logo and `/` take you. If you lose access to
  it, they fall back to Personal.

Both rows appear only when you may open more than one space. After signing
in, finance lands on **Spend**, a security administrator on
**Settings › Access**, and everyone else on Personal **Overview**.

## Header tools {: #header}

| Tool | What it does |
|---|---|
| **Search / Ask** (⌘K, or Ctrl+K on Windows and Linux) | Go to any page or settings tab you may open, or find a setting, saved view, item on the page or guide. Type a question and choose **Ask: …** to [ask about it](ask-about-your-usage.md). Reads **Search** when Ask is not offered to you |
| **Data Explorer** | [Build a query](build-a-query.md) as a chart or table |
| **Saved views** | Your [saved views](build-a-query.md#saved-views), then **All saved views** |
| **Notifications** (bell) | Updates, the setup checklist and MCP changes to review. See [Notifications and help](notifications-and-help.md) |
| **Docs** | **Ixway Documentation** and **API Documentation**. See [in-app Docs](notifications-and-help.md#docs) |
| Account menu | **Account settings**, **Set up MCP**, theme, sidebar mode, home section and **Log out** |

On narrow screens, the ☰ button opens the sidebar. **Feedback and bugs** at
the foot of the sidebar [reports a problem](notifications-and-help.md#report).

## Read a page {: #read-a-page}

Most pages share one heading layout:

- **Scope line** under the title: window, whose data, count and freshness,
  such as `7d · mine · 12 requests · updated 14:02 UTC`.
- **(i)** beside the title says what the page counts.
- **Live pulse** marks a page that updates itself.
- **Saved views** keeps the current filters; see
  [saved views](build-a-query.md#saved-views).
- **Filter bar**: window presets, **Custom range** in UTC, then filters.
  Each applied filter is a chip that ✕ removes. An `ignored …` chip is a
  filter a link carried that this page cannot apply.
- **Drills**: most rows, bars and figures open a narrower page. A ← button
  beside the chips leads back.

Filters live in the address, so links, reloads and Back keep them.

## Why you see what you see {: #access}

Three separate things decide what a page shows you.

| What decides | What it controls | Example |
|---|---|---|
| Role and capabilities | Which pages open | **Read aggregate reports** opens Organization figures; **Identify people in reports** adds **People**, **Sessions**, **Work** and **Efficiency**; **Read operator data** then adds Gateway **Requests**, **Jobs** and **Providers** |
| Disclosures | Whether content shows | Without **Read captured request content**, or **Own content** for your own requests, a request reads **Content not disclosed** |
| Scope | Which rows count | A project grant counts that project only. A unit-scoped reader sees **Overview** and **People** pinned to their units |

**Personal** always means requests on personal keys you own, whatever your
role. An owner whose traffic runs on shared service keys sees an empty
Personal space.

A request, session or output page opens for owners and operators who read
every project with every disclosure, for the owner of the key behind it,
and for a leader whose scope covers it. A session page needs every request
in it on your keys, or in the leader's scope. A unit-scoped leader's scope
is the people in their units, never unattributed traffic, and needs
**Show individual people** on with a minimum group size of 1. Content shows
only with **Read captured request content** on the project. Anyone else gets
"This page is outside your permissions.", exactly as for a missing page.

Prose beside a named person, such as a session's purpose, needs one more
organization-wide switch: **Show narratives on person pages**. It is off by
default and no role overrides it. Each withheld row says so. See
[person visibility](data-and-privacy.md#person-visibility).

## Related {: #related}

- [See your own usage](your-own-usage.md)
- [Why is this page empty?](why-is-this-page-empty.md)
- [Role presets](access.md#role-presets)
- [Where authority comes from](people-projects-and-keys.md#authority)
- [Notifications and help](notifications-and-help.md)
