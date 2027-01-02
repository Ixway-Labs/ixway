# Environment variables

Most runtime settings can also be set from the environment. A setting whose
variable is set is *managed by environment*: its row on the Settings page is
read-only and names the variable, and saving it there or through the admin
API is refused. To hand it back, unset the variable and restart. See
[Managed by environment](how-ixway-is-configured.md#managed-by-environment).

[Set at boot](#boot) lists the variables that have no setting: the database,
secrets, the public origin, encryption keys and other deployment inputs.
[Runtime settings](#settings), generated from the settings catalogue, lists
every variable that sets a runtime setting. The
[settings reference](settings-reference.md) explains each setting.

## Set at boot {: #boot}

These variables have no row on the Settings page and no admin API. ixway reads
them from the container's environment or `deploy/ixway.env`. The **Applies**
column says when:

- **Boot**: read once when the node starts. Restart the node to change it.
- **Every command**: read by `bin/ixway` on every command, including `start`,
  `rpc` and `remote`.

> #### Set the same values on every node {: .info}
>
> Restart each node after a change. Every node in a cluster needs the same
> database, secrets, encryption keys and public origin.

### Core boot {: #boot-core}

| Variable | Default | What it does | Applies |
|---|---|---|---|
| `SECRET_KEY_BASE` | none (required) | Signs browser sessions and cookies. Use a random value of at least 64 characters, kept out of source control. Also the root of encrypted values written before `IXWAY_ENCRYPTION_KEYS` existed. | Boot |
| `PHX_SERVER` | unset (the image sets `true`) | Starts the HTTP listener. Any value turns it on, including `false`; unset it to run a release without serving. | Boot |
| `PORT` | `4000` | Listen port. The listener binds every interface. | Boot |
| `IXWAY_EXPERIMENT_ROADRUNNER` | unset | `true` selects Roadrunner for a disposable adapter comparison. Bandit is the default. | Boot |
| `IXWAY_PUBLIC_URL` | `https://PHX_HOST` | Origin (scheme, host, optional port) of every generated link: sign-in and invite links, harness base URLs. Use HTTPS except on loopback; any other plain-HTTP origin draws a boot warning. A path, query or credentials stop the release at boot. See [Public origin and HTTPS](deployment.md#public-origin-and-https). | Boot |
| `IXWAY_CLAUDE_SUBSCRIPTION_MODELS` | unset | Comma-separated Anthropic model IDs for the dedicated [Claude subscription relay](claude-subscription-relay.md). An empty list disables the endpoint. | Boot |
| `IXWAY_CLAUDE_SUBSCRIPTION_RAW_CAPTURE` | `false` | Allows the relay to retain raw captures when the global and key settings also allow it. | Boot |
| `PHX_HOST` | `example.com` | Host name used when `IXWAY_PUBLIC_URL` is unset, served as HTTPS on port 443 by the proxy in front. | Boot |
| `IXWAY_SOURCE_REVISION` | `unknown` (official images set the release commit) | The commit the running image was built from, set by the image build. The **Source** link on every page and the AI bill of materials use it. Only a 40- or 64-character hexadecimal hash counts; anything else leaves the commit unknown and the link opens the repository. | Boot |
| `IXWAY_SOURCE_URL` | unset (the running commit in the upstream repository) | Where the **Source** link on every page, sign-in included, points. Set it when you run a modified copy, so its users can get the source they are using, as AGPL-3.0 section 13 asks. Must be an http(s) URL without credentials. | Boot |
| `DNS_CLUSTER_QUERY` | unset (no DNS discovery) | DNS name whose records list the other nodes to connect to, for platforms that publish nodes in DNS. | Boot |
| `RELEASE_DISTRIBUTION` | `sname` | Set `name` on clustered nodes so each node has a routable name. See [Clustering](deployment.md#clustering). | Every command |
| `RELEASE_NODE` | the release default | Node name, for example `ixway@<HOST_FQDN>`. Never run two live nodes under one name. | Every command |
| `RELEASE_COOKIE` | a cookie generated per container in the image | Shared secret between clustered nodes. Set the same secret value on every node. With `RELEASE_DISTRIBUTION=name` and no cookie, commands that use distribution (`start`, `rpc`, `remote`, `stop` and the like) refuse and exit 1; `eval` and `version` still run. | Every command |
| `IXWAY_GENERATE_COOKIE` | unset (the image sets `true`) | `true` makes a single node create its own cookie on first use instead of the build-time cookie, which is never used. Ignored when `RELEASE_COOKIE` is set or `RELEASE_DISTRIBUTION=name`. | Every command |
| `RELEASE_TMP` | `tmp` in the release (the image sets `/tmp/ixway`) | Writable directory for release runtime files. The generated cookie is kept here, mode 0600. | Every command |

`<HOST_FQDN>` is the node's fully qualified host name, for example the output
of `hostname -f`.

### Database {: #boot-database}

| Variable | Default | What it does | Applies |
|---|---|---|---|
| `DATABASE_URL` | required when using an external database | Primary Postgres connection, as `ecto://USER:PASS@HOST/DATABASE`. | Boot |
| `IXWAY_COMPOSE_DB_PASSWORD` | supplied by Compose | Password for the bundled PostgreSQL service. Migration and gateway encode the value when constructing their connection URL. An explicit `DATABASE_URL` takes precedence. | Boot |
| `ECTO_IPV6` | unset | `true` or `1` connects to Postgres over IPv6. | Boot |
| `POOL_SIZE` | computed: job slots + observation write concurrency + 12 (56 at the defaults) | Primary Postgres connections per node. Leave it unset unless you need more. See [Postgres pool and derive concurrency](deployment.md#postgres-pool-and-derive-concurrency-are-coupled). | Boot |
| `QUERY_DATABASE_URL` | unset (uses `DATABASE_URL`) | Separate connection for the read-only analytical pool, such as a replica or a less privileged role. | Boot |
| `QUERY_POOL_SIZE` | `3` | Connections in the analytical read pool. Count them in the database's connection budget. | Boot |
| `QUERY_POOL_MODE` | `direct` | `transaction` applies the read policy inside each transaction, for a transaction-pooling proxy such as PgBouncer. Requires `QUERY_DATABASE_URL`. | Boot |
| `IXWAY_DATABASE_SSL` | `false` | `true` verifies the database's TLS certificate and host name on both pools. The URLs must carry a host name and no query options. | Boot |
| `IXWAY_DATABASE_CA_FILE` | unset | Path to the PEM CA bundle that signs the database certificate. Required when `IXWAY_DATABASE_SSL=true`. | Boot |

### Encryption {: #boot-encryption}

Stored secrets (provider credentials, authenticator factors and similar) are
encrypted with keys you hold. Generate each key with `openssl rand -base64 32`.
See [Encryption custody, rotation and restore](deployment.md#encryption-custody-rotation-and-restore).

| Variable | Default | What it does | Applies |
|---|---|---|---|
| `IXWAY_ENCRYPTION_KEYS` | unset | JSON object of named keys, each a base64-encoded 32-byte value, for example `{"deployment-v1":"<BASE64_KEY>"}`. Without it, ixway refuses new stored secrets and authenticator enrollment. | Boot |
| `IXWAY_ENCRYPTION_CURRENT_KEY` | none (required with keys) | Name of the key in `IXWAY_ENCRYPTION_KEYS` that encrypts new values. | Boot |
| `IXWAY_ENCRYPTION_LEGACY_ROOTS` | unset | JSON object of named earlier `SECRET_KEY_BASE` values, kept read-only so values encrypted under them stay readable. | Boot |
| `IXWAY_ENCRYPTION_ALLOW_LEGACY_READS` | `true` | `false` stops reading values encrypted under `SECRET_KEY_BASE` or a legacy root. Turn it off only after rotation leaves none. | Boot |

`<BASE64_KEY>` is the output of `openssl rand -base64 32`.

### Sign-in and admin {: #boot-sign-in}

| Variable | Default | What it does | Applies |
|---|---|---|---|
| `IXWAY_ADMIN_TOKEN` | unset (the admin API answers 401) | Bearer token for the admin API and the deployment's recovery authority. Generate a long random value; the example file's placeholder stops the release at boot. | Boot |
| `IXWAY_AUTH_TRUSTED_PROXIES` | unset (trusts no forwarding headers) | Comma-separated addresses or CIDRs of your reverse proxies, up to 64. Authentication and its rate limits then use the client address from `X-Forwarded-For`. See [Authentication behind a reverse proxy](deployment.md#authentication-behind-a-reverse-proxy). | Boot |
| `IXWAY_OIDC_ISSUER` | unset (OIDC off) | HTTPS issuer of your identity provider. Setting it turns on OIDC sign-in and requires the next three variables. | Boot |
| `IXWAY_OIDC_CLIENT_ID` | none (required with an issuer) | Confidential client ID registered for this installation. | Boot |
| `IXWAY_OIDC_CLIENT_SECRET` | none (required with an issuer) | That client's secret, 16 to 4,096 bytes. | Boot |
| `IXWAY_OIDC_ORIGIN` | none (required with an issuer) | Browser origin users reach ixway on, with no path. Register `<ORIGIN>/auth/oidc/callback` and `<ORIGIN>/auth/oidc_step_up/callback` with the provider. | Boot |
| `IXWAY_OIDC_MFA_ACRS` | empty | Comma-separated ACR values the provider returns for multifactor sign-in, up to 16. Empty means no provider sign-in counts as multifactor. | Boot |
| `IXWAY_OIDC_STANDALONE_ENROLLMENT` | `false` | `true` lets existing local accounts switch to OIDC sign-in from **Account security**. Needs `IXWAY_OIDC_MFA_ACRS`. | Boot |
| `IXWAY_OIDC_CONNECTION_PARAMETER` | unset | Name of a provider parameter that carries the required connection during sign-in, for example `kc_idp_hint` for Keycloak. | Boot |

`<ORIGIN>` is the value of `IXWAY_OIDC_ORIGIN`. The full OIDC procedure is in
the [organization sign-in guide](organization-sign-in.md).

### Runtime tuning {: #boot-tuning}

| Variable | Default | What it does | Applies |
|---|---|---|---|
| `IXWAY_DRAIN_TIMEOUT_MS` | `25000` | How long a stopping node finishes in-flight requests, in milliseconds. Keep it below the orchestrator's stop grace period. `0` disables the wait. See [Drain on stop](instance.md#drain). | Boot |
| `IXWAY_STORED_RESPONSE_MAX_IDS` | `200000` | How many stored OpenAI response and item ids a node remembers, to keep one project from continuing another's. Each takes about 180 bytes; the oldest are forgotten first. See [projects that share a credential](api.md#stored-state-between-projects). | Boot |
| `IXWAY_STORED_RESPONSE_WINDOW_DAYS` | `30` | How many days a node remembers them. | Boot |
| `IXWAY_TRANSLATION_POOL_SIZE` | `128` | Connections per shard in the pool for translated traffic (requests sent to a provider in another dialect). | Boot |
| `IXWAY_TRANSLATION_POOL_COUNT` | `1` | Shards in that pool. Streams per origin are size × count. | Boot |
| `IXWAY_DERIVE_BATCH_SIZE` | `1` | Ready findings jobs grouped into one: `1` to `4`, or `auto` to group only while the queue is waiting. | Boot |
| `IXWAY_DERIVE_INPUT_BATCH_SIZE` | `1` | Stored inputs read together by findings jobs: `1`, `2`, `4` or `8`. | Boot |
| `IXWAY_MIN_FDS` | `8192` | The release raises its open-file limit to the hard limit, then warns below this value. Each proxied stream uses two. | Every command |

### Tokenizer {: #boot-tokenizer}

The local tokenizer weighs content blocks when ixway splits a request's
provider-reported tokens. It is on by default and never sets a price. See
[The local tokenizer](deployment.md#the-local-tokenizer-how-spans-are-weighed).

| Variable | Default | What it does | Applies |
|---|---|---|---|
| `IXWAY_TOKENIZER` | on | `off` turns the local tokenizer off. Attribution then uses a character estimate. | Boot |
| `IXWAY_TOKENIZER_REPO` | `Xenova/gpt-4o` | Hugging Face repository with a `tokenizer.json`. Naming one replaces the shipped pin and requires `IXWAY_TOKENIZER_REVISION`. | Boot |
| `IXWAY_TOKENIZER_REVISION` | `7956d98f2a83b2751a98ea7136fdf7fe6cf54e69` | Commit hash of that repository, never a branch. A repository without one leaves the tokenizer off. | Boot |
| `IXWAY_TOKENIZER_FILE` | unset | Path to a `tokenizer.json` on disk, for installs without internet access. Takes precedence over the repository. | Boot |
| `IXWAY_TOKENIZER_CACHE_DIR` | `tokenizers_elixir` in the user cache (the image: under `/opt/ixway/.cache`) | Download cache. In a container, use a persistent directory writable by the service user, or each boot downloads again. | Boot |

### Integrations and credentials {: #boot-integrations}

Credentials or destinations for integrations whose other options are runtime
settings.

| Variable | Default | What it does | Applies |
|---|---|---|---|
| `MAILER_API_KEY` | unset | API key for the mail provider named by `MAILER_ADAPTER`. Required when a provider is named. Wins over a key saved in Settings. See [Mail](instance.md#mail). | Boot |
| `IXWAY_METRICS_SCRAPE_TOKEN` | unset | Bearer token `/metrics` requires. Without it, only loopback and private-range peers are answered; behind a reverse proxy, set it. Wins over a token saved in Settings. | Boot |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | unset | Standard OpenTelemetry collector address, used for metrics push when `IXWAY_OTLP_ENDPOINT` is unset. | Boot |
| `IXWAY_TRACE_EXPORT_BEARER_TOKEN` | unset | Bearer token sent to the execution trace export endpoint the deployment names. A token saved in Settings replaces it. See [Execution telemetry](instance.md#execution). | Boot |
| `IXWAY_OPERATIONAL_LOGS_ENDPOINT` | unset (off) | Full OTLP/HTTP JSON logs URL, such as `https://collector.example.com/v1/logs`, for ixway's operational events. No credentials, query or fragment in the URL. See [Operational events](operability.md#operational-events). | Boot |
| `IXWAY_EXTRACT_API_KEY` | unset | Key for the labeling backend's provider. Read only when `IXWAY_EXTRACT_BACKEND` is set in the environment; local engines need none. Not sent if the base URL is changed in Settings. | Boot |
| `IXWAY_EXTRACTION_KEY` | unset | ixway client key with the `extraction` role, used only when labeling goes to another ixway gateway (`IXWAY_EXTRACT_GATEWAY_URL`). | Boot |
| `IXWAY_CLASSIFICATION_KEY` | unset | ixway client key with the `classification` role, for label escalations to another ixway gateway. | Boot |
| `IXWAY_CODEX_LOGIN_EXECUTABLE` | the `codex` on `PATH` (the image bundles one) | Absolute path to the native Codex executable used for **Connect ChatGPT** sign-in. See [Deploy the sign-in helper](codex-pooling.md#deploy-the-sign-in-helper). | Boot |
| `IXWAY_FEEDBACK_URL` | `https://ixway.ai/api/feedback` | Where this instance relays the **Feedback and bugs** form. An empty value turns sending off, and the form offers only **Copy report**. Any other value must be an http(s) URL without credentials, query or fragment. | Boot |

### Catalogue {: #boot-catalogue}

| Variable | Default | What it does | Applies |
|---|---|---|---|
| `IXWAY_CATALOGUE_UPDATES` | `true` | `false` stops scheduled requests for the published model catalogue and providers' model lists. Local reconciliation still runs. See [Refreshing provider pricing](pricing.md#refreshing-provider-pricing). | Boot |

## Runtime settings {: #settings}

Each variable below sets one runtime setting and makes it managed by environment; the table is generated from the settings catalogue.
