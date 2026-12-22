# API keys

Open **Keys & connections** (`/me/keys`) under **Personal** in the sidebar,
or from Workspace. The page has separate
**Inference keys**, **Platform keys** and **MCP tokens** tabs. Ixway OSS serves one organization;
keys can be restricted to projects inside it.

| Type | Prefix | Used for | Cannot authenticate |
|---|---|---|---|
| Inference | `ixk_` | Model requests and authenticated gateway/client metadata | `/api/admin/*` |
| Platform | `ixa_` | Scoped administration and query APIs | Model requests and `/v1/ixway/*` gateway endpoints |
| MCP | `ixm_` | A person's harness calling the control MCP at `/api/mcp` | Model requests, `/api/admin/*` and any change that needs recent authentication |

Send either key as `Authorization: Bearer <token>` to its corresponding API.
Tokens are shown once after creation or rotation; only their hashes are stored.
The inventory shows metadata, never a stored token. Keep separate credentials
for integrations with different purposes or responsible people.

## Inference ownership

Choose a project, a name, and whether the key belongs to a **Person** or **App**.

- **Person:** an active account with permission to use inference in the project.
  Members can create their own keys. Project administrators, operators and
  owners can select an eligible person in their management scope.
- **App:** an application in the same project, with an active **Responsible
  person** holding inference access. Use **Register an app** to create its stable
  name and optional namespace before it sends telemetry. App issuance requires
  project configuration permission. Account or grant withdrawal removes
  inference authority; changing client-asserted user metadata grants nothing.
  Project administrators can edit an app key's responsible person when custody
  changes, keeping its app identity and history intact.

On a fresh installation the built-in **Default** project allows all models and
routing intents, lets project admins build profiles, and sets no project ceiling on
key lifetime, requests, tokens or spend. A key can still have its own limits.
Omitting its expiry issues a dated key for 30 days. An authorized project admin
can explicitly issue a nonexpiring key. Other projects start with their usual ceilings.

Expiry, RPM, TPM, budget and capture controls are available under **Expiry,
limits and capture**. Blank limits inherit the project's credential policy;
the server rejects values exceeding it. **New key capture** starts with
capture selected by default. The operator can lock it on or off.
Turning it off still permits labeling from memory. To prevent both body
storage and labeling, use [privacy mode](configure/data-and-privacy.md#privacy-mode).
Existing routing-profile restrictions continue to apply; advanced routing
configuration remains under Gateway → Routing.

Owners, operators and project administrators can select **Never expire**. The UI
shows a warning and disables the date field. Members retain the project's finite
default and cannot remove an existing expiry. A personal key depends on its active
owner and project access. An app key can keep serving during its responsible
person’s suspension while project entitlement and key policy still permit it.
Closing that account stops its app keys from authenticating until custody is reassigned.

Person, app and project cannot be reassigned after issuance. Create an associated
replacement, update its clients, then explicitly revoke the old key. Legacy and
deployment-managed keys keep their historical ownership; they are not converted
into personal keys. This avoids relabeling shared historical activity as private
personal activity.

## Platform scope

An organization owner or operator creates a platform key. The issuer becomes
its responsible custodian automatically. The key stays bounded by that person's
current access even after creation, without needing their browser session to
remain freshly authenticated. Suspension, closure, expired project grants or
lost role/disclosure permissions withdraw the corresponding authority.

Choose a future **Expires at (UTC)** value within 365 days or select **Never
expire**, then choose the capabilities,
and either selected projects or explicit **Deployment-wide access**. The latter
includes future projects and is needed for instance settings and maintenance.
Selecting projects narrows authority; a project selector in a request cannot
widen it.

Selecting **Never expire** displays a warning to rotate the key regularly and
keep its permissions narrow. The date becomes optional only through that explicit
choice; a blank date does not silently create a permanent platform key. The default
is thirty days. Nonexpiring keys still lose authority when their custodian's access
is withdrawn. Both creation and editing support the choice, and the inventory
labels these keys **Never expires**.

| Capability | Existing API use |
|---|---|
| Query data + Read aggregates | `/api/admin/query`, `/api/admin/query/describe` within allowed projects |
| Read people / Read content | Independent disclosure permissions for queried data and broad administrative reads |
| Configure projects | Project metadata/configuration and organization mappings within authorized projects |
| Manage inference keys | Bounded inference keys, telemetry credentials and harness bundles; does not submit model requests |
| Read deployment | Global settings and safe secret-reference metadata; broader administrative reads also require people/content disclosure |
| Manage deployment | Global settings, pricing, subscriptions, managed Codex accounts and other supported administration writes |
| Manage secrets | Provider secret writes; secret-reference reads use Read deployment |
| Run maintenance | Global maintenance operations |
| Export aggregates / Export content / Manage access | Explicit authorization capabilities; they do not introduce new administration HTTP endpoints |

For a project reporting integration, start with **Query data** and **Read
aggregates**, select its projects, and add people/content permissions only if
the integration needs those disclosures. A deployment read key cannot write
secrets or submit inference. Route-specific authorization and current project
policies still apply after authentication.

The deployment bearer `IXWAY_ADMIN_TOKEN` remains trusted recovery authority.
Existing [named automation](deployment.md#named-automation) credentials remain
deployment-managed and are visible to authorized administrators. Prefer human-custodied scoped platform
keys for ordinary integrations rather than sharing the recovery bearer.

## MCP tokens

An MCP token lets a coding harness such as Claude Code call Ixway's control MCP
as you ([ADR-0281](adr/architecture-decisions.md#adr-0281)).
[Set up from your coding harness](configure/coding-harness-mcp.md) is the
step-by-step guide: connecting Claude Code, Codex or Cursor, planning and
approving changes, and troubleshooting.
Anyone who can sign in can issue one for themselves on the **MCP tokens** tab;
issuing needs recent authentication, like any other credential. Choose:

- **Scopes**, at least one: `self:read` (your own sessions, usage and spend),
  `findings` (efficiency findings you can see), `admin:read` (read-only
  setup status and redacted settings) and `admin:plan` (plan changes that
  you approve in Ixway). `admin:read` is offered only while you can open a
  Settings area or read instance settings. `admin:plan` is offered only
  while your role could make some change a plan carries: a Settings area
  other than Data & Privacy and Sign-in, operator management, or issuing
  keys or configuring a project in at least one project.
- **Projects**: every project you can read, including ones you gain later, or
  a subset of the projects you can read now.
- **Expiry**: 7, 30 (the default), 60 or 90 days. MCP tokens always expire.

The token and its client configuration are shown once. The token never
carries more than your current access: every call is checked against your
role, grants and consent at that moment, then narrowed by the token's scopes
and projects. A token alone cannot satisfy recent authentication, so it cannot
change settings.

With `admin:plan` a harness saves a plan (`plan_changes`) and gives you its
link. Nothing changes until you open the plan on the **MCP Changes** page,
review the table and approve the plan, signed in; `apply_plan` only returns
that link. A step may name a provider, profile or project that an earlier step
of the same plan creates; the table describes it as the plan will leave it, and
approval applies every step in order or none. When a plan needs a provider key, the harness asks for a
single-use page (`request_credential_entry`) where you paste the key into
Ixway; the harness learns only the secret's name, never its value. Never
paste a key into the chat. Data & Privacy and Sign-in are never planned. Revoke a token from the inventory at any time, without signing
in again. Changing your password or authenticator, owner or authenticator
recovery, and suspension or closure of your account revoke all of your MCP
tokens. **Last used** is recorded at most once a minute.

The control MCP speaks Streamable HTTP at `/api/mcp`, built on the
[Phantom](https://hex.pm/packages/phantom_mcp) library. It serves MCP
`2026-07-28` and the `initialize`-era revisions harnesses still use
(`2025-06-18` and `2025-11-25`). It accepts only `POST`, one JSON-RPC message
per request, and answers a request as a `text/event-stream` carrying the
response, so the harness must accept event streams, as MCP clients do. It
keeps nothing between requests: there is no event stream to open with `GET`
and no session to end with `DELETE`. Requests from a browser page on another
origin are refused, and each token and each person has a per-minute call
budget.

## Manage and recover

The inference and platform tabs provide search, status filters, pagination, editing, rotation and
revocation. Review the key name, credential ID, family, project scope and
assignment at confirmation. **Rotate** immediately invalidates the current token and shows its
replacement once. Rotation preserves inference ownership, expiry and limits;
expired, orphaned or policy-incompatible inference keys need a replacement.
**Revoke** cannot be undone; the identity and its history remain available.

For an uninterrupted change, create a separate replacement with the required
ownership, scope and limits. Update each client holding the old token and
verify it with the replacement before revoking the old key. The inventory
identifies the credential and its assignment. Keep a separate inventory of
where you deployed its token.

In **Settings → Access → Accounts**, open **Offboarding impact** on the
departing person. The panel counts eligible browser sessions and unexpired
grants, shows personal and platform credentials that depend on the person,
and identifies subscriptions that pause. Only the current custodian affects
an app key’s custody. Having originally issued it is historical attribution.
If you administer keys in its project, **Reassign responsible person** opens
that specific app key’s editor. Choose another eligible person and save
before closing the departing account. Reassignment preserves the app,
project, token and credential history.

You can later replace **Never expire** with a future date, including on an older
inference key. Its dated lifetime starts at that edit; the key's creation date and
history stay intact. Later edits and rotation do not restart that lifetime.

Edits require the current revision. If another administrator changes a key,
refresh before retrying. Platform scope edits also invalidate retained service
authority; delayed work cannot adopt a new revision automatically. Previously
queued service operations without an initiating revision fail closed and should
be resubmitted if still needed.

You can review keys after recent authentication expires. Use **Sign in again**
to unlock sensitive actions. Production privileged actions still require the
existing password and authenticator assurance; the compiled development-owner
exception remains unchanged. A one-time token is cleared when write assurance
expires or access is withdrawn.

## Deployment

Apply all pending migrations through the release's normal upgrade procedure
before running the new code; individual historical migration lists are not a
complete upgrade plan. Existing credentials retain their meaning and prefixes.
New application relationships
are constrained to the same project; both key families retain immutable custody.
These authorization migrations use forward repair or a premigration backup for
recovery, rather than a permission downgrade. See [deployment](deployment.md)
and [ADR-0157](adr/architecture-decisions.md#adr-0157).
[ADR-0158](adr/architecture-decisions.md#adr-0158) records
optional expiry. Deploy the new code and nullable platform schema together before
creating nonexpiring keys; the prior platform implementation assumes an expiry.
