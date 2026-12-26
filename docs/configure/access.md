# Access

Who may sign in, what each person may see and change, and the credentials
that reach the gateway. ixway serves one organization per installation. Every check here uses current, stored authority: a role, grant or
sign-in time sent by a browser or client grants nothing.

## Accounts and roles {: #accounts-and-roles}
<!-- doc: summary="An account's access is capabilities, data scope and disclosure; roles carry capabilities and disclosure is granted separately." keys="" keywords="role owner operator finance leader security admin analyst member project administrator disclosure people content export unit scope invitation" access="access_manage" -->

Access › Permissions lists every role and capability, from the most widely available to the most restricted. A check mark with an asterisk requires an explicit disclosure grant. The account menu shows your current account role.

Access has three parts:

- **Capabilities:** what a person may do. They come from the stored role.
- **Data scope:** whose data they read: self, project, unit or organization.
- **Disclosure:** how much they see: aggregates, people by name, or captured
  content.

| Role (code name) | Reads | Holds |
|---|---|---|
| Owner (`owner`) | Every project | Every capability |
| Operator (`operator`) | Every project | Gateway administration, maintenance, the secrets vault, sign-in policy. Not access management or Data & Privacy |
| Finance (`finance`) | Organization aggregates | Pricing configuration. Never captured content, whatever is granted |
| Leader (`leader`) | Organization aggregates | No configuration |
| Security admin (`security_admin`) | Organization aggregates | Access management, Data & Privacy, the vault, sign-in policy, the access audit |
| Project administrator (`project_admin`) | Granted projects | Project configuration, key issuance and delegation there |
| Analyst (`analyst`) | Granted projects | Aggregate reporting |
| Member (`member`) | Own activity | Own inference keys |

Disclosure is four grants, never implied by a role: **Identify people in
reports** (`people_read`), **Read captured request content**
(`content_read`), **Export usage and spend reports** (`export_aggregate`) and
**Export captured request content** (`export_content`). Organization-wide
roles hold the bits on the account. Project roles hold them on each project
grant, so a person can see names in one project and not another. **Own
content** (`self_content`) lets a member read their own personal-key content
and no one else's.

The bill of materials export is a usage report under `export_aggregate`. It
lists system-prompt fingerprints only for an account that also reads captured
content organization-wide and holds `export_content`; otherwise it counts them.

Repository names are work context and need `content_read`. A reader who holds
`people_read` without it (the Platform operator preset) can open the gateway
and people pages but is not offered the repository filter, list or grouping
there, and a URL that names a repository is ignored.

An analyst, finance or leader account can be **unit-scoped**. It
reads one unit of the [organization tree](organization.md) and its
descendants, as the tree stands at read time. A unit grant scopes reads only:
it never confers a Configure capability and never changes routing. The
minimum group size applies inside the unit (see
[person-level visibility](data-and-privacy.md)). Spend that resolves to no one
is shown only to organization-wide readers.

A leader also opens the request, session and output pages in their scope:
every one for an organization-wide leader, and for a unit-scoped leader those
whose every request is attributed to someone in their units, while
**Show individual people** is on and the minimum group size is 1. The page
shows captured content only with `content_read` and `people_read` on each
project it touches; a unit-scoped leader needs a project grant for that.
Analysts and finance open these pages only for their own keys.

Delegation never widens access:

- A project administrator cannot grant a global role, a disclosure they lack,
  or an expiry past their own grant.
- A security admin cannot assign owner, operator or security admin (an
  operator holds gateway and maintenance powers a security admin does not),
  change their own account, or pass on a bit they do not hold.
- Nobody can deactivate their own account, and the last active owner cannot
  be removed.

Admission is by invitation only. Accounts are pending, active, suspended or
closed.

Settings › Access › Accounts is one list of accounts. Each row shows
the account's role, its projects ("All projects" for an organization-wide
role) and the person it is linked to (see
[principals](organization.md#principals)). Open an account to change its role
and disclosures, add it to a project or change its project access; its ⋯ menu
also adds it to a project, shows its offboarding impact and suspends it.
**Invite** creates a private link for one email address. Choose email delivery when creating the invitation, or copy the private
link after creating it. Provider acceptance
does not confirm inbox delivery. Replacing a link withdraws the old one.
The recipient signs in or verifies their email before reviewing the project or
organization, role, disclosures and expiry. They can accept or decline. Expired
invitations appear separately from pending invitations.

:::standalone
The first owner is installed once from the deployment shell
(`mix ixway.accounts.bootstrap`, or `Ixway.Release.bootstrap_owner/1` in a
release), and the bootstrap then closes for good. If a local member loses an authenticator,
a trusted operator can reset that factor from the shell with a recorded reason.
The account keeps its current role and grants. The deployment guide has the
commands.
:::

### Role presets and Settings {: #role-presets}

The Access editor offers presets. A preset resolves to a
stored role, account bits, a unit-scope flag and the shape of a project grant.
It is never stored: the editor reads it back from what the account holds, and
an owner may adjust the resolved bits.

| Preset | Role | Starts with | Settings areas |
|---|---|---|---|
| Member | member | Member grant | None |
| Builder | member | Member grant, own content | None |
| Project lead | project_admin | Grant with people | Access, own projects only |
| Analyst | analyst | Grant with export aggregate | None |
| Finance | finance | Export aggregate | Pricing |
| Leader | leader | People, export aggregate | None |
| Platform operator | operator | People | Providers & Models, Routing, Pricing, Optimization, Organization, Intelligence, Instance |
| Security admin | security_admin | No bits | Access with the audit log, Data & Privacy |
| Owner | owner | No bits | All |

No preset grants captured content, not even Owner. Content is always a
deliberate extra grant.

Each settings area opens on its own capability:
`configure_gateway` (Providers & Models, Routing, Optimization),
`configure_pricing`, `configure_organization`, `configure_privacy` (Data &
privacy), `configure_intelligence` and `operate_instance` (Instance). Only an
organization-wide account holds one. Access opens on access management, keys,
the vault or sign-in policy, each tab on its own
capability. Setup opens for anyone who can open a settings area.

A setting saves under its own capability, usually its area's. The consents
shown under Intelligence need `configure_privacy`, so an operator can open
Intelligence but cannot change them (see [Intelligence](intelligence.md)).

Configure changes require the sign-in method and factors for the action. A signed-in reader who still needs a factor can inspect the area. When the [dashboard session](#reauthentication) expires, the login page opens.

A security admin reaches the vault under Access › Secrets, which needs only
`secret_manage`, and authenticator requirements under Access › Security,
which needs `configure_signin`.

## Projects {: #projects}
<!-- doc: summary="A project is the boundary keys and grants live in, and an envelope organization admins set: models, pick or build, rate and content ceilings, key ceilings." keys="" keywords="project envelope workspace disabled credential policy allowed routing profiles content tier default project pick build allocation models rate ceiling" access="project_configure" -->

A project is the boundary that keys, grants and telemetry live inside. Every
installation has a default project (slug `default`), which holds everyone's
day-to-day agent use. Further projects separate agentic and application work.
Units describe people and are not projects (see
[organization](organization.md)).

Settings › Access › Projects is the project editor. An organization admin
(owner or operator) sees every project, disabled ones included, and creates
them with **New project**, which creates the project at once from a name and
an address (its slug). A project admin sees only the projects they
administer. Every change to a project stages into the review bar and saves in
one review. A project's **Members** lists the accounts granted it; adding,
changing or removing one saves at once, as it does on Accounts.

The stock **Default** project has no ceiling on key lifetime, request rate, token rate or spend.
Project admins can build routing profiles. Set any ceiling here to limit future and existing
keys. An upgrade preserves an edited Default project.

Other projects start with the following per-key ceilings:

- lifetime, defaulting to 30 days;
- requests per minute, defaulting to 60 (the envelope's rate ceiling);
- tokens per minute, defaulting to 100,000;
- an optional budget and window. No budget means no per-key dollar ceiling.
- allowed routing profiles. These limit which profiles its keys may name;
  **All** also lets a key name a model directly, among the envelope's
  models.

A key's values must fit them, and existing keys are clamped to the current
ceilings when the gateway loads them. A project admin may tighten a ceiling
through the admin API; on the tab, the ceilings are set by organization
admins and a project admin tightens each key instead.

A project also has a content tier and retention for execution telemetry
(`persistent`, `time_boxed`, `ephemeral` or `metadata_only`, defaulting to
`metadata_only`). Gateway body capture is separate (see
[capture](data-and-privacy.md)).

Projects that use one provider credential share that account's stored
responses, files and other objects. Ixway stops one project from continuing
another's stored OpenAI response, within the limits that the API guide lists
under "Projects that share a credential". To separate them at the provider,
give each project a credential from a separate OpenAI project.

A disabled project's keys stop authenticating, and its rows leave every
scoped read (Explore, Ask, Workspace). Its history stays in
deployment-wide totals, which only organization-wide readers see.

### The project envelope {: #project-envelope}

A project is a delegated envelope.

- **Organization admins set the envelope:** the models the project may use
  (any model, or a list), which bounds its built profiles and the models its
  keys name directly; whether its admins only **pick**
  organization routing profiles or may also **build** their own (pick is the
  default for a new project); the request-rate ceiling each key is held to;
  and the most content it may keep. A project admin cannot change any of it,
  narrowing included.
- **Project admins work inside it.** They set the project's default routing
  profile (the project level of [routing policy](routing-policy.md#descent)),
  build profiles when the envelope allows it, and tighten each key's requests
  and tokens per minute, never past the envelope. They reach only their own
  projects, and nothing they can do touches organization or instance
  settings.
- The default routing profile must be one the project's keys may use: an
  organization profile on the allowed list, or one of the project's own built
  profiles. Another project's built profile is refused.

Allocation, money per period divided across keys and people, waits on
hierarchical budgets, a separate program. Until it ships the tab shows no
allocation controls, and each key keeps its own budget ceiling.

### Observe only {: #observe-only}

**Observe only** is an envelope switch, off by default, for a first look at
a project's traffic before ixway changes any of it. With it on,
every key in the project, whatever its custody, sends requests upstream as
the client wrote them. ixway still records, prices and attributes them.

- **No routing default applies.** The key's, its person's, its unit's and
  the project's default routing profiles are skipped, including an
  organization default marked to override the keys beneath it, and so is
  explicit-model mapping. The model the client names is the model used.
- **Nothing is rewritten.** No compression (request shaping), so no lossy
  fold and no retrieval; no prompt-cache markers, OpenAI cache keys or
  explicit cache writes; no response-cache lookup or store.
- **A routing profile the client names itself is still used**, with its
  targets, declared order, session pin and fallbacks. Its routing strategy
  and replica placement run in shadow: computed and recorded, never
  enforced.
- **Unchanged:** authentication, budgets, rate and token limits, admission
  and usage limits, the envelope's model list, failover and retry when an
  upstream fails, dialect translation when the provider needs it, and the
  removal of ixway's own reasoning markers.

Only an organization admin sets it, because it displaces the organization's
enforced defaults. The project list shows **observe only** beside such a
project, Setup counts them, and a request's routing decision lists
"observe only" among its constraints. The switch reaches the gateway within
a moment of saving; a session that spans the change can carry both
treatments.

### Privacy mode {: #privacy-mode}

**Privacy mode** is an envelope switch, off by default. With it on, every key
in the project stores no request bodies and none of its traffic is labeled.
A single key can also be put in privacy mode when it is issued or edited.
Spend, tokens and conversation structure are still recorded. What it costs
is on the [data and privacy](data-and-privacy.md) page (ADR-0280).

### Built profiles {: #built-profiles}

Under build, a project admin builds routing profiles from the envelope's
models: a name, a quality class, the models in order and optional fallback
models. It has no routing strategy and sends declared order; a strategy,
and any judge it calls on the organization's credentials, is an
organization admin's to set on an organization profile. So are a
profile's other settings: a built profile keeps the defaults, so the class
of the model a client names stays a floor (never **Hint only**; see
[the requested tier](routing-profiles.md#requested-tier)), and its mode,
session pin, price limit and placement are the defaults too. A built
profile is named under the project's slug (`support-agent/fast`);
organization profiles keep the `ixway/` prefix. Its name may not be taken by an organization
profile, an alias or a model a provider serves.

A built profile is the building project's alone. Its keys may name it, use it
as a default and see it in their model list; to a key in any other project its
name is no profile at all and passes through as a model name.

It is checked against the envelope when saved, and again whenever the
envelope narrows. When the envelope drops a model a profile uses, the profile
shows as **invalid** with the reason and stops routing to that model at once;
it keeps routing to the models still allowed. With none left, with build
withdrawn, or on a disabled project, it routes to nothing until it is fixed.
`mix ixway.audit` notes every built profile the envelope has narrowed.

## Security audit {: #security-audit}
<!-- doc: summary="Owners and security administrators inspect attributable security history separately from optional platform usage measurements." keys="" keywords="audit authentication login logout denial transaction correlation filter search actor export retention history" access="access_manage" -->

Open **Settings → Access → Audit Log** as an owner or security administrator.
Each row names who acted, what they did (with the raw action code beneath),
the target and the result. Search matches actions, emails and key, project or
unit names. Filter by action, actor, result, target type and time (the last
24 hours, 7 days, 30 days, or a UTC date range). **Actor’s current role** filters human activity by the account role held now. Target and correlation IDs
are under **More filters**. Filters apply as they change, show as removable
chips and are kept in the address, so a filtered view is a link.

Click a row for its details: every identifier, the recorded reason and
metadata, and the linked setting or credential history, with a setting's
value before and after from that history. A row's ⋯ menu shows the same
actor's activity, the activity on its target, or its whole correlation. The
audit itself does not copy setting values or credential bytes.

New checked commands record authorization and a transaction receipt together
with their mutation. The receipt appears only if the transaction commits; it
does not establish that an arbitrary callback achieved its business goal.
Specific contexts record their own outcomes. Failed or refused attempts survive
rollback. Authentication records use reason categories without submitted email,
password, token or remote address. Older records retain their original meaning.

**Export JSON** additionally requires the separate aggregate-export disclosure.
It exports the current filters in pages of at most 200 rows. The returned `next`
cursor requests the next page; each request checks current authority again.
Exports are themselves audited. There is no public sharing link.

Security history is kept indefinitely by default. Its optional age limit is
independent of [platform usage retention](data-and-privacy.md#platform-usage);
the permanent first-owner bootstrap marker is retained even with an age limit.
This is a database journal, not an independently signed or immutable archive.

## Keys {: #keys}
<!-- doc: summary="Inference keys reach the gateway and platform keys reach the admin APIs; neither authenticates the other, and a key's owner is fixed at issue." keys="" keywords="key inference platform ixk ixa custody person app responsible person rotate revoke expiry never expire budget window rpm tpm default routing profile client access" access="credential_issue" -->

Two key families exist, and neither authenticates the other:

| Family | Prefix | Authenticates | Never authenticates |
|---|---|---|---|
| Inference | `ixk_` | Model requests, gateway client endpoints | The admin APIs |
| Platform | `ixa_` | Scoped administration and query APIs | Model requests, `/v1/ixway/*` |

A token is shown once, at creation or rotation. Only its hash is stored.

### Inference keys {: #inference-keys}

An inference key belongs to one project and one owner:

- **A person** with inference access in the project. Members issue keys for
  themselves. Project administrators, operators and owners may issue for
  anyone eligible in their scope.
- **An app** registered in the same project, with a responsible person who
  holds inference access. Registering an app needs project configuration.

Owner and project are fixed at issue. To move a key, issue a replacement and
revoke the old one, so history stays with the identity that made it. Rotation
keeps ownership, expiry and limits. Revocation cannot be undone; the history
remains.

Owners, operators and project administrators may choose never to expire a
key. Members keep the project's lifetime. A key with no expiry still stops
when its owner's account or grant is withdrawn.

Keys are issued under Personal › Keys & connections. Owners, operators and project
administrators also mint keys and see the inventory under Access ›
Credentials: each sees the keys of the projects they administer, and their
own. Opening it needs key issuance (`credential_issue`) and project
configuration in at least one project; every mint, revocation and routing
change is checked again when it is made.

The inventory's **Routing profile** column names the profile a plain model
name goes to: the key's own, or the inherited one and where it comes from,
and "limited to N profiles" when the key's access is narrowed. Clicking a key
opens its editor: routing access, budget, rate limits and capture, its key ID,
and **Effective Settings**, which shows what the gateway enforces rather
than what was typed. Its requests, its principal on Workforce and revocation
are in the row's ⋯ menu.

- **Default profile**, and where it came from: set on the key, its
  principal's default, or a unit's (marked enforced when that level overrides
  the key's own). This is the answer the request path reads; see
  [routing policy](routing-policy.md).
- **Rate limits** after the project ceiling clamps them. A key issued before
  its project narrowed shows the ceiling and the value it was clamped from.
- **Capture**: whether its bodies are stored, or why not (the instance switch
  is off, or the key opts out).

### Platform keys {: #platform-keys}

An owner or operator issues a platform key and becomes its custodian. The key
can never do more than its custodian may do now: withdrawing the custodian's
role or grant withdraws it from the key, with no browser session involved.
Each key names explicit capabilities, either selected projects or
deployment-wide access, and an expiry of at most 365 days unless never-expire
is chosen. Deployment-wide access includes future projects and is needed for
instance settings and maintenance. The API keys guide lists the capabilities.

:::standalone
The deployment bearer (`IXWAY_ADMIN_TOKEN`) is recovery authority, not an
integration credential. Prefer a scoped platform key with a custodian.
:::

### Per-key defaults and limits {: #key-limits}

An inference key can carry:

- **A budget (USD) and window.** The window is `daily`, `weekly` or `monthly`
  on the UTC calendar, with ISO weeks. A request is refused when recorded
  spend plus its preflight estimate exceeds the limit. The estimate uses body
  bytes divided by four and the supplied output cap at available rates. Missing
  prices contribute no estimate; an omitted output cap contributes no output
  estimate. Concurrent work, estimation error and delayed peer spend can
  overshoot. This is a soft limit, not a hard dollar reservation.
- **RPM and TPM.** Blank inherits the project's policy, which caps any value.
  Both reset each UTC minute. TPM counts provider-reported uncached input,
  cache writes and output; cache reads are excluded. Once settled usage reaches
  the limit, new requests wait for the next minute. Request size and output
  caps are not TPM reservations: a large cached context can proceed while
  the minute has room. A single request, concurrent work or delayed settlement
  can overshoot. Missing usage contributes no measured tokens. This soft
  gateway limit is separate from each provider's own limits.
- **A default routing profile.** Requests that name a plain model route
  through it. An enforced organization, unit or person default overrides it
  (see [enforced defaults](routing-policy.md#locked-defaults)).
- **Client access:** only selected routing profiles, or all configured models.
- **Capture permission.** A key can opt out of body capture. It cannot opt in
  past the instance switch (see [capture](data-and-privacy.md)).

Keys with a `role` (`extraction`, `classification`, `ask`, `routing`) carry
ixway's own traffic: labeling, Ask and the classifier judge. That traffic is
never classified, so a judge call cannot recurse (see
[Intelligence](intelligence.md)).

## Secrets vault {: #secrets}
<!-- doc: summary="Credentials are stored once, encrypted, and referenced by name from the topology and settings; plaintext is never shown again." keys="" keywords="secret vault credential reference encrypted provider export webhook keyring api key secret purpose" access="secret_manage" -->

The vault stores a credential once and lets everything else name it. A
backend in the topology, or a `*_secret` setting (the labeling backend, mail,
metrics and trace export), holds only the reference name, such as
`anthropic-primary`.

- A secret has a name and a purpose: `provider`, `export` or `webhook`.
- The plaintext is accepted on write and returned nowhere. The vault lists
  names, purposes and when each was last replaced.
- A secret still referenced by the topology or a setting cannot be deleted.
- The vault is Access › Secrets. Reading and writing it need
  `secret_manage`: owners, operators and security admins, so a security
  admin manages credentials without holding instance configuration. Every
  change is recorded.
- Values are encrypted with AES-256-GCM under an independent, versioned
  encryption key and held decrypted only in protected memory for the gateway.
  With no encryption key configured, writes are refused.

Credential precedence depends on its consumer. Environment mail and scrape
credentials win over saved references; extraction references replace configured
keys, and resolving export references replace boot authorization headers.
The Operability reference documents the rules per consumer. On a managed
installation a customer can write only `provider`
secrets, never under the reserved `deployment.` prefix.

:::standalone
The encryption keys are deployment configuration (`IXWAY_ENCRYPTION_KEYS`,
`IXWAY_ENCRYPTION_CURRENT_KEY`). The deployment guide covers generating and
rotating them.
:::

## Security and sign-in {: #sign-in}
<!-- doc: summary="People sign in by password, email link or OIDC; protected changes need a recent password sign-in, plus the authenticator once enrolled." keys="" keywords="security sign in login password magic link email link mfa totp authenticator oidc identity provider step up protected change" access="" -->

- **Password.** A new account follows an email link, then sets a password in
  account settings while that sign-in is recent.
- **Authenticator (TOTP).** In Account settings, scan the QR code with an authenticator
  app and enter its six-digit code to finish enrollment. On the same device, use
  **Open in an authenticator on this device**. Once enrolled, sign-in needs the code,
  and a protected change needs a recent password and a recent code.
- **Email link.** Signs in and verifies email, and needs working mail
  delivery. It is not enough for a protected change, even with a code: that
  needs a recent password sign-in.
- **OIDC.** Optional, for identities the deployment bound in advance. A
  provider claim never creates or links an account. A protected change needs
  the provider to report one of the deployment's trusted MFA methods. The
  provider's ID token can impose a shorter [browser session](#reauthentication).

:::standalone
When the operator opens organization sign-in enrollment, an existing local
account can switch under Account security. Review the verified identity before
replacing your local sign-in. The management guide covers broker configuration
and account recovery.
:::

When you choose email to sign in again from Account settings, open the link
in the browser where you requested it. A confirmed account returns to Account settings
automatically. For a protected configuration change, Ixway remembers the page and tab.
If your role requires an authenticator, verify your password or set your first one,
then finish authenticator setup. Ixway returns you to the original tab after verification.

Protected changes are configuration saves, project configuration, access
management, key issuance, vault writes, maintenance and content export.

After a password update, Ixway sends a notice to the account address. The notice contains no sign-in link.

A password, email or authenticator change also asks for the current password,
however recent the sign-in, so a session left open cannot take the account
over. An account with no password relies on its recent sign-in. An email
change is confirmed from the new address, and the previous address is told.

### Authenticator requirements {: #authority-mfa}
<!-- doc: keys="security.require_mfa_for_authority_roles security.require_mfa_for_all_roles" keywords="require mfa authenticator totp owner operator security admin authority roles password only enforce" -->

**Require an authenticator for authority roles**
(`security.require_mfa_for_authority_roles`) makes owners, operators and
security admins enroll and verify an authenticator before any protected
change. A recent password sign-in alone no longer counts for them. Until
they enroll, they can still sign in and set an authenticator up. Other roles
are unchanged.

New self-hosted installations start with optional authenticator enrollment. We recommend
adding one in Account settings, especially for owners and operators. Enable the
authority-role requirement here to enforce enrollment across those roles. Existing
installations keep their configured policy.

**Require an authenticator for all roles** (`security.require_mfa_for_all_roles`)
extends that requirement to every role. It starts off. Turning it on also
checks and locks the authority-role switch. Turning it off restores the previous
authority-role choice. People can still sign in to enroll. Accounts using an
external identity provider verify through that provider.

:::standalone
OIDC is configured by deployment variables (`IXWAY_OIDC_ISSUER` and its
siblings), listed in the management guide. In a development build only, an
owner whose policy permits password-only access may make protected changes after an email-link
sign-in; a production build cannot enable this.
:::

## Browser sessions {: #reauthentication}
<!-- doc: summary="Set how long the signed-in web app can be idle before users must sign in again." keys="security.browser_session_idle_minutes" keywords="authentication sign in login session expiry lifetime inactivity timeout" access="configure_signin" -->

### Session lifetime {: #sliding-and-fixed}

The **Browser session inactivity timeout** in **Access → Security** defaults to
1 hour. Choose 15 minutes, 30 minutes, 1 hour, 2 hours, or 4 hours. Shortening
the timeout applies to existing sessions on this policy. Longer timeouts apply
at the next sign-in. Sessions issued before the policy keep their original expiry.

Browser sessions end after 12 hours from authentication even during activity.
An SSO session also ends by the provider's ID-token expiry. After expiry, sign
in again. In optional SSO mode the identity provider can reuse an eligible
provider session when you choose its sign-in button.

### Browser activity {: #activity}

Interacting with the app restarts the inactivity timer in tabs that share the
same login. Background refreshes, connection heartbeats, and reconnects leave
the timer alone. An open page returns to sign-in when the session expires.

### Sign-in requirements {: #reauthentication-ownership}

Owners can require authenticators under **Access → Security**. Protected changes
check the verified sign-in method, factors, and when they were verified.

## Local account passkeys {: #local-passkeys}
<!-- doc: summary="Register and remove passkeys for a local account." keys="" keywords="passkey authenticator local sign-in" access="" -->

Open **Account security → Manage passkeys** after signing in with your existing
local account. Re-enter your current password if you have one. Accounts with an
authenticator also need current assurance. Name your device, choose its type
and complete its verification prompt. You can register up to 12 devices.

Choose **Sign in with a passkey** on the login page. Ixway requires user
verification at the authenticator. An account with TOTP also completes its
existing authenticator challenge. Protected changes continue to use the
instance's existing assurance policy. Keep your local recovery method available
for replacing devices. Removing a lost device also ends local passkey sessions.

Passkeys belong to the deployment's canonical HTTPS origin. Loopback
`localhost` supports local qualification. Use the configured external host and
port consistently behind a proxy. Company-managed accounts use their IdP's factors.

The installation stores the public verification key, a credential identifier,
the device name, signature counter, registration time and last use. The private
key stays with the user's authenticator. Removing a device deletes its credential.
