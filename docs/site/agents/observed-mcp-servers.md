# MCP servers your agents use

This page reports the MCP servers seen in your agents' traffic. ixway's own
control MCP is different: see [which MCP?](integrate.md#which-mcp) and
[set up from your coding harness](coding-harness-mcp.md).

**Who can do this:** an organization-wide reader: Owner, Platform operator,
Finance, Leader or Security admin, unless the account is unit-scoped. The list
counts people and never names them. A server's own page names them only for a
reader with **Identify people in reports**.

**What you need first:** agent traffic through ixway that calls or carries MCP
tools. Capture is not required. See
[why is this page empty?](why-is-this-page-empty.md)

## Read the page {: #read}

Open **Organization › Observe › Agents** and the **MCP servers** tab
(`/agents/mcp-servers`). ixway reads servers from the tool names harnesses
send, such as `mcp__github__create_issue`. The naming rules per harness are in
[metrics: MCP servers](metrics.md).

| Tile | What it counts |
|---|---|
| **MCP servers** | Distinct servers, split into remote, unknown and declared |
| **MCP calls** | Calls to MCP tools, and their share of all tool calls |
| **MCP error rate** | Calls whose result the harness marked as an error. Unanswered calls are not failures |
| **People using MCP** | Distinct people the calls' requests resolve to |
| **Definition tokens** | Input tokens spent carrying MCP tool definitions, called or not |

**Servers** has one row per server and the way it is reached. A badge says
how, for example **Configured**, **IDE bridge** or **Declared to Anthropic**.
**Tools** expands to each tool's calls and definition tokens.

**MCP and built-in tools** splits every tool call by source, MCP or not.

<figure class="ix-shot"><img class="ix-shot-light" src="images/mcp-servers-tiles-and-table-light.webp" alt="MCP servers for the last 7 days: the MCP servers tile with its remote, unknown and declared split, the MCP calls, MCP error rate, People using MCP and Definition tokens tiles, and the Calls by server table below with one row per server, how it is reached and its calls, errors and sessions." width="1440" loading="lazy"><img class="ix-shot-dark" src="images/mcp-servers-tiles-and-table-dark.webp" alt="MCP servers for the last 7 days: the MCP servers tile with its remote, unknown and declared split, the MCP calls, MCP error rate, People using MCP and Definition tokens tiles, and the Calls by server table below with one row per server, how it is reached and its calls, errors and sessions." width="1440" loading="lazy"></figure>

## Transport is stated, not guessed {: #transport}

Whether a client-side server runs over stdio or HTTP is harness
configuration that never reaches the model. Most servers therefore read
**Unknown**, and the page counts them rather than guessing.

| Transport | When ixway shows it |
|---|---|
| **Remote** | A provider ran the calls, or a vendor connector did |
| **Local** | Claude Code's IDE bridge, which runs on the machine |
| **Unknown** | Everything else |

Codex telemetry says more when its logs reach ixway. A server's page then
lists the origin or `local process (stdio)` under **Reported by Codex**.

## Servers declared to a provider {: #declared}

A request can name a remote server for the provider to call: an Anthropic
`mcp_servers` entry or an OpenAI Responses `mcp` tool. ixway records each
declaration, even for traffic in privacy mode. It gets its own row, apart from
a client-side server with the same name.

| The declaration record keeps | The declaration record leaves out |
|---|---|
| The provider and the server's label | Tokens, `authorization` values, header names and values |
| The origin: scheme, host and a non-default port | The URL's path, query, fragment and user information |
| A connector's id, the transport and whether credentials were sent | A tunnel id, the server description, allowed tools and approval settings |

With capture on, the stored request body still holds the whole declaration,
with its credentials redacted, until raw-capture retention removes it.
Privacy-mode traffic stores no body.

Declared does not mean connected. Only the provider's own MCP calls show the
server was reached, so a declared server without them says **no provider call
seen**. A request translated to another provider's API declares nothing,
because that provider never received the field.

## Definition tokens and "on demand" {: #definition-tokens}

**Definition tokens** are the input tokens spent carrying a server's tool
schemas in context, whether or not anything was called. A server with large
definitions and few calls is a candidate to trim.

**on demand** means the server was called but its definitions never rode a
request: Codex code mode or a tool-search harness loaded them. It reads **on
demand** rather than 0, which would look like missing data.

## Open a server {: #server}

Choose a row to open the server's page under the same filter.

| Section | What it shows |
|---|---|
| **MCP details** | **Kind**, **Connections** (one line per source, with origin, scope and credentials), **Definitions**, **Harnesses**, **Tools**, first and last call, **Names on the wire** |
| **Same name, reached another way** | Other rows with this name, such as a client's `github` beside the one Anthropic reached |
| **Tools** | Calls, errors, definition tokens, **Result tokens**, **Per call** and **Carried** (re-sent results) |
| **Endpoints** | Hosts in URLs passed to the server's own browser or fetch tools |
| **People**, **Sessions** | Who called it, for readers who may see people |

## If it's empty {: #empty}

No server means no tool in the window had a recognized MCP name. Zed and
Goose name MCP tools without a prefix, so their calls count as built-ins.
**See every tool's tokens →** opens Composition, which counts every tool.

## Related {: #related}

- [Which MCP?](integrate.md#which-mcp)
- [What your agents are made of](what-agents-are-made-of.md)
- [Network destinations](network-destinations.md)
- [AI bill of materials](ai-bill-of-materials.md)
- [Privacy mode](data-and-privacy.md#privacy-mode)
