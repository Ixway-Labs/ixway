# Get a key

Every client authenticates to ixway with a key. The key decides whose
traffic it is, which project it counts against and which limits apply. Its
token is shown once, at creation or rotation; ixway stores only a hash.

## Key types {: #key-types}

ixway issues four kinds of credential. None can stand in for another.

| Prefix | Name | Opens | Cannot open |
|---|---|---|---|
| `ixk_` | Inference key | Model requests (`/v1/messages`, `/v1/chat/completions`, `/v1/responses`, `/v1/models` and the other gateway endpoints) | The admin APIs and the control MCP |
| `ixt_` | Telemetry credential | Execution telemetry: OTLP `/v1/traces` and `/v1/logs`, and `/api/telemetry/*` | Model requests and administration |
| `ixa_` | Platform key | Scoped administration and query APIs under `/api/admin/*` | Model requests and `/v1/ixway/*` |
| `ixm_` | MCP token | The control MCP at `/api/mcp`, acting as you | Model requests and `/api/admin/*` |

The gateway accepts an inference key in `x-ixway-key`, `x-api-key` or
`Authorization: Bearer`. A telemetry credential goes in
`x-ixway-telemetry-key` or as a Bearer token. Platform keys and MCP tokens
are Bearer tokens.

This page is about inference keys. Telemetry credentials come with
[Connect a harness](connect-your-tools.md#connect-a-harness) or from
**Organization › Applications** (`/applications`). MCP tokens are in
[set up from your coding harness](coding-harness-mcp.md), platform keys in
[API keys](api-keys.md).

## Choose how to create a key {: #ways}

| Way | Who can use it | You get | Use it for |
|---|---|---|---|
| **Connect a harness** (`/me/keys/connect`) | Owners and operators who can see people and captured content | An `ixk_` key, an `ixt_` credential and paste-ready configuration | Setting up your own Claude Code, Codex or SDK |
| **Keys & connections** (`/me/keys`) | Anyone who may issue keys in a project, members included | An `ixk_` token | Your own key or an app's, in any project, with optional limits |
| **Settings › Access › Credentials** | Owners, operators and project administrators | An `ixk_` key plus configuration | A default-project key with a routing profile or privacy mode |
| `mix ixway.gen.key` | Anyone with a shell in a source checkout | An `ixk_` token, printed once | Scripts and CI on a development checkout |

Connect a harness is covered in
[Connect your tools](connect-your-tools.md#connect-a-harness).

### Keys & connections {: #keys-and-connections}

1. Open **Personal › Keys & connections** (`/me/keys`). Stay on **Inference
   keys**.
2. Under **Create an inference key**, enter a **Key name** and choose the
   **Project**.
3. Leave **Assigned to** on **Person**, and choose the **Person**. Members
   can only choose themselves.
4. Optional: open **Expiry, limits and capture** to set an expiry or limits.
5. Choose **Create inference key**. If **Sign in again** appears, do that
   first.
6. Copy the token from **Your API key is ready**. It is shown once.
7. **Check:** the key is listed under **Inference keys** with the status
   **Active**.

You get the token only. To point a client at ixway, follow the
[per-client setup](connect-your-tools.md#clients).

### Settings › Access › Credentials {: #credentials}

1. Open **Settings › Access** and the **Credentials** tab.
2. Under **Inference Keys**, choose **Add key**.
3. In **Add an Inference Key**, enter a **Name**.
4. Optional: set **Budget (USD)** and **Budget window**, **RPM**, **TPM**,
   **Default routing profile** and **Client access**.
5. Leave **Retain raw capture** ticked, or tick **Privacy mode**.
6. Choose **Create key** and copy the key. It is shown once.
7. The receipt shows the base URL and a configuration per harness API.
   **Harness signs in with its own login** switches to the own-login
   recipe.
8. **Check:** the key appears under **Inference Keys**, and its **Capture**
   column reads **on**.

Keys made here always belong to the default project, and blank limits
inherit its defaults. For a key in another project, use
[Keys & connections](#keys-and-connections).

### From a source checkout {: #cli}

```sh
mix ixway.gen.key --name ci-bot
```

Replace `ci-bot` with a unique key name. Add `--budget-usd` with
`--budget-window`, `--rpm-limit`, `--tpm-limit` or `--privacy-mode` as
needed; `mix help ixway.gen.key` lists every option. The task needs a
development checkout. In a container install, use the browser or
`POST /api/admin/keys` with a platform key (see [API](api.md)).

## Capture is on by default {: #capture}

A new inference key stores request and response bodies, however it is
created. Bodies are stored when both the instance setting **Store request
and response bodies** (on by default) and the key's capture flag are on.

To opt one key out:

- untick **Capture request content** (Keys & connections) or **Retain raw
  capture** (Credentials) to stop storing its bodies;
- tick **Privacy mode** (Credentials) or pass `--privacy-mode` for the full
  opt-out: no bodies, no labels. Spend, tokens and conversation structure
  are still recorded.

A whole project can also be in privacy mode. An administrator can lock the
choice for new keys with **New key capture** on **Settings › Data &
Privacy**; a locked box says why. See [capture](data-and-privacy.md#capture)
and [privacy mode](data-and-privacy.md#privacy-mode).

## Expiry and limits {: #limits}

- **Expiry.** A blank expiry becomes the project's key lifetime, or 30
  days where the project sets none, as the default project does. Owners,
  operators and project administrators may choose **Never expire**.
- **Budget.** A daily, weekly or monthly limit in USD, on the UTC calendar.
  It is checked against recorded spend, so it is a soft limit.
- **RPM and TPM.** Requests and tokens per UTC minute. Blank inherits the
  project's policy, and the project's ceiling caps any value.

Rotate or revoke a key from its list. Rotation shows a new token once and
keeps the key's owner, expiry and limits. Revocation cannot be undone. See
[keys](access.md#keys) and [per-key limits](access.md#key-limits).

> #### Treat a key like a password {: .warning}
>
> Anyone holding an `ixk_` token can spend against your providers. Keep it
> out of repositories and shared chats. If one leaks, revoke it and issue a
> replacement.
