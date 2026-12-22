import Config

# A panel subtitle over six words raises (design-system R1).
config :ixway, IxwayWeb.DashboardComponents, strict_subtitles: true
config :ixway, Ixway.News, scheduler: false
config :ixway, Ixway.PlatformAnalytics.Buffer, interval_ms: nil
config :ixway, Ixway.PlatformAnalytics.Exporter, interval_ms: nil

# Only in tests, remove the complexity from the password hashing algorithm
config :bcrypt_elixir, :log_rounds, 1

# Test-only material; durable development and production stores use their own
# independent keyring and never derive encryption from the session cookie key.
config :ixway, :encryption_keyring,
  current: "test-v1",
  keys: %{"test-v1" => :crypto.hash(:sha256, "ixway-test-encryption-key")},
  legacy_roots: %{}

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
# MIX_TEST_DATABASE_PREFIX is independent of that numeric selector: parallel
# local runs assign a worktree-owned prefix; focused runs may set it explicitly.
config :ixway, Ixway.Repo,
  username: "postgres",
  password: "postgres",
  hostname: "localhost",
  port: String.to_integer(System.get_env("PGPORT", "5432")),
  database:
    "#{System.get_env("MIX_TEST_DATABASE_PREFIX", "ixway_test")}#{System.get_env("MIX_TEST_PARTITION")}",
  # Test transactions are rolled back, so making an unreachable WAL flush
  # durable only adds latency. This is per connection: the server itself keeps
  # fsync and full_page_writes on, as CI's PostgreSQL service does, because the
  # inference listener refuses to start without them (docs/testing.md).
  parameters: [synchronous_commit: "off"],
  pool: Ecto.Adapters.SQL.Sandbox,
  # Shared owners serialize page/child authority checks and report reads on
  # one connection. Let that artificial queue use the existing 15-second
  # operation deadline: a valid report can exceed the former two-second
  # shedding threshold. Query/ownership deadlines and production pools keep
  # their own contracts; this only changes the sandbox's adaptive shedding.
  queue_target: 15_000,
  # A single-scheduler shard still boots the cache readers and principal seed
  # concurrently. Concurrency tests also need independent SQL checkouts.
  pool_size: max(System.schedulers_online() * 2, 4)

# The Writer's durability probe runs on the test's shared sandbox connection.
# A probe timeout disconnects that connection from its owner, so a loaded runner
# must not turn the 250ms production probe bound into OwnershipErrors.
config :ixway, Ixway.Observe.Durability.Probe, timeout_ms: 15_000

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :ixway, IxwayWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "K98iJeO8z3zXKUgCgmXZ0T0t47s6L3RuUbp3MwLwrz982Rn/X9YhZTRSCA/KVS7D",
  server: false

# In test we don't send emails
config :ixway, Ixway.Mailer, adapter: Swoosh.Adapters.Test

# Don't execute jobs for real. Assert with `assert_enqueued/1`; wrap the rare
# test that needs a job to actually run in
# `Oban.Testing.with_testing_mode(:inline, fn -> ... end)`.
config :ixway, Oban, testing: :manual

# Boot-time cache warming queries Postgres, which the SQL sandbox forbids
# outside a checkout. Tests that need warm caches call the warm functions
# inside their own sandbox instead.
config :ixway, :warm_caches, false

# Most test modules deliberately configure `baseline: nil`; the boot warning
# is a production signal, not a per-test one.
config :ixway, :warn_missing_baseline, false

# Custom dashboards are kept but not offered in the UI yet
# (`IxwayWeb.Dashboards.exposed?/0`); the suite keeps covering them.
config :ixway, :dashboards_exposed, true

# Disable swoosh api client as it is only required for production adapters
config :swoosh, :api_client, false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

# The ingest pipeline batches ledger writes, and `Ixway.Observe.sync/0` cannot
# return until the batch it is waiting on flushes. At the production timeout a
# suite that syncs after almost every request pays it on every one — measured
# at 17s against 3s. Tests want latency; production wants fewer database
# checkouts.
config :ixway, Ixway.Observe.Pipeline, batch_timeout: 5

# A suite's own shutdown has nothing to drain: the endpoint is not serving,
# and the tests that drive `Ixway.Drain` start their own instances.
config :ixway, :drain_timeout_ms, 0

# The periodic reconcile republishes every window on a 15s cadence, against
# whatever the SQL sandbox holds at that instant. In tests that is not a
# feature — it is a standing chance of recomputing a test's folded state to
# zero underneath it, and of publishing a window the test just asserted nobody
# wrote to. Tests call `Overview.reconcile/0` when they want one.
config :ixway, Ixway.Observe.Overview, reconcile_ms: nil

# The local tokenizer (ADR-0071) is off in the suite: resolving the shipped
# pin would fetch ~9MB from the model hub on whichever test happened to touch
# attribution first. Tests that exercise the tier name a fixture vocabulary
# explicitly (`Ixway.Observe.TokenizerTest`), and tests that exercise its
# *effect* set `content_blocks.token_len` directly, so neither needs one here.
config :ixway, Ixway.Observe.Tokenizer, enabled: false

# ExUnit's default is 100ms, and it is also what `Phoenix.LiveViewTest`'s
# `render_async/2` takes as its own default timeout. Every LiveView here that
# reads off the mount in a task waits on that number, and 100ms is not a
# statement about correctness — it is a bet on how fast the box is. A loaded
# CI runner loses that bet: `WorkforceLiveTest` failed one shard with
# "expected async processes to finish within 100ms" while the other three
# shards passed, on a tree whose 3,027 tests were green locally.
#
# Raised here rather than at ~25 `render_async/1` call sites: the call sites
# are not each asserting a latency budget, they are waiting for work to
# finish, and a per-site number would drift. A test that genuinely means to
# bound time should pass its own timeout and say why.
config :ex_unit, assert_receive_timeout: 1_000

# The configuration guide's pages, plus one fixture page that exercises the
# whole grammar, so `/docs` renders something under test whatever the guide
# holds. The drift tests read only `docs/configure` (`Ixway.DocsTest`).
config :ixway, Ixway.Docs, roots: ["docs/configure", "test/support/docs/pages"]

config :ixway, Ixway.Feedback,
  url: "https://feedback.test/api/feedback",
  req_options: [plug: {Req.Test, Ixway.Feedback}, retry: false]
