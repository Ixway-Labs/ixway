# Network destinations

**Network** lists the hosts your agents reached through their tools: web
fetches and searches, shell commands such as `curl`, `ssh` or `git clone`,
package installs, browser navigation and provider-run tools.

**Who can do this:** an organization-wide reader: Owner, Platform operator,
Finance, Leader or Security admin, unless the account is unit-scoped. The list
counts people. A host's page names them only for a reader with **Identify
people in reports**.

**What you need first:** agent traffic through ixway whose tools reach the
network. Capture is not required. See
[why is this page empty?](why-is-this-page-empty.md)

## What is never stored {: #never-stored}

A destination is read from the call's own arguments as the request passes.
ixway keeps the host, an explicit port, the scheme, a category, who ran the
call, how sure the reading is and the program that connects.

A destination keeps nothing past the host: no path, query string, user
information, header, body or remote shell command, with or without capture.
What a web search or fetch asked for is kept apart from it: the search query,
and the URL with credentials dropped and query values masked. Those are kept
while capture or **Analyze without stored bodies** is on, and only until the
content window closes. See
[when capture is off](data-and-privacy.md#capture-off).

> #### A destination is an attempt {: .info}
>
> The page shows where a call said it would connect. ixway does not see the
> connection itself, so a call marked successful may still have failed to
> connect.

## Hosts and categories {: #hosts-and-categories}

Open **Organization › Observe › Agents** and the **Network** tab
(`/agents/network`).

| Tile | What it counts |
|---|---|
| **Network calls** | Tool calls that reach the network, and their share of all tool calls |
| **Hosts** | Distinct named hosts |
| **Provider-executed** | Searches and fetches the provider ran |
| **Error rate** | Calls whose result the harness marked as an error |
| **People** | Distinct people the calls' requests resolve to |

**Hosts** has one row per host the calls named, with **Scope**, **Category**,
**Via** (the program), **Executed by**, calls, errors, sessions and people.

**By category** counts every network call by kind, such as **Web fetch**,
**HTTP client**, **Version control** or **Package registry**. Its **Without a
host** column holds calls whose destination the wire does not carry: a
provider's search, a configured git remote, or `curl "$URL"`. Those calls are
counted here but name no host.

**Executed by** says whose machine connected: **Agent machine**,
**Provider**, **MCP server** or **Unknown**.

<figure class="ix-shot"><img class="ix-shot-light" src="images/network-hosts-and-categories-light.webp" alt="Network for the last 7 days: the Network calls, Hosts, Provider-executed, Error rate and People tiles above the Hosts table with Scope, Category, Via, Executed by and calls for each host." width="1440" loading="lazy"><img class="ix-shot-dark" src="images/network-hosts-and-categories-dark.webp" alt="Network for the last 7 days: the Network calls, Hosts, Provider-executed, Error rate and People tiles above the Hosts table with Scope, Category, Via, Executed by and calls for each host." width="1440" loading="lazy"></figure>

## Scope {: #scope}

**Scope** is read from the host name itself:

| Scope | Hosts |
|---|---|
| **This machine** | `localhost` and loopback addresses |
| **Private network** | Private and link-local addresses, `.internal` or `.local` style names, and single-label names |
| **Public** | Everything else that names a host |
| **Unknown** | The scope cannot be read |

## Open a host or a category {: #detail}

Choose a host row (`/agents/network/hosts/<host>`) or a category row
(`/agents/network/categories/<category>`). Both keep the page's filter.

| Section | What it shows |
|---|---|
| **At a glance** | Scope, categories, ports and schemes, who executed, harnesses, programs, first and last call |
| **Hosts** | A category's named hosts, then the calls that named none |
| **How it was reached** | Each tool, program, port and **Confidence** behind the calls. An MCP tool opens its server |
| **People**, **Sessions** | Who made the calls, for readers who may see people |

**Confidence** is **exact** from a structured field, **parsed** from a shell
command, **implied** for a program's usual host (`npm install` reaches
`registry.npmjs.org` unless you use a mirror), and **dynamic** when the host
is built at run time.

## If it's empty {: #empty}

Not seen: traffic inside scripts and builds (`python sync.py`, `make`), and an
MCP server's own requests. Remote MCP servers are on the
[MCP servers](observed-mcp-servers.md) page instead. Calls stored before this
reading shipped gain destinations when their history is sent again.

## Related {: #related}

- [MCP servers your agents use](observed-mcp-servers.md)
- [AI bill of materials](ai-bill-of-materials.md)
- [Capture, privacy and insight](capture-and-privacy.md)
- [Metrics: network](metrics.md)
