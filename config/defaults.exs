# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

config :ixway, Ixway.Accounts.OIDC, enabled: false, mfa_acrs: []

# The Feedback / Bugs? form's receiver. IXWAY_FEEDBACK_URL redirects it; empty turns it off.
config :ixway, Ixway.Feedback, url: "https://ixway.ai/api/feedback"

config :ueberauth, Ueberauth,
  providers:
    Enum.map([:oidc, :oidc_step_up], fn provider ->
      {provider,
       {Ueberauth.Strategy.Oidcc,
        issuer: :ixway_oidc,
        scopes: ["openid", "email", "profile"],
        uid_field: "sub",
        userinfo: false,
        require_pkce: true,
        preferred_auth_methods: [:client_secret_basic],
        validate_scopes: true,
        session_max_age: 600,
        session_cookie: "_ixway_oidc_#{provider}",
        callback_path: "/auth/#{provider}/callback",
        authorization_params_passthrough: []}}
    end)

# Phoenix parameter inspection is a secondary boundary beneath the explicit
# machine-API exception sanitizer. Keep secrets out of controller/LiveView
# logs if one ever crosses those surfaces as a parameter. `browser_path` and
# `return_to` hold a page path that can end in a one-time credential; the
# LiveView socket's connect line logs `browser_path` at info.
config :phoenix,
       :filter_parameters,
       ~w(email password password_confirmation token secret credential credentials refresh_token api_key access_token authorization cookie totp_code mfa_proof invitation invitation_token recovery_code recovery_codes code code_verifier state response id_token client_secret oidc_proof browser_path return_to)

config :ixway, :scopes,
  user: [
    default: true,
    module: Ixway.Accounts.Scope,
    assign_key: :current_scope,
    access_path: [:user, :id],
    schema_key: :user_id,
    schema_type: :binary_id,
    schema_table: :users,
    test_data_fixture: Ixway.AccountsFixtures,
    test_setup_helper: :register_and_log_in_user
  ]

config :ixway,
  ecto_repos: [Ixway.Repo],
  generators: [timestamp_type: :utc_datetime, binary_id: true]

# Durable background work. Job state, uniqueness, and leadership coordinate
# through Postgres; the notification pub/sub rides distributed Erlang instead
# of LISTEN/NOTIFY (ADR-0024), so Oban holds no persistent LISTEN connection
# and works unchanged behind transaction-mode poolers and Postgres-compatible
# backends that lack LISTEN/NOTIFY. Nodes that share a database without an
# Erlang cluster fall back to Oban's ~1s staging poll instead of instant
# cross-node wakeups — clustering is first-class here (see Clustering in
# AGENTS.md), so that fallback is the exception, not the deployment model.
config :ixway, Oban,
  engine: Oban.Engines.Basic,
  notifier: Oban.Notifiers.PG,
  # How long a stopping queue waits for its running jobs. `Ixway.Drain` pauses
  # this node's queues when the drain starts, so a job has had the drain as
  # well as this; one still running after both is left `executing` and
  # rescued by Lifeline below. `Ixway.Operator.ConfiguredOban` sizes its child
  # shutdown from this value (ADR-0176).
  shutdown_grace_period: 3_000,
  plugins: [
    # Without Lifeline a job whose node died stays `executing` forever and its
    # work is silently lost. Derivation is the observation plane's only writer
    # of attribution, so every ungraceful restart used to under-derive with no
    # error anywhere — measured in development as 15 orphans across two days.
    {Oban.Plugins.Lifeline, rescue_after: :timer.minutes(15)},
    # `oban_jobs` is append-only otherwise. Derivation enqueues one job per
    # request, so the table grows with traffic forever.
    {Oban.Plugins.Pruner, max_age: 60 * 60 * 24 * 7},
    # Retention is policy, so it runs on a schedule rather than waiting for an
    # operator to remember (Ixway.Observe.RetentionSweep).
    {Oban.Plugins.Cron,
     crontab: [
       {"* * * * *", Ixway.Accounts.AuthAttemptsWorker},
       {"*/5 * * * *", Ixway.Admin.PlanExpiryWorker},
       {"*/5 * * * *", Ixway.Accounts.DataExportExpiryWorker},
       {"*/5 * * * *", Ixway.News.ReleaseWorker},
       {"* * * * *", Ixway.Routing.PlanWorker},
       {"*/5 * * * *", Ixway.Routing.TariffWorker},
       {"7 * * * *", Ixway.Catalogue.Worker, args: %{mode: "pull"}},
       {"*/15 * * * *", Ixway.Catalogue.Worker},
       {"* * * * *", Ixway.Codex.Worker},
       {"* * * * *", Ixway.Subscriptions.Poller},
       {"*/15 * * * *", Ixway.Subscriptions.ModelWorker},
       {"*/5 * * * *", Ixway.Batches.RetentionWorker},
       {"17 4 * * *", Ixway.Observe.RetentionSweep},
       {"7 * * * *", Ixway.Efficiency.Scheduler},
       {"23 3 * * *", Ixway.Efficiency.RetentionWorker},
       {"17 2 * * *", Ixway.Efficiency.Scheduler, args: %{mode: "refresh"}},
       # Nightly re-cluster of the fingerprint corpus. The worker
       # skips quietly on nodes without intel configured.
       {"43 4 * * *", Ixway.Intel.ClusterWorker},
       # Train on a sliding window and activate only when held-out
       # MAPE beats the analytic estimator recorded on the same rows.
       {"11 5 * * *", Ixway.Latency.TrainWorker},
       # ADR-0071: count newly-stored blocks locally, so apportionment weighs
       # them by a tokenizer rather than by a chars-per-token average. Skips
       # quietly where no tokenizer is configured. Hourly rather than nightly
       # because blocks dedupe hard — an hour of traffic adds few distinct
       # ones — and a fresh block weighed by the estimate keeps its span on
       # `estimate` until this has run.
       {"29 * * * *", Ixway.Observe.TokenizeWorker},
       # ADR-0078: re-derivation is replace-on-derive, so the re-derives the
       # counting pass just enqueued dropped every `count_tokens` pin they
       # touched. This puts them back from the memo — no API budget, no
       # backend. Twenty minutes behind the counting pass so those Oban jobs
       # have run; being early only leaves work for the next hour.
       {"49 * * * *", Ixway.Observe.RepinWorker},
       # A digest-format or taxonomy bump stales every settled session's
       # label at once, and a quiet session never settles again to notice.
       # Re-keys a bounded batch per hour where the session tier is on.
       {"37 * * * *", Ixway.Observe.Extract.RekeyWorker},
       # ADR-0084: reload `capability_current` into the request path's ETS.
       # Quarter-hourly not because the table changes often — it changes when
       # an operator seeds a source — but because a dev-env
       # `mix ixway.capabilities.seed` is a *second Oban node*: it writes
       # Postgres and exits, and the serving node's ETS is reached through
       # the table or not at all. Staleness is cheap here, because the
       # strategy gates declared order and an out-of-date table dispatches
       # exactly what the operator declared.
       {"*/15 * * * *", Ixway.Capabilities.RefreshWorker}
     ]}
  ],
  repo: Ixway.Repo

# Queues for dev and test only. Production states its own complete list in
# `config/runtime.exs`: `Config` deep-merges keyword lists, so a production
# list here would be *unioned* with runtime's rather than replaced by it —
# which is how production came to run 39 worker slots against a 30-connection
# pool, and to start `extract` and `intel` on nodes runtime.exs meant to keep
# them off.
if config_env() != :prod do
  config :ixway, Oban,
    queues: [
      maintenance: 1,
      default: 10,
      efficiency: 1,
      # Derivation is per-request, retryable, and reads other requests; ordering
      # across requests does not matter (see `Ixway.Observe.Derive`). Accretion
      # *within* one session is serialized by an advisory lock in
      # `Ixway.Observe.Accretion` — `messages` cannot carry a unique index on
      # identity, because a repeated identity is legal, so two workers on one
      # session could otherwise each insert the same message. Sessions still
      # run in parallel, which is what this number buys.
      derive: 10,
      # Turn-insight labeling (ADR-0030). Single slot on purpose:
      # one in-flight labeling call is the pacing — the right offered load for
      # the local engines the default extraction config points at, and the
      # worker's snooze/backoff handles the rest.
      extract: 1,
      # Fingerprint derivation. Two slots, not one: the work is a
      # local Nx.Serving call, and a second in-flight job is what lets the
      # serving actually form a batch instead of processing singles.
      intel: 2,
      # The External routing strategy's advisory verdict refresh (ADR-0082).
      # Sized like `intel`, not paced like `extract`'s deliberate single slot:
      # the work is one I/O-bound HTTP call to a router service, not a local
      # model that benefits from batching, and it is not the labeling backend
      # `extract` is careful not to overrun. Two in-flight jobs lets a second
      # session's refresh proceed while the first is waiting on the network,
      # without opening the queue wide enough to hammer an operator's router.
      route_advisory: 2,
      # Paid System One calls must not delay the incumbent Switchyard cache.
      # Shared profile admission further bounds attempts across all nodes.
      system_one: 2,
      inference_batch: 2
    ]
end

# Node discovery. Overridden per environment in runtime.exs; an empty
# topology list means "no clustering", which is the right default for dev.
config :libcluster, topologies: []

# Passthrough egress transport sizing. Finch pools are per-{scheme, host,
# port}, HTTP/1 carries one request per connection, and a streaming response
# holds its connection for the whole generation — so concurrent streams per
# upstream origin = size × count. Connections are
# opened lazily, so a large ceiling costs nothing until used. `pool_timeout`
# is deliberately short: a saturated pool must surface as a shed/failover
# signal in about a second, not stall the client for Finch's default 5s.
# `finch` exists for tests and for future per-backend Finch instances.
#
# One shard, not several. Finch picks a shard at random per request and a
# stream holds its connection for minutes, so shards never rebalance: at 200
# × 4 a request found its random shard full ~7% of the time at 90% load and
# failed as `pool_saturated` beside idle capacity. Checkout is once per
# request, not per chunk, so one pool process is not the bottleneck.
# Settable as IXWAY_EGRESS_POOL_SIZE/_COUNT.
config :ixway, :egress_pool,
  size: 800,
  count: 1,
  pool_timeout: 1_000

# ReqLLM egress hardening: never auto-load .env into the
# system env — it silently widens the API-key fallback surface that makes a
# tenant request borrow the host's key. HTTP/1-only pools are ReqLLM's
# default and must stay that way (mixed ALPN pools fail on >64KB bodies,
# finch#265).
#
# Pool shape: translated capacity per origin is size × count, and ReqLLM's
# shard selection is random — with a size of 1 per shard, a request could
# queue behind a multi-minute stream while other shards sat idle. Eight per
# shard across sixteen still left ~5% of requests on a full shard at half
# load and ~25% at three quarters, so effective capacity was nearer 60 than
# 128; one shard of 128 queues FIFO across all of it. `config/runtime.exs`
# reads IXWAY_TRANSLATION_POOL_SIZE/_COUNT over these. `stream_pool_timeout`
# bounds the checkout wait; without it ReqLLM waits the full receive_timeout
# (10 minutes) for a connection instead of failing over.
config :req_llm,
  load_dotenv: false,
  stream_pool_size: 128,
  stream_pool_count: 1,
  stream_pool_timeout: 2_000

# Gateway topology: backends, aliases, and the declared counterfactual
# baseline are config-declared and loaded into ETS at boot. Real values live
# in config/runtime.exs (or the env-specific files); this is the empty default
# so the app boots anywhere.
config :ixway, Ixway.Gateway,
  backends: [],
  aliases: [],
  intents: [],
  # Optional, explicit client defaults. Each value must name an alias or intent;
  # concrete backends are deliberately not implicit general-purpose choices.
  catalog_defaults: %{},
  declared_capabilities: [],
  intent_mappings: [],
  baseline: nil,
  # The experiment seam. A deployment with sidecar guidance declares a
  # `source: :sidecar` default and a `source: :holdout` unguided policy, then
  # enables session-hashed sampling with `holdout`. All stay off in the OSS
  # default because the core must never imply a proprietary sidecar exists.
  policies: [],
  default_policy: nil,
  holdout: nil,
  # Settings owns the raw_capture default so release configuration can override it.
  # Bodies larger than this are recorded as metadata only — capture must not
  # be a memory-amplification vector on the ingest process.
  max_capture_bytes: 4 * 1_024 * 1_024,
  # Request body ceiling. Providers cap requests well below this; the
  # ceiling exists so a handful of authenticated clients cannot hold
  # gigabytes of buffered bodies on one node.
  max_body_bytes: 32 * 1_024 * 1_024,
  # Ceiling on the per-request observation copy both egress paths accumulate
  # while relaying. The relay is never capped — only what settlement gets
  # to keep. Anything real stays far below this; it exists so
  # a misbehaving upstream cannot inflate one request's memory without bound.
  max_settlement_copy_bytes: 32 * 1_024 * 1_024

config :ixway, Ixway.Gateway.RoutingScorer, artifacts: []
config :ixway, Ixway.Gateway.EconomicAdmission, artifact: nil

# Request shaping (`Ixway.Shape`). `families` is the compressor
# allowlist — empty, so a deployment on this config shapes nothing — and
# `measure_savings` is the opt-in for the `count_tokens` call that turns a
# shaped block's estimated saving into a provider-attested one
# (`Ixway.Observe.ShapeSavings`). Off by default because it is an upstream
# call the client never made; it also needs an Anthropic-dialect backend with
# `supports_count_tokens` and credentials of its own, never `client_passthrough`.
config :ixway, Ixway.Shape,
  families: [],
  measure_savings: false

# Static prompt-cache marker placement. Even when the operator enables the
# switch, request-path activation requires an accepted real-traffic evidence
# artifact showing no cache-miss regression and a non-negative frozen-floor
# delta. No artifact ships in the OSS default.
config :ixway, Ixway.PromptCache,
  enabled: false,
  provider_limit: 4

config :ixway, Ixway.SemanticCache,
  enabled: false,
  version: "semantic-v1",
  threshold: 0.95,
  lookup_timeout_ms: 10,
  max_candidates: 32,
  embedder: nil,
  evidence: nil

# Recurring-work thresholds and downgrade hypotheses are deployment policy,
# not facts the OSS core should invent. See `Ixway.Intel.InferenceDebt` for
# the evidence fields a rule must declare before it can render.
config :ixway, Ixway.Intel.InferenceDebt,
  min_occurrences: 3,
  downgrade_rules: []

# Overload posture. The shed valve refuses new chat requests with
# 529 + Retry-After before their bodies are read; the
# observe queue degrades (strips request bodies — billing survives, replay
# fidelity is sacrificed) and then drops, loudly, rather than growing until
# the node OOMs and takes every in-flight relay with it. The valve's
# observe-backlog trip sits below the queue's drop watermark on purpose:
# shedding new work beats dropping observations for money already spent.
config :ixway, Ixway.Gateway.Admission,
  max_in_flight: 10_000,
  max_observe_pending: 20_000

# Which project created each stored Responses object, held in memory on every
# node so one project cannot continue another's through a shared credential.
# Past either bound the oldest ids are forgotten and pass unchecked. An id
# takes about 180 bytes. `IXWAY_STORED_RESPONSE_MAX_IDS` and
# `IXWAY_STORED_RESPONSE_WINDOW_DAYS` override these.
config :ixway, Ixway.Gateway.StoredResponses,
  max_ids: 200_000,
  window_days: 30

config :ixway, Ixway.Observe.Pipeline,
  degrade_queue_envelopes: 10_000,
  degrade_queue_bytes: 256 * 1_024 * 1_024,
  max_queue_envelopes: 50_000,
  max_queue_bytes: 1_024 * 1_024 * 1_024

# How long a stopping node waits for its in-flight gateway requests before
# the endpoint stops (ADR-0176, `Ixway.Drain`). 25s so the whole stop —
# drain, observation flush and the short phases after the endpoint — fits
# Kubernetes' default 30s termination grace. A preStop sleep is spent from
# that same grace: raise terminationGracePeriodSeconds with it
# (docs/deployment.md). `IXWAY_DRAIN_TIMEOUT_MS` overrides it; 0 disables the
# wait.
config :ixway, :drain_timeout_ms, 25_000

# External OTLP traces are untrusted and have their own bounded Broadway lane.
# The single batcher is intentional: it caps the lane at one checked-out DB
# connection and cannot compete with the privileged ledger writer for a pool's
# full width. A 200 is returned only after this lane confirms persistence.
config :ixway, Ixway.Execution.Ingest.Pipeline,
  processor_concurrency: 2,
  batch_size: 20,
  max_queue_batches: 1_000,
  max_queue_bytes: 64 * 1_024 * 1_024,
  admission_timeout: 1_000,
  persist_timeout: 10_000

# Optional secondary OTLP/HTTP trace sink. Local storage is authoritative and
# export is an Oban retry path, never part of gateway or ingest latency.
config :ixway, Ixway.Execution.Export,
  endpoint: nil,
  headers: []

# The coalesced dashboard event feed: viewers consume one digest per
# interval instead of the raw per-request firehose. `max_events` bounds
# the buffer per interval — overflow is counted into the digest's `dropped`
# field rather than growing memory; a sampled tail is honest, a swelling one
# is not.
config :ixway, :tail_digest,
  flush_ms: 250,
  max_events: 2_000

# Raw retention is per-key, time-boxed and off by default. The per-key half
# is `virtual_keys.raw_capture`; this is the time box, swept daily by
# Ixway.Observe.RetentionSweep.
#
# `raw_capture_days` only ever deletes bytes an operator opted into storing,
# so it carries a real default — about 43 MB per ~300 requests in one
# observed deployment means an unbounded capture fills a disk in weeks.
# `forget_content_days` blanks prompt payloads while keeping every derived
# number intact; it is a privacy policy rather than a storage bound, so it
# stays nil until declared.
#
# `ledger_days` prunes `gateway_requests` and its dependents, chain-aware via
# `chain_anchors` so `mix ixway.verify_chain` stays honest. The ledger is
# billing history: the OSS default is nil — keep forever — and an operator
# opts in deliberately. Never a silent delete.
#
# Every sweep works in keyed batches under one per-run time budget: a run
# that hits the budget stops cleanly and the next daily run continues,
# instead of one giant DELETE outgrowing the statement timeout and failing
# identically every day forever.
config :ixway, Ixway.Observe.Retention,
  raw_capture_days: 30,
  forget_content_days: nil,
  ledger_days: nil,
  sweep_batch_size: 1_000,
  sweep_time_budget_ms: 600_000

# Configure the endpoint
config :ixway, IxwayWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  # A stopping node gives its in-flight requests their time in `Ixway.Drain`,
  # before the endpoint stops; a connection still busy when it does has
  # outlived the drain deadline. Thousand Island would otherwise wait its
  # `shutdown_timeout` (15s) for those once *per acceptor*, one acceptor after
  # another — three streams held a stopping release for 37s — so the
  # endpoint's own grace is none at all (ADR-0176). Deep-merged with the
  # `http:` options the environment files set.
  http: [thousand_island_options: [shutdown_timeout: :brutal_kill]],
  render_errors: [
    formats: [html: IxwayWeb.ErrorHTML, json: IxwayWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Ixway.PubSub,
  live_view: [signing_salt: "KU5tWv+f"]

# Configure LiveView
config :phoenix_live_view,
  # the attribute set on all root tags. Used for Phoenix.LiveView.ColocatedCSS.
  root_tag_attribute: "phx-r"

# Configure the mailer
#
# By default it uses the "Local" adapter which stores the emails
# locally. You can see the emails in your browser, at "/dev/mailbox".
#
# For production it's recommended to configure a different adapter
# at the `config/runtime.exs`.
config :ixway, Ixway.Mailer, adapter: Swoosh.Adapters.Local

# Configure esbuild (the version is required)
config :esbuild,
  version: "0.28.2",
  ixway: [
    args:
      ~w(js/app.js js/theme.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Mix.Project.deps_path(), Mix.Project.build_path()]}
  ]

# Configure tailwind (the version is required)
config :tailwind,
  version: "4.3.5",
  ixway: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("..", __DIR__),
    env: %{"NODE_PATH" => [Mix.Project.deps_path(), Mix.Project.build_path()]}
  ]

# Configure Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

# Generate both encodings at build time. Plug.Static prefers Brotli for
# clients that advertise it, while gzip remains the compatibility fallback.
# This does not compress dynamic dashboard or gateway/SSE responses.
config :phoenix,
  static_compressors: [
    Phoenix.Digester.Gzip,
    PhoenixBakery.Brotli
  ]

# Anthropic's overloaded_error is HTTP 529, which is not in Plug's status
# table; without this both relaying and originating 529s raises. Compile-time
# for Plug — changing it requires `mix deps.clean --build plug`.
config :plug, :statuses, %{529 => "Overloaded"}

# The local tokenizer (ADR-0071), on by default and pinned here rather than
# left to the operator's environment. The revision must be a hash and never a
# branch — a moving vocabulary would silently change what every stored count
# means — but "pinned" does not have to mean "operator-supplied": a hash
# committed here is pinned, reviewed like any other change, and self-healing,
# because changing it makes every block counted under the old one a candidate
# again (`Ixway.Observe.Tokenize`). That is what separates this from the intel
# embedder below, whose revision is a fingerprint's identity with no such
# repair path, and which therefore stays operator-named.
#
# The file is ~9MB, fetched once on first use and cached by tokenizers_elixir
# thereafter, so it is not vendored. A deployment that cannot reach the hub
# resolves `:unavailable` and falls back to the calibrated estimate, losing
# nothing it had; IXWAY_TOKENIZER_FILE points at a local copy instead, and
# IXWAY_TOKENIZER=off turns the tier off entirely.
config :ixway, Ixway.Observe.Tokenizer,
  repo: "Xenova/gpt-4o",
  revision: "7956d98f2a83b2751a98ea7136fdf7fe6cf54e69"

# The Nx stack (ADR-0023). EXLA in every environment — it is both
# the shipped and the tested backend: the fingerprint pipeline's golden
# fixtures pin quantized output, and two backends do not have to agree on
# floating-point association, so testing on Nx.BinaryBackend would pin
# fixtures to arithmetic no user runs. Setting the backend alone does not
# compile defn code — `default_defn_options` is what routes Scholar's and the
# pipeline's defn through XLA instead of the pure-Elixir evaluator.
config :nx,
  default_backend: EXLA.Backend,
  default_defn_options: [compiler: EXLA]
