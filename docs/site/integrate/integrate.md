# Integrate with ixway

ixway has four kinds of credential, and each opens one family of endpoints.
Pick the credential for the job, then follow the page for it.

## Which credential goes where {: #credentials}

| Credential | Prefix | Opens | Cannot open | Where you get it |
|---|---|---|---|---|
| Inference key | `ixk_` | Model requests (`/v1/messages`, `/v1/chat/completions`, `/v1/responses`, `/v1/embeddings`, `/v1/completions`, `/v1beta/models/…`), `GET /v1/models`, `/v1/ixway/*`, `/v1/systemone` and the retrieval MCP at `/mcp` | `/api/admin/*`, `/api/mcp` | **Keys & connections › Inference keys**, or **Connect a harness** |
| Telemetry credential | `ixt_` | OTLP traces and logs (`/v1/traces`, `/v1/logs`) and annotations (`/api/telemetry/*`) | Model requests; it cannot spend model budget | **Connect a harness** (minted with the model key), **Agents › Applications** (owners and operators), or the admin API |
| Platform key | `ixa_` | The admin and query APIs (`/api/admin/*`) | Model requests and `/v1/ixway/*` | **Keys & connections › Platform keys** (owners and operators) |
| MCP token | `ixm_` | The control MCP at `/api/mcp`, acting as you | Model requests, `/api/admin/*`, and any change that needs a recent sign-in | **Keys & connections › MCP tokens** |

{: diagram="endpoints-and-keys" alt="Each key type opens one family of endpoints"}

Send a key as `Authorization: Bearer <KEY>`. Model routes also accept it in
`x-ixway-key` or `x-api-key`, and telemetry routes in `x-ixway-telemetry-key`.
`<KEY>` is the full credential, prefix included.

The deployment's `IXWAY_ADMIN_TOKEN` also opens `/api/admin/*`. It is a
recovery credential. Use a platform key for automation. See
[API keys](api-keys.md) for ownership, scopes, expiry and rotation.

## Which MCP? {: #which-mcp}

Three different things in ixway are called MCP:

| | Control MCP | Retrieval MCP | MCP servers your agents use |
|---|---|---|---|
| What it is | ixway's own MCP server. Your harness reads ixway and plans configuration changes that you approve | One tool, `ixway_retrieve`, that returns bytes compression shortened | A report of the MCP servers seen in your agents' traffic |
| Address | `/api/mcp` | `/mcp` | **Agents › MCP servers** in the app |
| Credential | Your `ixm_` MCP token | The `ixk_` key that sent the request | None; you sign in |
| Default | Always on | Off until an operator turns on retrieval | Always on |
| Read | [Set up from your coding harness](coding-harness-mcp.md) | [Retrieving folded originals](optimization.md#retrieval) | The MCP servers page |

{: diagram="which-mcp" alt="Three different MCP surfaces: ixway's control server, its retrieval server, and the servers your agents use"}

Connecting the control MCP does not send your model traffic through ixway.
That is a separate step with an inference key: see
[connect your tools](connect-your-tools.md).

If a harness that uses the control MCP also sends its model traffic through
ixway, its calls to ixway's tools are counted on **Agents › MCP servers** like
any other server's, under the name the harness gave the server.

## Where to go next {: #next}

| You want to | Read |
|---|---|
| Point Claude Code, Codex, Cursor or another harness at ixway | [Connect your tools](connect-your-tools.md) |
| Let a harness read and configure ixway for you | [Set up from your coding harness](coding-harness-mcp.md) |
| Call the gateway from your own code | [Call the gateway from your application](call-the-gateway.md) |
| Add discovery checks, spans and annotations in Python, TypeScript or Elixir | [Client SDKs](client-sdks.md) |
| Send traces and outcomes from an application or agent framework | [Application execution observability](execution-observability.md) |
| Create and manage keys | [API keys](api-keys.md) |
| Look up an endpoint, header or error | [API and harness integration](api.md) |
