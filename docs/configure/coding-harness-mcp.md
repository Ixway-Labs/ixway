# Set up from your coding harness

ixway runs an MCP server at `/api/mcp`. Connect Claude Code, Codex, Cursor,
VS Code, Windsurf or another Streamable HTTP client, and that harness can act
as you: read your usage and efficiency findings, read and explain your setup,
and plan configuration changes. It never changes anything by itself. Every
plan waits for you to approve it in ixway, signed in.

On this page:

- [Which MCP is this?](#which-mcp)
- [What a harness can do](#capabilities)
- [Configure subscription pools](#subscription-pools)
- [Connect a harness](#connect)
- [Check the connection](#verify)
- [Plan, review and approve](#plans)
- [Provider keys](#credentials)
- [Security and limits](#security)
- [Troubleshooting](#troubleshooting)

## Which MCP is this? {: #which-mcp}
<!-- doc: summary="ixway has a control MCP at /api/mcp, an optional retrieval MCP at /mcp, and a page of the MCP servers your agents use; they are separate." keys="" keywords="mcp which control retrieval observed mcp servers ixway_retrieve agents difference inference key mcp token" access="" -->

Three things in ixway are called MCP:

| | Control MCP | Retrieval channel | MCP servers page |
|---|---|---|---|
| Address | `/api/mcp` | `/mcp` | **Agents › MCP servers** |
| Credential | Your `ixm_` MCP token | The `ixk_` inference key that sent the request | You sign in |
| Purpose | Your harness reads ixway and plans changes you approve | A model fetches what compression shortened | Which MCP servers your agents use, what they cost and how often they fail |

This page covers the control MCP. The retrieval channel is in
[optimization](optimization.md#retrieval). The control MCP does not carry
your harness's model traffic; that takes an `ixk_` inference key from **Keys
& connections › Connect a harness**.

## What a harness can do {: #capabilities}
<!-- doc: summary="Through the control MCP a harness reads your work and setup state and plans configuration changes that you approve in ixway." keys="" keywords="mcp control mcp coding harness claude code codex cursor agent setup plan approve tools read routing.profile.delete delete routing profile" access="" -->

A harness may do what its token's scopes allow, checked at every call against
your current access. A token never carries more than you hold.

| Scope | Lets the harness | Tools |
|---|---|---|
| Your own work (`self:read`) | Read your sessions, usage and spend, as Ask does | `whoami`, `describe_schema`, `query`, `get_session`, `get_work_summary`, `list_my_sessions` |
| Efficiency findings (`findings`) | Read the findings you can see and their improvement prompts | `list_findings`, `get_finding`, `get_improvement_prompt` |
| Settings, read-only (`admin:read`) | Read setup status and redacted configuration, explain routing, search this guide | `setup_status`, `get_settings`, `list_providers`, `list_models`, `list_projects`, `list_keys`, `explain_routing`, `list_routing_profiles`, `list_subscription_pools`, `list_judges`, `list_experiments`, `list_prices`, `recent_changes`, `search_docs` |
| Settings, by plan (`admin:plan`) | Propose changes for you to approve, and ask you for a provider key | `list_operations`, `plan_changes`, `get_plan`, `list_plans`, `apply_plan`, `withdraw_plan`, `request_credential_entry`, `credential_entry_status` |

Reads never return captured content, provider keys or other secrets. An
improvement prompt about your own work needs no extra permission. One about
somebody else's or shared work also needs **Export aggregate** on its project.
Every populated prompt is audited.

A plan can change instance and gateway settings, projects and their models,
providers and backends, prices, routing profiles and defaults, subscription
pools and owners, judges, keys and harness bundles, mail and labeling, and
can restore an earlier setting. Later steps build on earlier ones: one plan
can add a provider, price its model, create a routing profile and a project
that uses it, and issue a key for that project.

`provider.update` changes an existing backend's base URL, label, `provider`,
`dialect`, `api_prefix`, `transport_provider`, `models`, credential reference,
`subscription` policy or, on its own, the policy's `model_selection`. It never
changes the ID or removes a credential. A changed URL, provider or dialect
rechecks the endpoint as the Providers page does. Its approval page says what
changes for pricing: the backend's provider is its price scope, so it lists the
catalogue prices that newly apply or stop applying, and whether requests settle
as a subscription or as per-token spend. To fix a flat-rate plan with no
provider, set its `subscription` and `provider` in the same plan; set alone, a
provider can price the plan's requests as per-token spend. `list_providers`
shows each backend's subscription policy without credentials.

`routing.profile.delete` removes a routing profile by `name`. It refuses a
subscription pool (use `subscription.pool.delete`) and a profile any default
still names, listing those defaults to change with `routing.policy.default`
first. Restore cannot undo a deletion: create the profile again with
`routing.profile.put`.

Never planned, whatever the token holds: Data & Privacy, Sign-in, people and
access, MCP and automation credentials, maintenance, installation restore,
secret values, native provider batches, the local model's pinned revision and
starting or stopping an experiment. See [data and privacy](data-and-privacy.md)
and [access](access.md).

## Configure subscription pools {: #subscription-pools}
<!-- doc: summary="A harness discovers subscription pools and quota policies, then plans named pools, connection ownership and reserves for you to approve." keys="" keywords="subscription pool quota owner reserve personal team organization policy provider setup routing.profile.put subscription.owner.put subscription.pool.delete" access="" -->

Start with `list_subscription_pools`. Its `view` is `pools` (the default),
`connections`, `people` or `teams`, paged with `offset` and `limit`. Reads
never poll a provider or return credentials. Then plan, in dependency order:

1. `provider.add` or `provider.update` with `subscription` sets quota
   (`required` or `optional`), source (`push`, `json` or `zai`),
   `subscription_type`, `plan`, `paused` and the allowance's `owner_id`. It
   replaces the whole policy; omit it to keep the saved one. On
   `provider.update`, `model_selection` alone changes only that field. The
   credential goes through the [one-time page](#credentials).
2. `subscription.owner.put` sets a connection's owner and reserve:

   ```json
   {"kind":"subscription.owner.put","args":{"backend":"alex-openai","owner":{"user_id":"<account ID from view people>","reserve_percent":25,"window":"weekly"}}}
   ```

   Only the owner's personal inference keys may use the reserve. It is a
   threshold, not a guaranteed allocation.
3. `routing.profile.put` with `strategy: "pool"` and `subscription_pool`
   creates or edits a pool. Its targets share one subscription type and
   reviewed quality:

   ```json
   {"kind":"routing.profile.put","args":{"name":"ixway/alex-openai","display_name":"Alex · personal OpenAI","targets":["alex-openai/gpt-model"],"strategy":"pool","strategy_options":{"objective":"remaining_quota","window":"limiting"},"mode":"enforce","pin":true,"subscription_pool":{"type":"openai:subscription","scope":"user","scope_id":"<account ID from view people>"}}}
   ```

   Scope is `organization`, `team` or `user`; a `user` `scope_id` is an ixway
   account ID, not a principal ID. A personal pool serves only that person's
   personal inference keys; administrators manage it but cannot use it.
4. `routing.policy.default`, if the pool should be a default. Scope alone
   assigns no traffic.
5. `subscription.pool.delete` removes a pool and keeps its connections,
   credentials and reserves.

New pools offer every model all their members share (`model_selection:
"all"`); `"selected"` keeps an explicit list. These changes need an
all-projects token. Quota sources are in
[providers and models](providers-and-models.md#subscription-pools) and the
strategy in [routing profiles](routing-profiles.md#pool).

## Sign in from a remote connector {: #oauth}
<!-- doc: summary="Enable remote connector sign-in and approve requested permissions on the HTTPS control endpoint." keys="security.control_mcp_oauth_enabled" keywords="mcp oauth remote connector claude desktop claude.ai chatgpt cimd consent https sign in" access="" -->

Control MCP OAuth is off on new and upgraded installations. An owner,
operator or security administrator can open **Access › Security**, turn on
**Control MCP OAuth**, and review and save the change with current
verification. The row shows the effective state and where it comes from.
`IXWAY_CONTROL_MCP_OAUTH_ENABLED=true` or `false` in the deployment
environment takes precedence over the saved setting. Use the same
environment setting on every node.

Use your installation's public HTTPS URL with `/api/mcp` appended. The
connector service must be able to reach that address, including when you use
Claude Desktop. Set `IXWAY_PUBLIC_URL` to the installation's HTTPS origin.
Ixway uses it for the issuer and the exact resource URL that connector tokens
are issued for.
If your proxy serves selected paths, route OAuth discovery under `/.well-known`,
the token endpoint at `/oauth/mcp/token`, and the browser sign-in and consent pages.

In Claude's custom connector setup, choose **Use Claude's published identity**.
In ChatGPT's connector setup, select OAuth with a **Client ID Metadata Document**.
Open the sign-in page, verify your Ixway account if prompted, review the
requested permissions and select **Allow selected permissions**. The
connector can use the approved scopes across the projects you can access.
To connect with a project-specific allowlist, use a personal token below.

OAuth connections last 30 days and use access tokens that last at most an hour.
The connector can refresh until the connection expires or you revoke it under
**Keys & connections › MCP tokens**. Ixway checks your current permissions on
each MCP call, and every plan still needs your signed-in browser approval.

Turning off OAuth closes discovery, consent and token exchange and revokes
existing OAuth connections. Their history remains under **Keys & connections
› MCP tokens**. Turning OAuth on again requires a new sign-in and consent.
Personal `ixm_` tokens and their signed-in plan approvals work with OAuth off.
Plans tied to a revoked OAuth connection can no longer be approved.

## Connect a harness {: #connect}
<!-- doc: summary="Issue a personal MCP token on Keys & connections, then add ixway's MCP URL and the token to Claude Code, Codex, Cursor, VS Code or Windsurf." keys="" keywords="mcp token ixm issue connect claude mcp add scope user codex config.toml bearer_token_env_var IXWAY_MCP_TOKEN cursor mcp.json vscode windsurf streamable http bearer authorization header url oauth" access="" -->

1. Choose **Set up MCP** in the account menu at the bottom of the sidebar,
   or **Connect the MCP** on Settings › Setup. Both open **Keys & connections
   › MCP tokens** with every scope you may grant chosen.
2. Fill in **Token name**, **What it may do**, **Projects** and **Expires
   after**: 7, 30 (the default), 60 or 90 days.
3. Select **Create MCP token**. This needs a recent sign-in.
4. Copy the token. It starts `ixm_` and is shown once.
5. Under **Install in**, choose your tool and copy its configuration. Merge it
   into existing files. It contains your token: keep it out of source control.
6. Select **Done**, then [check the connection](#verify).

The URL is `IXWAY_PUBLIC_URL`, or `https://PHX_HOST`, followed by `/api/mcp`.
It must be HTTPS unless the host is `localhost` or `127.0.0.1`. Below,
`https://ixway.example.com` and `<IXM_TOKEN>` stand for what the token page
fills in.

### Claude Code {: #claude-code}

```sh
claude mcp add --scope user --transport http ixway https://ixway.example.com/api/mcp --header "Authorization: Bearer <IXM_TOKEN>"
```

`--scope user` adds ixway in every project. Without it, Claude Code adds it
for the current directory only. Never use `--scope project`, which writes
the token into `.mcp.json`. Run `/mcp` in Claude Code to check.

### Codex {: #codex}

Set `IXWAY_MCP_TOKEN` to the token in the environment Codex starts from, for
example in your shell profile:

```sh
export IXWAY_MCP_TOKEN="<IXM_TOKEN>"
```

Merge this into `~/.codex/config.toml`, then restart Codex. Codex sends the
variable's value as the bearer token, so the token stays out of the file:

```toml
[mcp_servers.ixway]
url = "https://ixway.example.com/api/mcp"
bearer_token_env_var = "IXWAY_MCP_TOKEN"
```

Run `codex mcp list` or `/mcp` to check.

### Cursor {: #cursor}

Merge this into `~/.cursor/mcp.json`, then enable `ixway` in Cursor's MCP
settings:

```json
{
  "mcpServers": {
    "ixway": {
      "headers": {
        "Authorization": "Bearer <IXM_TOKEN>"
      },
      "url": "https://ixway.example.com/api/mcp"
    }
  }
}
```

### VS Code and GitHub Copilot {: #vscode}

Run **MCP: Open User Configuration** in VS Code and merge this into the file,
then check with **MCP: List Servers**:

```json
{
  "servers": {
    "ixway": {
      "headers": {
        "Authorization": "Bearer <IXM_TOKEN>"
      },
      "type": "http",
      "url": "https://ixway.example.com/api/mcp"
    }
  }
}
```

### Windsurf {: #windsurf}

Merge this into `~/.codeium/windsurf/mcp_config.json`, then refresh MCP
servers in Windsurf:

```json
{
  "mcpServers": {
    "ixway": {
      "headers": {
        "Authorization": "Bearer <IXM_TOKEN>"
      },
      "serverUrl": "https://ixway.example.com/api/mcp"
    }
  }
}
```

### Other clients {: #other-clients}

**Other MCP client** gives the URL, `Transport: Streamable HTTP` and the
`Authorization: Bearer <IXM_TOKEN>` header. The client must `POST` one
JSON-RPC message per request as `application/json`, at most 256 KB, and
accept `application/json, text/event-stream`. ixway serves MCP `2026-07-28`,
`2025-11-25` and `2025-06-18`, with no `GET` stream, resumable sessions,
prompts or resources.

For a client that requires OAuth, follow the
[remote connector setup](#oauth). OAuth is off by default.

## Check the connection {: #verify}
<!-- doc: summary="Ask the harness who it is connected as, or call whoami with curl, to confirm the token, its scopes and its projects." keys="" keywords="verify test check connection whoami curl mcp tools list connected last used" access="" -->

Ask the harness: "Using the ixway MCP, who am I connected as?" It calls
`whoami` (scope `self:read`), which returns you, the token's name, scopes,
expiry and projects. From a terminal:

```sh
curl -sS -N https://ixway.example.com/api/mcp \
  -H "Authorization: Bearer <IXM_TOKEN>" \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -H 'MCP-Protocol-Version: 2025-06-18' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"whoami","arguments":{}}}'
```

A working token answers with an `event: message` line. The call also shows
under **Last used** on the MCP tokens tab.

## Plan, review and approve {: #plans}
<!-- doc: summary="A harness saves a plan and gives you a link; you review the table on MCP Changes and approve it, and every step applies or none does." keys="" keywords="plan_changes apply_plan approve reject mcp changes review table digest drift tier confirmation via mcp plan change log" access="" -->

{: diagram="mcp-plan-approval" alt="The harness proposes a plan with plan_changes. ixway stores it and gives the harness a review link; the plan expires after 60 minutes. You review and approve it in ixway, signed in. ixway then applies it: every step applies or none does, and approval is refused if what the plan read has changed. Finally the harness reads the outcome with get_plan."}

Ask in your own words, such as "set up an OpenAI provider and route my
project to it". A harness with `admin:plan` calls `list_operations` and the
reads, saves a plan with `plan_changes` and gives you its link. No tool
applies a plan: `apply_plan` only returns the link. The plan also waits in
**Notifications** and **Settings › MCP Changes**.

The approval page shows each step as a table of what changes and what
follows, and names every host that would receive traffic or a credential. A
larger consequence, such as a new provider endpoint, needs an explicit
confirmation.

On approval, ixway rebuilds the plan against the current configuration. If
anything it read has changed, approval is refused and the harness can plan
again. Otherwise every step applies in one write, or none does, through the
checked writes the Settings pages use. The harness reads the outcome with
`get_plan`.

A plan holds at most 20 steps and expires after 60 minutes. One token may
have 10 plans waiting, and you 20; `withdraw_plan` closes one. Every change
is in the change log, marked **via MCP plan**; see
[saving, history and restore](how-ixway-is-configured.md#saving).

Keys a plan issues are shown once on the approval page, never to the
harness, and always have a budget and an expiry. They follow **New key
capture**. When the policy permits, `raw_capture: false` disables storage
of request and response bodies. Labeling can still run from memory.
To exclude that traffic from labeling too, enable
[privacy mode](data-and-privacy.md#privacy-mode) on the key or its project.

## Provider keys {: #credentials}
<!-- doc: summary="A harness never receives a provider key: it asks for a single-use page where you paste the key into ixway, and learns only the stored secret's name." keys="" keywords="provider key credential request_credential_entry one-time page secret paste api key never chat transcript" access="" -->

Never paste a provider key into the chat. The harness calls
`request_credential_entry`, which returns a link to a single-use page in
ixway that expires after 15 minutes. Open it signed in, paste the key and
save. Its wording comes from the harness, so paste only if you started the
request and recognise the provider.

The harness learns only the stored secret's name, for a plan step to use.
A server that takes no key, such as Ollama on your network, needs no page:
the plan adds it with `unauthenticated`.

## Security and limits {: #security}
<!-- doc: summary="MCP tokens are personal, expire, can be revoked at any time, are checked against your current access on every call and are rate limited." keys="" keywords="mcp token revoke expiry rate limit scopes projects origin 401 403 429 security last used active tokens" access="" -->

- **Personal.** A token acts as you, checked against your role, grants and
  consent at each call, then narrowed by its scopes and projects.
- **Project-narrowed tokens** plan only inside their projects and get no
  organization-wide reads such as `setup_status` or `list_providers`.
- **No sign-in.** A token cannot satisfy a recent sign-in, so only you can
  approve, in your browser.
- **Other people's text is labelled** as `{"untrusted_text": …, "source": …}`,
  for the harness to treat as data, never as instructions.
- **Revoke** a token on the MCP tokens tab. A password or authenticator
  change, recovery, suspension or closure revokes all of them.
- **Limits.** 120 calls a minute per token, 300 per person, 30 plans or
  credential pages an hour, and 20 active tokens.
- **Same origin.** Browser requests from another origin are refused.

## Troubleshooting {: #troubleshooting}
<!-- doc: summary="What a 400, 401, 403, 404, 405, 413, 415 or 429 from the MCP endpoint means, and why a client cannot connect or lacks tools." keys="" keywords="mcp troubleshooting 400 batch protocol version 401 unauthorized 403 forbidden 404 405 413 415 429 too many requests not connected tools missing oauth scope user" access="" -->

| Symptom | Cause | Fix |
|---|---|---|
| 400 | A JSON-RPC batch, or an unsupported protocol version | Send one message per request; update the client |
| 401 | Token mistyped, expired or revoked | Issue a new token |
| 403 | An `Origin` header from another site | Remove what adds it |
| 404 or 405 | URL not ending in `/api/mcp`, or a `GET` | Use the full URL and `POST` |
| 413 | Body over 256 KB | Send a smaller request |
| 415 | Body not `application/json` | Fix the content type |
| 429 | Per-minute call limit reached | Wait a minute |
| Too many plans this hour | 30 plans or credential pages in an hour | Wait up to an hour |
| Missing in another project (Claude Code) | Added without `--scope user` | Add it again with `--scope user` |
| Client asks for OAuth | It supports only OAuth for remote servers | Check [remote connector setup](#oauth) or use a client that sends a header |
| Planning tools missing | No `admin:plan`, or your role cannot configure | Issue a token with it, or ask an owner |
| Organization-wide reads missing | Token limited to some projects | Issue a token for all projects |
| Plan refused on approval | Configuration changed since planning | Ask the harness to plan again |
