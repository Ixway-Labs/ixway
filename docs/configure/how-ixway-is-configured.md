# How ixway is configured

ixway reads its configuration from three layers, keeps the gateway's shape in
one document, and saves every change through an audited write. This page
explains those parts and how they relate. [A request's path](a-requests-path.md)
follows one request through them, and the [glossary](glossary.md) maps each
interface label to the name it has in code.

These pages explain behaviour and defaults. They never state this
installation's current values: Configure shows those.

## Three layers {: #layers}
<!-- doc: summary="Every setting resolves environment first, then the settings store, then its default, which may come from the config files." keys="" keywords="precedence layers environment variable settings store default config files bootstrap source" access="" -->

Each declared setting resolves through three layers. The first layer that
holds a value wins.

1. **The environment.** Most settings have an `IXWAY_*` variable. When it is
   set and readable, it wins.
2. **The settings store.** A value saved in Settings or through the admin
   API. It lives in Postgres, survives restarts and reaches every node.
3. **The default.** Either a fixed default or the value in `config/*.exs`,
   the config files compiled into the release.

Configure and `GET /api/admin/settings` report which layer supplied each value.
On a setting row that shows as "Saved override", "Managed by environment" or
"Inherited configuration".

Only declared settings are accepted. An unknown key is an error, not a new
setting. Two kinds of configuration stay outside the store on purpose:

- **Bootstrap substrate:** database connection, listen socket, Erlang
  distribution and cookie, release material, and the encryption root. These
  are needed before the store can be read.
- **Compiled extension modules and accepted optimization artifacts.** Their
  build and evidence gates stay authoritative.

### Managed by environment {: #managed-by-environment}

A setting whose variable is set is **managed by environment**. Its row is
disabled and names the variable. A write through Configure or the admin API is
refused with `environment_locked`, so nothing saves a value the runtime would
ignore. Resetting a setting removes only the stored layer. To hand a setting
back to Settings, unset the variable and restart the process that reads it.

A variable set to something the setting cannot read does not win and does not
fail requests. The layer below it applies, and the row names the variable, the
value it held and why it was rejected. The setting stays locked until the
variable is corrected or unset.

Some settings have no variable, among them the topology document, route
prices, price feeds and the credential references (`*_secret`). Those resolve
from the store, then the default.

### The admin API {: #admin-api}

`/api/admin/settings` serves the same registry as Settings. `GET` lists every
setting with its winning layer, type, options, variable, apply timing and
group and current edit `revision`. `PUT /api/admin/settings/:key` takes
`{"value": ..., "revision": N}`, and `DELETE` takes `{"revision": N}` to
remove the stored layer. Missing or stale revisions return 409; read the current
revision before retrying, including after a reset. A write is checked against
the setting's type, the environment lock and, on a managed install, the host's
ownership. An editor
signed in to Settings also needs the area's action. Saved changes are recorded
the same way whichever surface made them.

:::standalone
On a self-run install the API also accepts the `IXWAY_ADMIN_TOKEN` bearer,
which a managed install disables. The operability guide
lists the routes.
:::

## The topology document {: #topology}
<!-- doc: summary="One validated document holds backends, model names, routing profiles, Model specs and the savings baseline; config files only bootstrap it." keys="" keywords="topology gateway.topology backends aliases intents routing profiles baseline holdout import export bootstrap discard revision" access="configure_gateway" -->

The gateway's shape is one document, the **topology** (the `gateway.topology`
setting). It holds:

- **backends:** each provider connection, with its models, transport and
  credential references;
- **model aliases:** client-facing names that resolve to models in order;
- **routing profiles** (`intents`): the names clients send, each with its
  models in order, strategy, mode, pin and minimum quality;
- **intent mappings:** rules that send a model name to a routing profile for
  keys that consent to them;
- **declared capabilities:** each model's quality class and capabilities, part
  of what the interface calls Model specs;
- **catalog defaults:** the profile or model `/v1/models` recommends for each
  client dialect;
- **holdout and policies:** a fraction of sessions routed under another policy,
  to measure what routing changed;
- **baseline:** the model the savings figures compare against.

Several things that affect routing live elsewhere. Default routing profiles for
keys, people and units are stored on those objects, not in the document. Judge
connections, route prices and declared performance are their own settings.
See [routing policy](routing-policy.md), [judges and
experiments](judges-and-experiments.md) and [pricing](pricing.md).

### Validated as a whole {: #topology-validation}

Every save validates the whole document before the gateway serves from it.
A partial edit, such as a profile naming a backend that no longer exists, never
reaches traffic. A refusal names the field at fault. An accepted save is
reloaded into the gateway's in-memory registry on every node at once, with no
restart. Clients that cache their model list must re-read it to see new names.

Credentials appear in the document as references, never values: a vault secret
name, or an environment reference on a self-run install. See
[access](access.md) for the vault.

### Where it is edited {: #topology-editing}

Providers & Models and Routing edit parts of the document. Instance holds the
whole document as JSON, with its History. Use the complete document for import
and export; API writes validate the same topology.
API writes send the document's current `revision` with the value. A stale
revision is refused with `stale_revision`, so two editors cannot overwrite each
other unseen.

:::standalone
`config :ixway, Ixway.Gateway` in the config files is a **bootstrap**. It is
read only while nothing is saved. The first save copies it into the store, and
from then on edits to the files are not read, even after a restart. "Discard
saved topology and use config files" on Instance returns to the files. It drops
every saved backend, model declaration, routing profile and baseline; stored
credentials are kept, and the discarded document stays in History. A release
with no saved topology and no bootstrap serves nothing until a backend is
added. The deployment guide covers the bootstrap file.
:::

## Setting scope {: #scope-badges}
<!-- doc: summary="A setting can apply to an installation, organization, project, unit or key." keys="" keywords="scope badge instance organization project unit team key applies to" access="" -->

The scope determines which requests or people a setting affects.

| Scope | Applies to |
|---|---|
| Instance | The whole installation, on every node. Most settings. |
| Organization | Policy the organization lives under: sign-in and re-authentication, and person-level visibility. |
| Project | Values set on one project, such as its envelope of models, rate ceiling and content ceiling. |
| Unit | Values set on one unit of the organization tree, such as its default routing profile. |
| Key | Values set on one client key: its limits, budget, default profile, allowed profiles and capture opt-out. |

A standalone install serves one organization, so Instance and Organization
cover the same people. Individual projects and keys have their own limits.

Narrower levels can only narrow what a wider level allows. A project admin
works inside the envelope organization admins set, and a key's
default routing profile yields to an enforced default above it. See
[access](access.md) and [routing policy](routing-policy.md).

## Live or after restart {: #live-or-restart}
<!-- doc: summary="Most settings apply to the next request on every node; a few pool and model-serving settings apply after restart." keys="" keywords="live immediate restart applies after restart apply timing cluster nodes propagation" access="" -->

A saved setting applies to the next request or job on every node. The writing
node reloads its cache after the change commits, and the others are told over
the cluster. A periodic sweep catches a node that missed the message.

A few settings are read once, when the process that uses them starts. Their
rows carry the tag **applies after restart**:

- local intelligence: the embedder, model repository and revision, cache
  directory, offline and serve switches, fingerprint size, epsilon, projection
  seed, sequence length, batch size, batch timeout and weights file;
- the observation pipeline's processor concurrency, batch size and batch
  timeout;
- execution telemetry's processor concurrency and batch size;
- upstream connection pool size and pool count;
- the query statement timeout, which is a database pool parameter.

The tag describes when a value takes effect. It does not mean a restart is
pending. A saved value waits in the store until the next start.

Some live settings apply at a boundary later than the next request. Compression
and prompt caching decide a session's arm at its first request, retention
applies at the next daily sweep, and a price applies to requests that settle
after it. [What a change affects](a-requests-path.md#what-a-change-affects)
lists each one.

## Saving, history and restore {: #saving}
<!-- doc: summary="Changes are staged, reviewed as before and after, saved in one audited write, and listed in History, where Restore re-applies an earlier value." keys="" keywords="save review draft discard history restore audit change log revision conflict re-authentication sign in again" access="" -->

Generic setting rows and editors using the review bar stage a draft. The review bar counts the staged changes, and Review
lists each one as before → after with its scope. A change with a wide or
destructive consequence names it in the dialog: shortening retention, turning
on raw capture, enforcing a routing profile, or a gateway-wide override.
These controls do not save on their own, toggles included. Provider/model
editors, credential lifecycle actions and operations have their own save or
confirmation controls; inline model-spec edits save automatically. Follow the
specific editor's state rather than assuming every action enters the review bar.


Every saved setting change appends a row to its change history with who made
it, from which surface, and the old and new value. A row's **History** lists
its recent changes. **Restore** re-applies one of them as a new checked write,
under the same permission, environment, host and revision checks as a save.
History Restore writes immediately after its confirmation; it does not stage a
review-bar draft. Restoring
the topology replaces the whole document; the version it replaces stays in
History. Setup lists the most recent changes across Settings; its Restore
undoes one, putting back the value that change replaced, through the same
checked write. A control-MCP plan can restore a setting change the same way
(`change.restore`, approved under Pending MCP Changes), but only for settings
a plan may change: it refuses the topology document, privacy, sign-in,
secret, egress-URL, tariff and document settings, and project, key and price
changes.

Saves are fenced on the setting's revision. If someone else saved the setting
after the page loaded, the save is refused and the draft is kept.

A control the viewer may not change is disabled and says why on its row: the
environment holds it, the host holds it, the role lacks the area's action, or
the session lacks a required authentication factor. For browser session limits,
see [Access](access.md#reauthentication).

## Managed installs {: #managed-installs}
<!-- doc: summary="On a managed install the host owns infrastructure settings; customers own their backends, routing profiles and the rest of their gateway policy." keys="" keywords="managed hosted host managed by your host customer owned deployment owned shown hidden ManagedPolicy standalone" access="" -->

A managed install is run by a host for one customer organization. Every
setting is classified in `Ixway.ManagedPolicy` as customer-owned or
deployment-owned. On a managed install a deployment-owned setting
takes the host's value, ignores anything stored earlier, and refuses writes
from every surface. An unclassified setting is treated as deployment-owned.

Each deployment-owned setting is either **shown** or **hidden** to the
customer. A shown setting renders read-only with its
effective value and the tag **managed by your host**: limits a customer will
run into, such as request and capture sizes, concurrency caps, stream
keepalive, retention windows, query and Ask caps, and the mail sender address.
A shown setting that belongs to a choice renders where that choice uses it:
the labeling route shows while labeling runs, and not when the host has it
off.
A hidden setting is absent: queues, pools, batching, job concurrency, and
intelligence and session internals. A host can also choose a customer-only
settings view with `config :ixway, Ixway.ManagedPolicy, presentation: :customer_only`.
In that view, Configure omits host-owned setting rows, tabs with only those rows
and host maintenance operations. The same ownership checks apply to changes in
both views.

The customer owns their gateway, within what the source ships:

- backends of any shipped provider type, with their models, transport and
  credentials;
- routing profiles: models, order, strategy of any shipped type and its
  options, mode, pin, minimum quality and requested-tier handling;
- routing policy defaults and System One judge profiles;
- sign-in and authenticator requirements.

The host keeps strategy modules that are not shipped, any other executable
module reference, export destinations (metrics, trace export, mail delivery),
and its own infrastructure. A customer-supplied URL, such as a self-hosted
engine's base URL or an external router's endpoint, must pass an egress check
before it is accepted. Until that check ships, those URL fields stay
host-owned. Customer credentials are stored as customer secrets with a provider
purpose.

Accounts are also split. On a managed install, owners are mapped by the host,
and local invitation and email recovery are unavailable. Roles below owner,
project grants and further restrictions stay with the customer.

:::standalone
On a self-run install you are the host. Every setting is yours, subject only to
the environment layer and your role. Deployment tuning that a managed customer
would not see sits behind Expert disclosures in Instance.
:::

## Settings areas {: #areas}
<!-- doc: summary="Settings groups its areas under People & Access, Data & Intelligence and Instance. Each area requires its own permission." keys="" keywords="configure areas sidebar setup providers routing pricing optimization access organization data privacy intelligence instance navigation" access="" -->

Settings groups its areas by task. Routing, Providers & Models and Optimization open from the main Gateway space. An area is hidden
from a role that lacks its action. A role that holds the action but
who still needs to verify a required factor sees the area read-only.

Owners and operators can open **Your first request** in Notifications to connect a provider,
issue a client key and send a request. Each unfinished step adds one to the bell count.
After the first successful client request, **Continue setup** opens the remaining settings,
including privacy, team access and an optional invitation to Ixway Intelligence.
Choose **Maybe later** to dismiss the invitation for your account. The Setup
checkmark appears once the first request succeeds and the required checks are
ready. An inactive Intelligence setup is optional. A selected feature that
needs attention appears in the readiness count. Authenticator
enrollment is recommended for owners and operators on self-hosted installations.

| Group | Area | For | Action | Page |
|---|---|---|---|---|
| Instance | Setup | What the gateway still needs to route, price and report, each item linked to the place that changes it; the path to a first successful request; recent changes | any area's | — |
| Instance | MCP Changes | Review configuration changes proposed by a connected harness | proposal holder | [coding harness MCP](coding-harness-mcp.md) |
| Gateway | Providers & Models | Provider connections, their models, quality classes, Model specs and backend health | `configure_gateway` | [providers and models](providers-and-models.md) |
| Gateway | Routing | Routing profiles, routing policy, Judges and Experiments | `configure_gateway` | [routing profiles](routing-profiles.md), [routing policy](routing-policy.md), [judges and experiments](judges-and-experiments.md) |
| Gateway | Optimization | Compression (request shaping), prompt cache and response cache | `configure_gateway` | [optimization](optimization.md) |
| People & Access | Access | Accounts and roles, projects, client keys, secrets, sign-in policy and the access audit | each tab its own: access management, key issuance, `secret_manage`, `configure_signin` | [access](access.md) |
| People & Access | Organization | Units, people and unassigned activity | `configure_organization` | [organization](organization.md) |
| Data & Intelligence | Model Pricing | Prices (catalogue, feeds, route prices, overrides) and the savings baseline; the Route inspector is under Gateway › Routing › Activity | `configure_pricing` | [pricing](pricing.md) |
| Data & Intelligence | Data & Privacy | Stored content, retention windows and visibility | `configure_privacy` | [data and privacy](data-and-privacy.md) |
| Data & Intelligence | Intelligence | Feature readiness, inference connections and advanced settings | `configure_intelligence` | [intelligence](intelligence.md) |
| Instance | Instance | Limits, system tuning, operations, integrations, the topology document and activity | `operate_instance` | [instance](instance.md) |

Setup lists only the items whose area the viewer may open, so finance sees
Model Pricing and a security admin sees Data & Privacy. Its **Load prices** runs the
[Refresh provider pricing](pricing.md#refreshing-provider-pricing) operation, under that
operation's permission.

A coding harness can work through Setup with you: it reads the same items
and plans the changes, which you approve under MCP Changes. See
[set up from your coding harness](coding-harness-mcp.md).

A setting is written under its area's action, so finance can change a price
without being able to change a retention period. Every setting, with its
default and variable, is in the [settings reference](settings-reference.md).
