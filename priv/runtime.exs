import Config

config :ixway, :catalogue_updates, System.get_env("IXWAY_CATALOGUE_UPDATES", "true") != "false"

# A developer's shell is not an input to the test suite.
#
# Every `IXWAY_*` variable this file reads is application configuration, and
# the environment layer outranks everything below it by design
# (ADR-0032) — including, silently, the seams the suite installs.
# `IXWAY_EXTRACT_BACKEND` left exported in a developer's shell made
# `Backend.HTTP.config/0` overlay the `Ixway.ExtractStubBackend` that every
# extraction test puts in application env, and 104 tests went red with
# `{:snooze, 60}` and no failure message naming the cause. `IXWAY_SHAPING`
# does the same one subsystem over.
#
# So the variables are cleared here, before anything in this file or in
# `Ixway.Operator.Settings` reads one. Scrubbing beats teaching every test
# module to defend itself, and it is self-maintaining: a new setting needs no
# entry anywhere. Tests that are *about* the environment layer set what they
# need with `System.put_env/2` and get it, because the layer itself is
# untouched. Bootstrap configuration (`DATABASE_URL`, `SECRET_KEY_BASE`,
# `PORT`, `MIX_TEST_PARTITION`) carries no `IXWAY_` prefix and is not swept.
if config_env() == :test do
  System.get_env()
  |> Map.keys()
  |> Enum.filter(&String.starts_with?(&1, "IXWAY_"))
  |> Enum.each(&System.delete_env/1)
end

# Where the Feedback / Bugs? form is relayed. Empty turns sending off; the form
# then offers to copy the report. Unset keeps the default, ixway.ai.
case System.get_env("IXWAY_FEEDBACK_URL") do
  nil ->
    :ok

  "" ->
    config :ixway, Ixway.Feedback, url: nil

  url ->
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil, query: nil, fragment: nil}}
      when scheme in ["https", "http"] and is_binary(host) and host != "" ->
        config :ixway, Ixway.Feedback, url: url

      _ ->
        raise "IXWAY_FEEDBACK_URL must be an http(s) URL without credentials, query or fragment, or empty"
    end
end

# The AGPL-3.0 §13 Source link on every page. Unset or empty keeps the
# default, the running commit (IXWAY_SOURCE_REVISION) in the upstream
# repository. A fork that modifies the gateway names its own source here.
case System.get_env("IXWAY_SOURCE_URL", "") do
  "" ->
    :ok

  url ->
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil}}
      when scheme in ["https", "http"] and is_binary(host) and host != "" ->
        config :ixway, Ixway.SourceCode, url: url

      _ ->
        raise "IXWAY_SOURCE_URL must be an http(s) URL without credentials, or empty"
    end
end

# Operational events go only to an explicitly configured collector.
config :ixway, Ixway.OperationalEvents,
  endpoint: System.get_env("IXWAY_OPERATIONAL_LOGS_ENDPOINT")

# This is deployment identity, not a customer-editable setting. A persisted
# managed database refuses standalone boot as well as a different expected ID.
case System.get_env("IXWAY_INSTALLATION_ID") do
  nil ->
    config :ixway, Ixway.Installation, mode: :standalone

  id ->
    if not Regex.match?(~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/, id),
      do: raise("IXWAY_INSTALLATION_ID must be a canonical UUID")

    counters =
      for {env, option} <- [
            {"IXWAY_AUTHORITY_EPOCH", :expected_authority_epoch},
            {"IXWAY_PLACEMENT_GENERATION", :expected_placement_generation}
          ],
          value = System.get_env(env),
          not is_nil(value) do
        unless Regex.match?(~r/\A[1-9][0-9]{0,17}\z/, value),
          do: raise("invalid deployment installation counter")

        {option, String.to_integer(value)}
      end

    config :ixway, Ixway.Installation, [mode: :managed, expected_id: id] ++ counters
end

# Complex deployment defaults use the same typed contracts as individual settings.
# The installation boot barrier validates keys and values before consumers start.
if managed_settings = System.get_env("IXWAY_MANAGED_SETTINGS") do
  decoded = if byte_size(managed_settings) <= 65_536, do: Jason.decode(managed_settings)

  case decoded do
    {:ok, settings} when is_map(settings) ->
      config :ixway, Ixway.ManagedPolicy, settings: settings

    _ ->
      raise "IXWAY_MANAGED_SETTINGS must be a JSON object of at most 65536 bytes"
  end
end

# These deployment-only links carry no login proof or customer return target.
config :ixway, Ixway.Management.Navigation,
  url: System.get_env("IXWAY_MANAGEMENT_PORTAL_URL"),
  origin: System.get_env("IXWAY_MANAGEMENT_PORTAL_ORIGIN"),
  registration_origin: System.get_env("IXWAY_CLOUD_ORIGIN")

# One fixed issuer/client per installation. Customer input cannot change token
# endpoints, callbacks, scopes or issuer discovery. HTTP exists only for local
# development fixtures and cannot be enabled in a production release.
if oidc_issuer = System.get_env("IXWAY_OIDC_ISSUER") do
  oidc_client = System.fetch_env!("IXWAY_OIDC_CLIENT_ID")
  oidc_secret = System.fetch_env!("IXWAY_OIDC_CLIENT_SECRET")
  oidc_origin = System.fetch_env!("IXWAY_OIDC_ORIGIN")
  oidc_acrs = System.get_env("IXWAY_OIDC_MFA_ACRS", "") |> String.split(",", trim: true)
  oidc_local = config_env() != :prod and System.get_env("IXWAY_OIDC_LOCAL_HTTP") == "true"

  for {value, origin?} <- [{oidc_issuer, false}, {oidc_origin, true}] do
    uri = URI.parse(value)

    local_host =
      uri.host in ["localhost", "127.0.0.1"] or
        (is_binary(uri.host) and String.ends_with?(uri.host, ".localhost"))

    unless is_binary(uri.host) and uri.userinfo == nil and uri.query == nil and
             uri.fragment == nil and
             (not origin? or uri.path in [nil, ""]) and
             (uri.scheme == "https" or (oidc_local and local_host and uri.scheme == "http")),
           do:
             raise(
               "OIDC requires an HTTPS issuer and an origin without a path, query or userinfo"
             )
  end

  unless byte_size(oidc_client) in 1..255 and byte_size(oidc_secret) in 16..4096 and
           length(oidc_acrs) <= 16 and Enum.all?(oidc_acrs, &(byte_size(&1) in 1..255)),
         do: raise("Invalid OIDC client or assurance configuration")

  config :ixway, Ixway.Accounts.OIDC,
    enabled: true,
    origin: oidc_origin,
    issuer: oidc_issuer,
    standalone_enrollment: System.get_env("IXWAY_OIDC_STANDALONE_ENROLLMENT") == "true",
    connection_parameter: System.get_env("IXWAY_OIDC_CONNECTION_PARAMETER"),
    client_id: oidc_client,
    mfa_acrs: oidc_acrs,
    discovery_options: if(oidc_local, do: %{quirks: %{allow_unsafe_http: true}}, else: %{})

  config :ueberauth_oidcc,
         :providers,
         Enum.map([:oidc, :oidc_step_up], fn provider ->
           {provider,
            [
              client_id: oidc_client,
              client_secret: oidc_secret,
              redirect_uri: oidc_origin <> "/auth/#{provider}/callback"
            ]}
         end)
end

# Sign-in helper only; inference and token renewal remain BEAM-owned. A release
# may bundle Codex or supply its native executable here. No browser input may
# select a program, directory or OAuth origin.
config :ixway, :codex_login_executable, System.get_env("IXWAY_CODEX_LOGIN_EXECUTABLE")

config :ixway, Ixway.Gateway.ClaudeSubscriptionRelay,
  models:
    "IXWAY_CLAUDE_SUBSCRIPTION_MODELS"
    |> System.get_env("")
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "")),
  raw_capture: System.get_env("IXWAY_CLAUDE_SUBSCRIPTION_RAW_CAPTURE") == "true"

# Only explicitly named proxy addresses may supply authentication client IPs.
# Keep this separate from conn.remote_ip, used by internal/metrics trust checks.
auth_proxy_specs =
  case System.get_env("IXWAY_AUTH_TRUSTED_PROXIES") do
    value when value in [nil, ""] -> []
    value -> String.split(value, ",", trim: false)
  end

if length(auth_proxy_specs) > 64,
  do: raise("IXWAY_AUTH_TRUSTED_PROXIES supports at most 64 proxy networks")

auth_proxy_networks =
  Enum.map(auth_proxy_specs, fn spec ->
    parts = spec |> String.trim() |> String.split("/", parts: 2)

    with [address | mask] <- parts,
         false <- String.contains?(address, "%"),
         {:ok, ip} <- :inet.parse_strict_address(String.to_charlist(address)),
         width = if(tuple_size(ip) == 4, do: 32, else: 128),
         {prefix, ""} <- if(mask == [], do: {width, ""}, else: Integer.parse(hd(mask))),
         true <- prefix in 1..width do
      case ip do
        {0, 0, 0, 0, 0, 65_535, first, last} when prefix in 97..128 ->
          {{div(first, 256), rem(first, 256), div(last, 256), rem(last, 256)}, prefix - 96}

        {0, 0, 0, 0, 0, 65_535, _, _} ->
          raise "IXWAY_AUTH_TRUSTED_PROXIES IPv4-mapped networks require prefixes 97 through 128"

        _ ->
          {ip, prefix}
      end
    else
      _ ->
        raise "IXWAY_AUTH_TRUSTED_PROXIES requires IPv4/IPv6 addresses or CIDRs with nonzero prefixes"
    end
  end)

config :ixway, :auth_trusted_proxies, auth_proxy_networks

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
# Durable secret encryption has separate custody from browser sessions. Key
# values are base64-encoded 32-byte random material; IDs are safe to inventory.
# Old roots are read-only compatibility inputs until a verified rotation.
parse_encryption_keys = fn encoded ->
  with {:ok, keys} when is_map(keys) <- Jason.decode(encoded) do
    Map.new(keys, fn {id, value} ->
      valid_id =
        is_binary(id) and id not in ["legacy", "invalid"] and
          Regex.match?(~r/^[a-zA-Z0-9_.-]{1,64}$/, id)

      case if(is_binary(value), do: Base.decode64(value), else: :error) do
        {:ok, key} when byte_size(key) == 32 and valid_id -> {id, key}
        _ -> raise "IXWAY_ENCRYPTION_KEYS requires named base64 32-byte keys"
      end
    end)
  else
    _ -> raise "IXWAY_ENCRYPTION_KEYS must be a JSON object of named keys"
  end
end

encryption_input = System.get_env("IXWAY_ENCRYPTION_KEYS")

encryption_config =
  cond do
    encryption_input not in [nil, ""] ->
      keys = parse_encryption_keys.(encryption_input)
      current = System.get_env("IXWAY_ENCRYPTION_CURRENT_KEY")

      unless Map.has_key?(keys, current),
        do: raise("IXWAY_ENCRYPTION_CURRENT_KEY must name a configured key")

      [current: current, keys: keys]

    config_env() == :dev ->
      path = Path.expand(".ixway-encryption-keys.json")

      unless File.exists?(path) do
        content =
          Jason.encode!(%{"development-v1" => Base.encode64(:crypto.strong_rand_bytes(32))})

        case File.open(path, [:write, :exclusive, :sync]) do
          {:ok, file} ->
            try do
              :ok = File.chmod(path, 0o600)
              :ok = IO.binwrite(file, content)
            after
              File.close(file)
            end

          {:error, :eexist} ->
            :ok

          {:error, _} ->
            raise "development encryption key file cannot be created"
        end
      end

      keys = File.read!(path) |> parse_encryption_keys.()
      [current: "development-v1", keys: keys]

    true ->
      nil
  end

if encryption_config do
  allow_legacy_reads =
    case System.get_env("IXWAY_ENCRYPTION_ALLOW_LEGACY_READS", "true") do
      "true" -> true
      "false" -> false
      _ -> raise "IXWAY_ENCRYPTION_ALLOW_LEGACY_READS must be true or false"
    end

  legacy_roots =
    case System.get_env("IXWAY_ENCRYPTION_LEGACY_ROOTS") do
      nil ->
        %{}

      encoded ->
        case Jason.decode(encoded) do
          {:ok, roots} when is_map(roots) ->
            if Enum.all?(roots, fn {id, root} ->
                 is_binary(id) and is_binary(root) and byte_size(root) >= 64
               end),
               do: roots,
               else: raise("IXWAY_ENCRYPTION_LEGACY_ROOTS requires named historical roots")

          _ ->
            raise "IXWAY_ENCRYPTION_LEGACY_ROOTS must be a JSON object"
        end
    end

  config :ixway,
         :encryption_keyring,
         encryption_config
         |> Keyword.put(:legacy_roots, legacy_roots)
         |> Keyword.put(:allow_legacy_reads, allow_legacy_reads)
end

#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/ixway start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :ixway, IxwayWeb.Endpoint, server: true
end

config :ixway, IxwayWeb.Endpoint, http: [port: String.to_integer(System.get_env("PORT", "4000"))]

if System.get_env("IXWAY_EXPERIMENT_ROADRUNNER") == "true" do
  # Roadrunner defaults to HTTP/1.1. Match Bandit's HTTP/2 support and
  # dual-stack binding on the production IPv6 wildcard.
  roadrunner = %{protocols: [:http1, :http2]}

  roadrunner =
    if config_env() == :prod, do: Map.put(roadrunner, :ipv6_v6only, false), else: roadrunner

  config :ixway, IxwayWeb.Endpoint,
    adapter: Roadrunner.PhoenixAdapter,
    http: [roadrunner: roadrunner]
else
  # Ixway.Drain gives in-flight requests their grace period before the endpoint
  # stops. Do not add a second grace period for each Thousand Island acceptor
  # after that deadline (ADR-0176).
  config :ixway, IxwayWeb.Endpoint,
    http: [thousand_island_options: [shutdown_timeout: :brutal_kill]]
end

# Graceful shutdown (ADR-0176): how long a stopping node waits for its
# in-flight gateway requests while readiness answers 503 `draining`. Keep it
# below the orchestrator's termination grace minus any preStop sleep, with a
# few seconds' margin for the observation flush and the phases after the
# endpoint (docs/deployment.md). 0 disables the wait.
case System.get_env("IXWAY_DRAIN_TIMEOUT_MS") do
  value when value in [nil, ""] ->
    :ok

  value ->
    case Integer.parse(String.trim(value)) do
      {ms, ""} when ms >= 0 -> config :ixway, :drain_timeout_ms, ms
      _ -> raise "IXWAY_DRAIN_TIMEOUT_MS must be a non-negative integer (milliseconds)"
    end
end

# Bounds on the stored-Responses ownership record each node holds in memory
# (`Ixway.Gateway.StoredResponses`). Past either, the oldest ids are forgotten
# and pass unchecked.
for {variable, key} <- [
      {"IXWAY_STORED_RESPONSE_MAX_IDS", :max_ids},
      {"IXWAY_STORED_RESPONSE_WINDOW_DAYS", :window_days}
    ],
    value = System.get_env(variable),
    value != "" do
  case Integer.parse(String.trim(value)) do
    {number, ""} when number > 0 ->
      config :ixway, Ixway.Gateway.StoredResponses, [{key, number}]

    _ ->
      raise "#{variable} must be a positive integer"
  end
end

# Translated-egress pool shape (config.exs says why it is one shard). ReqLLM
# starts its pool before ixway's settings cache exists, so unlike the
# passthrough pool's `egress.pool_*` settings these are environment-only and
# take effect at boot.
#
# The pool is stated whole because it carries the connection-time egress
# check (ADR-0252 decision 4): every connection resolves through
# `Ixway.EgressGuard.TCP`, which re-checks a host a managed customer named
# and leaves every other host to `:inet_tcp`. ReqLLM's own pool defaults
# carry no connection options, so naming `pools` is the only way in; the
# shape is otherwise exactly the one `stream_pool_*` declares.
translation_pool =
  for {variable, key} <- [
        {"IXWAY_TRANSLATION_POOL_SIZE", :stream_pool_size},
        {"IXWAY_TRANSLATION_POOL_COUNT", :stream_pool_count}
      ],
      into: %{} do
    case System.get_env(variable) do
      value when value not in [nil, ""] ->
        {key, String.to_integer(value)}

      _unset ->
        {key,
         Application.get_env(:req_llm, key, %{stream_pool_size: 128, stream_pool_count: 1}[key])}
    end
  end

config :req_llm,
  stream_pool_size: translation_pool.stream_pool_size,
  stream_pool_count: translation_pool.stream_pool_count,
  finch: [
    pools: %{
      default: [
        protocols: Application.get_env(:req_llm, :stream_pool_protocols, [:http1]),
        size: translation_pool.stream_pool_size,
        count: translation_pool.stream_pool_count,
        conn_opts: [transport_opts: [tcp_module: Ixway.EgressGuard.TCP]]
      ]
    }
  ]

# Automation-facing administration. The token is infrastructure-owned and is
# never persisted; when absent the API exists but fails closed with 401.
admin_api_token = System.get_env("IXWAY_ADMIN_TOKEN")

# The shipped example value is public knowledge; a deployment that copied the
# example file unchanged would be administered by anyone who has read it.
if is_binary(admin_api_token) and String.starts_with?(admin_api_token, "replace-with") do
  raise "IXWAY_ADMIN_TOKEN is still the placeholder from the example file. " <>
          "Generate a real secret, for example: openssl rand -base64 32"
end

config :ixway, :admin_api_token, admin_api_token

# Financial authority belongs to deployment configuration, outside mutable
# operator settings. Invalid configuration refuses boot rather than granting
# self-hosted privileges to a hosted installation.
billing_mode =
  case System.get_env("IXWAY_BILLING_MODE", "self_hosted") do
    "self_hosted" -> :self_hosted
    "hosted" -> :hosted
    _ -> raise "IXWAY_BILLING_MODE must be self_hosted or hosted"
  end

billing_grants = System.get_env("IXWAY_BILLING_GRANTS", "{}") |> Jason.decode!()

unless is_map(billing_grants) and
         Enum.all?(billing_grants, fn {scope, actors} ->
           match?({:ok, _}, Ecto.UUID.cast(scope)) and is_map(actors) and
             Enum.all?(actors, fn {actor, actions} ->
               is_binary(actor) and String.starts_with?(actor, ["user:", "service:"]) and
                 is_list(actions) and
                 Enum.all?(
                   actions,
                   &(&1 in ~w(view propose customer_approve platform_approve activate retire))
                 )
             end)
         end),
       do: raise("IXWAY_BILLING_GRANTS must map project IDs to actors and financial permissions")

config :ixway, Ixway.Billing.Authority, mode: billing_mode, grants: billing_grants

if config_env() == :dev do
  # Reload browser tabs when matching files change.
  config :ixway, IxwayWeb.Endpoint,
    live_reload: [
      web_console_logger: true,
      patterns: [
        # Static assets, except user uploads
        ~r"priv/static/(?!uploads/).*\.(js|css|png|jpeg|jpg|gif|svg)$"E,
        # Gettext translations
        ~r"priv/gettext/.*\.po$"E,
        # Router, Controllers, LiveViews and LiveComponents
        ~r"lib/ixway_web/router\.ex$"E,
        ~r"lib/ixway_web/(controllers|live|components)/.*\.(ex|heex)$"E
      ]
    ]
end

# Turn-insight extraction (ADR-0030). Off unless a backend is
# named: labeling spends tokens on the operator's behalf, so absence of a
# complete opt-in means it does not run. Enable by setting
# IXWAY_EXTRACT_BACKEND and a model, or by saving them in Settings ›
# Intelligence (the environment outranks the store), then backfill with
# `mix ixway.extract`.
#
# Local-first: the default base_url points at a local OpenAI-compatible
# engine (Ollama's /v1), and the task probes it — no engine present means
# extraction stays silently off. **Any remote base_url is a data-egress
# decision**: turn digests contain real prompt text, and redacting them
# would destroy exactly the signal being extracted (ADR-0030) — pointing
# this at a cloud endpoint sends that text there, on purpose.
#
#   IXWAY_EXTRACT_BACKEND   openai | anthropic | self
#   IXWAY_EXTRACT_MODEL     required; any model runs, and label quality is
#                           the operator's to judge (ADR-0030)
#   IXWAY_EXTRACT_BASE_URL  openai: includes /v1 (default Ollama's
#                           http://localhost:11434/v1); anthropic: bare host
#   IXWAY_EXTRACT_API_KEY   optional — local engines want none
#   IXWAY_EXTRACTION_KEY    compatibility for a remote self gateway: a virtual key minted with
#                           `mix ixway.gen.key --name labeler --role
#                           extraction`. The role is the loop rule: the
#                           Same-node self calls use a memory-only role
#                           assertion and need the active role key, but not
#                           this plaintext token. The gateway classifies the traffic ixway_extraction,
#                           excluded from threads and from eligibility.
#   IXWAY_EXTRACT_CALL_TOP_N  the sampled call tier's size knob: label each
#                           session's top-N calls by attributed tokens
#                           (default 3). Errored calls are always labeled.
#   IXWAY_EXTRACT_CALL_TOOLS  comma-separated tool names whose calls are
#                           always labeled (e.g. "Bash,Agent"); default none
#   IXWAY_EXTRACT_THINKING  "false" asks the engine not to reason before
#                           answering. Unset leaves the model's own default
#                           alone. This is a cost knob, not a quality one: a
#                           label is one line of prose, so reasoning tokens
#                           are spent and then discarded — the pipeline keeps
#                           only the JSON. Measured on a 32.9B MoE with
#                           thinking on by default, a call label took 10-15s
#                           and 0.49s with it off, for the same label. It
#                           also protects the anthropic/self path's 1024
#                           `max_tokens`, which reasoning can exhaust before
#                           the answer starts (observed truncating 2.3% of
#                           labels on qwen3.8).
#   IXWAY_EXTRACT_SESSIONS  session tier: enabled by default once a backend is
#                           configured (ADR-0279). Set "false" to disable it
#                           independently of ephemeral analysis. Session inputs
#                           include turn summaries and the opening line; choose
#                           the backend with that disclosure in mind.
#                           Backfill with `mix ixway.extract --sessions`.
#
# `self` loops back through this gateway — routing, settlement, and spend
# netting all apply to the labeling calls themselves; it needs no base_url
# (the running endpoint's own URL) and no provider credential.
extract_backend =
  case System.get_env("IXWAY_EXTRACT_BACKEND") do
    nil ->
      nil

    "openai" ->
      :openai

    "anthropic" ->
      :anthropic

    "self" ->
      :self

    # The tiered ladder (Ixway.Intel.Ladder): the local embedding rung
    # answers what it can, IXWAY_EXTRACT_ESCALATION names the rung for the
    # rest. Requires the intel embedder configured besides, or it resolves
    # off.
    "ladder" ->
      :ladder

    other ->
      raise "IXWAY_EXTRACT_BACKEND must be openai, anthropic, self, or ladder; got #{other}"
  end

if extract_backend do
  # The ladder's escalation rung, resolved from the same keys the top-level
  # backends use. `self` escalations present IXWAY_CLASSIFICATION_KEY — a key
  # minted `mix ixway.gen.key --role classification` — so escalation spend
  # settles as `ixway_classification`, countable apart from the labeler's own.
  extract_escalation =
    case System.get_env("IXWAY_EXTRACT_ESCALATION") do
      nil ->
        nil

      "openai" ->
        :openai

      "anthropic" ->
        :anthropic

      "self" ->
        :self

      other ->
        raise "IXWAY_EXTRACT_ESCALATION must be openai, anthropic, or self; got #{other}"
    end

  # The Ollama default fits only the openai shape; an anthropic backend with
  # no explicit base_url resolves off rather than at a mis-shapen URL. The
  # ladder inherits it when its escalation is the openai shape.
  default_base_url =
    if extract_backend == :openai or extract_escalation == :openai,
      do: "http://localhost:11434/v1"

  # Three states, not two: unset means "say nothing and let the model decide",
  # which is not the same claim as "think".
  extract_thinking =
    case System.get_env("IXWAY_EXTRACT_THINKING") do
      nil -> nil
      "false" -> false
      "true" -> true
      other -> raise "IXWAY_EXTRACT_THINKING must be true or false; got #{other}"
    end

  config :ixway, Ixway.Observe.Extract,
    backend: extract_backend,
    escalation: extract_escalation,
    base_url: System.get_env("IXWAY_EXTRACT_BASE_URL") || default_base_url,
    model: System.get_env("IXWAY_EXTRACT_MODEL"),
    api_key: System.get_env("IXWAY_EXTRACT_API_KEY"),
    gateway_key: System.get_env("IXWAY_EXTRACTION_KEY"),
    classification_key: System.get_env("IXWAY_CLASSIFICATION_KEY"),
    call_top_n: String.to_integer(System.get_env("IXWAY_EXTRACT_CALL_TOP_N") || "3"),
    call_tools: String.split(System.get_env("IXWAY_EXTRACT_CALL_TOOLS") || "", ",", trim: true),
    # ADR-0279: configuring a backend enables both tiers unless separately
    # disabled. Capture controls storage, not permission to send prompt digests.
    session_tier: System.get_env("IXWAY_EXTRACT_SESSIONS", "true") == "true",
    ephemeral: System.get_env("IXWAY_EXTRACT_EPHEMERAL", "true") == "true",
    thinking: extract_thinking,
    # How long a turn must be quiet before accretion's scheduled label fires
    # (ADR-0039). Not zero: a turn's assistant reply and tool results arrive
    # on later requests, so labeling on birth describes one user message and
    # buys a fresh label — and a superseded row — for every request after it.
    # Raising it delays labels and cuts re-labels; lowering it does the
    # reverse.
    turn_idle_ms: String.to_integer(System.get_env("IXWAY_EXTRACT_TURN_IDLE_MS") || "120000")
end

# The local tokenizer (ADR-0071). Pinned in config.exs and **on by default**,
# so a deployment gets the tier without naming anything; what follows only
# overrides it.
#
# This is a *weight*, not a price. A span's total is billed truth already; the
# only thing estimated is the split between the blocks inside it, and a real
# tokenizer gets that ratio far closer than a chars-per-token average does.
# It is deliberately not exactness — Anthropic does not publish its vocabulary,
# so these rows settle as `local_tokenizer`, outside the measured set, and
# `mix ixway.enrich` (ADR-0028) stays the only path to a count the provider
# agrees with. Off, attribution falls back to `Ixway.Observe.TokenEstimate`
# and loses nothing it had.
#
#   IXWAY_TOKENIZER           "off" disables the tier entirely
#   IXWAY_TOKENIZER_REPO      HF repo id carrying a tokenizer.json; naming one
#                             REQUIRES IXWAY_TOKENIZER_REVISION with it, since
#                             a repo without a hash is a moving vocabulary
#   IXWAY_TOKENIZER_REVISION  a commit hash, never a branch
#   IXWAY_TOKENIZER_FILE      a tokenizer.json on disk instead, for air-gapped
#                             installs; takes precedence over the repo form
#   IXWAY_TOKENIZER_CACHE_DIR explicit download cache for the repo form
tokenizer_overrides =
  [
    repo: System.get_env("IXWAY_TOKENIZER_REPO"),
    revision: System.get_env("IXWAY_TOKENIZER_REVISION"),
    file: System.get_env("IXWAY_TOKENIZER_FILE"),
    cache_dir: System.get_env("IXWAY_TOKENIZER_CACHE_DIR")
  ]
  |> Enum.reject(fn {_key, value} -> is_nil(value) end)

cond do
  System.get_env("IXWAY_TOKENIZER") == "off" ->
    # `enabled: false`, not `[]`: Config deep-merges keyword lists, so an
    # empty one merges with the shipped pin and turns nothing off.
    config :ixway, Ixway.Observe.Tokenizer, enabled: false

  # Naming a repo replaces the shipped pin outright rather than merging with
  # it: inheriting the default revision under someone else's repo id would
  # resolve a hash that does not exist there, or worse, one that does.
  tokenizer_overrides[:repo] || tokenizer_overrides[:file] ->
    config :ixway, Ixway.Observe.Tokenizer, tokenizer_overrides

  tokenizer_overrides != [] ->
    config :ixway,
           Ixway.Observe.Tokenizer,
           Keyword.merge(
             Application.get_env(:ixway, Ixway.Observe.Tokenizer, []),
             tokenizer_overrides
           )

  true ->
    :ok
end

# Local intelligence (ADR-0023). Off unless the embedder is named
# WITH a pinned model revision: the revision is part of every fingerprint's
# identity, so there is deliberately no "latest" default to fall into. The
# embedding model runs under Nx.Serving inside this deployment — no tokens are
# spent and nothing goes to a provider to be embedded. Note "deployment", not
# "node": with IXWAY_INTEL_SERVE=false the redacted digest crosses distributed
# Erlang to a peer's serving. Two knobs below are more than compute:
#
#   * IXWAY_INTEL_CONTRIBUTE=true consents to DP-noised fingerprints leaving
#     for the configured sidecar module — in *either* direction, because
#     asking the registry for a score puts the same bytes on the wire as
#     contributing one. Fingerprints are redacted, quantized, and noised —
#     that pipeline is the whole point, and `Ixway.Intel.Sidecar` documents
#     exactly what it is and is not worth — but sending them is still a
#     statement about your prompts, so it is its own opt-in and never
#     inherited from merely naming a sidecar.
#   * IXWAY_EXTRACT_BACKEND=ladder (over in the extraction block) routes
#     label escalations through Ixway.Intel.Ladder; the escalation rung uses
#     the extraction backend config and spends what that backend spends.
#
#   IXWAY_INTEL_EMBEDDER        "serving" (Bumblebee under Nx.Serving) — the
#                               only wired value; module atoms are a code
#                               seam, not an env value
#   IXWAY_INTEL_MODEL_REPO      HF repo id (default
#                               sentence-transformers/all-MiniLM-L6-v2)
#   IXWAY_INTEL_MODEL_REVISION  required — a commit hash, never a branch
#                               (ADR-0023); the default repo's evaluated
#                               revision is
#                               1110a243fdf4706b3f48f1d95db1a4f5529b4d41
#   IXWAY_INTEL_CACHE_DIR       explicit weights cache (default: XDG user
#                               cache, ixway/models); pre-seed it for
#                               air-gapped installs (docs/deployment.md)
#   IXWAY_INTEL_OFFLINE         "true" refuses network even on a cache miss
#   IXWAY_INTEL_SERVE           "false" makes this node a consumer only — it
#                               reaches a peer's serving over the cluster
#   IXWAY_INTEL_LADDER_THRESHOLD  cosine confidence the local rung must
#                               clear before it answers without escalating
intel_embedder =
  case System.get_env("IXWAY_INTEL_EMBEDDER") do
    nil -> nil
    "serving" -> :serving
    other -> raise "IXWAY_INTEL_EMBEDDER must be \"serving\", got: #{inspect(other)}"
  end

if intel_embedder do
  config :ixway, Ixway.Intel,
    embedder: intel_embedder,
    model_repo:
      System.get_env("IXWAY_INTEL_MODEL_REPO") || "sentence-transformers/all-MiniLM-L6-v2",
    model_revision: System.get_env("IXWAY_INTEL_MODEL_REVISION"),
    cache_dir: System.get_env("IXWAY_INTEL_CACHE_DIR"),
    offline: System.get_env("IXWAY_INTEL_OFFLINE") == "true",
    serve: System.get_env("IXWAY_INTEL_SERVE") != "false",
    contribute: System.get_env("IXWAY_INTEL_CONTRIBUTE") == "true",
    ladder_threshold: String.to_float(System.get_env("IXWAY_INTEL_LADDER_THRESHOLD") || "0.85"),
    turn_idle_ms: String.to_integer(System.get_env("IXWAY_INTEL_TURN_IDLE_MS") || "120000")
end

# How long a conversation must be quiet before the session tier will describe
# it (ADR-0040). Deliberately *not* `Identity.idle_boundary_seconds/0`, which
# is 24 hours because it answers a different question — whether a new request
# continues this conversation or starts a fresh one. Gating summaries on that
# meant no session was ever described until a day after its last request, so
# the unlabeled set was always exactly the last day's work.
config :ixway, Ixway.Observe.Sessions,
  settle_after_seconds:
    String.to_integer(System.get_env("IXWAY_SESSION_SETTLE_SECONDS") || "1800")

# Node discovery. The strategy is deliberately runtime config so a single
# release can cluster differently per deployment: Kubernetes uses the API
# server, a flat homelab network uses Gossip, and Fly.io can stay on the
# DNSCluster query below instead.
#
#     config :libcluster,
#       topologies: [
#         ixway: [
#           strategy: Cluster.Strategy.Kubernetes,
#           config: [
#             mode: :hostname,
#             kubernetes_node_basename: "ixway",
#             kubernetes_selector: "app=ixway",
#             kubernetes_namespace: System.get_env("POD_NAMESPACE", "default")
#           ]
#         ]
#       ]
#
# For a flat homelab network, Gossip needs no config at all:
#
#     config :libcluster, topologies: [ixway: [strategy: Cluster.Strategy.Gossip]]
#
# Clustered nodes also need a shared Erlang cookie and RELEASE_DISTRIBUTION=name,
# which your release tooling sets. Leaving `topologies` empty (the default in
# config.exs) runs ixway as a single node.

if config_env() == :prod do
  database_url =
    System.get_env("DATABASE_URL") ||
      if(password = System.get_env("IXWAY_COMPOSE_DB_PASSWORD"),
        do: "ecto://ixway:" <> URI.encode(password, &URI.char_unreserved?/1) <> "@postgres/ixway"
      ) ||
      raise """
      environment variable DATABASE_URL is missing.
      For example: ecto://USER:PASS@HOST/DATABASE
      """

  maybe_ipv6 = if System.get_env("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []

  # Derive runs durable Oban work for every settled request: its
  # concurrency has to scale with request rate or the oban_jobs backlog grows
  # without bound. The jobs are I/O-bound, so this is cheap parallelism — but
  # every worker holds a pool connection, so the pool below is sized from
  # this list.
  #
  # This is production's *complete* queue list. `config.exs` deliberately
  # states its queues for dev and test only: `Config` deep-merges keyword
  # lists, so a list there was unioned with this one rather than replaced by
  # it, and production ran every queue in both.
  #
  # `extract` is always listed, because the labeling backend is a runtime
  # setting: `extract.backend` can be saved in Configure as well as named by
  # IXWAY_EXTRACT_BACKEND, and a queue listed only for the environment
  # variable left a backend saved in the store with jobs nothing ran. A node
  # that cannot label still takes no labeling work: `ConfiguredOban` starts
  # the queue paused while no backend is named, and `RuntimeSettings` resumes
  # or pauses it when the setting changes. The worker snoozes rather than
  # cancels if a job reaches it anyway (`Ixway.Observe.Extract.Worker`).
  # Single slot for the reason `config.exs` gives: one in-flight labeling
  # call is the pacing. `intel` stays on
  # everywhere because the nightly `Ixway.Intel.ClusterWorker` cron job lands
  # on it and skips quietly where no embedder is configured; with the queue
  # off, those jobs would wait forever. Two slots — the second in-flight job
  # is what lets a configured serving batch.
  #
  # Each limit reads the same variable its `jobs.*_concurrency` setting does,
  # so the pool default below tracks an environment override. A limit saved
  # in the settings UI instead is applied after boot and does not resize the
  # pool: raise POOL_SIZE with it.
  queue_limit = fn variable, default ->
    String.to_integer(System.get_env(variable) || Integer.to_string(default))
  end

  oban_queues =
    [
      default: queue_limit.("IXWAY_DEFAULT_CONCURRENCY", 10),
      efficiency: 1,
      derive: queue_limit.("DERIVE_CONCURRENCY", 20),
      intel: queue_limit.("IXWAY_INTEL_CONCURRENCY", 2),
      route_advisory: 2,
      system_one: 2,
      inference_batch: queue_limit.("IXWAY_INFERENCE_BATCH_CONCURRENCY", 2),
      extract: queue_limit.("IXWAY_EXTRACT_CONCURRENCY", 1)
    ]

  config :ixway, Oban, queues: oban_queues

  derive_batch_size =
    case System.get_env("IXWAY_DERIVE_BATCH_SIZE", "1") do
      "auto" -> :auto
      size when size in ["1", "2", "3", "4"] -> String.to_integer(size)
      _ -> raise ArgumentError, "IXWAY_DERIVE_BATCH_SIZE must be auto or between 1 and 4"
    end

  config :ixway, Ixway.Observe.DeriveBatch, derive_batch_size

  derive_input_batch_size =
    case System.get_env("IXWAY_DERIVE_INPUT_BATCH_SIZE", "1") do
      size when size in ["1", "2", "4", "8"] -> String.to_integer(size)
      _ -> raise ArgumentError, "IXWAY_DERIVE_INPUT_BATCH_SIZE must be 1, 2, 4, or 8"
    end

  config :ixway, Ixway.Observe.DeriveInputReader, derive_input_batch_size

  # Every Oban slot can hold a connection, and so can the observation-plane
  # Writer's pinned batch checkout, Oban's plugins, Overview reconciles and
  # LiveView reads. So the default is the queue slots plus headroom for the
  # rest rather than a constant: a constant fell behind the queues twice, and
  # an undersized pool fails two systems away from its cause — the Writer
  # queues behind derive jobs and the observation plane falls behind at
  # exactly the moment it is busiest. POOL_SIZE overrides it.
  # Mind Postgres's `max_connections` across nodes: nodes × pool must fit.
  pool_headroom = 10

  # The observation writer stores each batch's blocks and captures across
  # this many connections at once, with its two rollup upserts beside them
  # (`observe.write_concurrency`, ADR-0143).
  observe_write_connections = queue_limit.("IXWAY_OBSERVE_WRITE_CONCURRENCY", 4) + 2

  default_pool_size =
    Enum.sum(Keyword.values(oban_queues)) + observe_write_connections + pool_headroom

  database_ssl =
    case System.get_env("IXWAY_DATABASE_SSL", "false") do
      "false" ->
        false

      "true" ->
        # Ecto URL query options override repo configuration. Do not allow a
        # second, conflicting transport policy on either pool.
        for url <- [database_url, System.get_env("QUERY_DATABASE_URL")], not is_nil(url) do
          uri = URI.parse(url)

          unless is_binary(uri.host) and uri.host != "" and is_nil(uri.query),
            do: raise("verified database TLS requires a URL hostname and no URL query options")
        end

        ca_file =
          System.get_env("IXWAY_DATABASE_CA_FILE") ||
            raise "IXWAY_DATABASE_CA_FILE is required for verified database TLS"

        with {:ok, pem} <- File.read(ca_file),
             certificates when certificates != [] <- :public_key.pem_decode(pem) do
          unless Enum.any?(certificates, &match?({:Certificate, _, _}, &1)),
            do: raise("IXWAY_DATABASE_CA_FILE must contain a PEM certificate")
        else
          _ -> raise "IXWAY_DATABASE_CA_FILE must be a readable PEM CA bundle"
        end

        # Postgrex derives SNI/hostname independently from each connection's
        # resolved URL. Do not pin the primary hostname onto the query replica.
        [
          verify: :verify_peer,
          cacertfile: String.to_charlist(ca_file),
          depth: 10,
          customize_hostname_check: [
            match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
          ]
        ]

      _ ->
        raise "IXWAY_DATABASE_SSL must be true or false"
    end

  config :ixway, Ixway.Repo,
    ssl: database_ssl,
    url: database_url,
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "#{default_pool_size}"),
    # For machines with several cores, consider starting multiple pools of `pool_size`
    # pool_count: 4,
    socket_options: maybe_ipv6

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  # Every absolute link (sign-in and invite mail, harness base URLs) is built
  # from this origin. IXWAY_PUBLIC_URL names it whole, so a loopback install
  # can hand out http://localhost:4000 links. Without it, PHX_HOST is served
  # as HTTPS on 443 by the proxy in front. `Ixway.PublicOrigin` warns at boot
  # when the origin is plain HTTP anywhere but loopback.
  endpoint_url =
    case System.get_env("IXWAY_PUBLIC_URL", "") do
      "" ->
        [host: System.get_env("PHX_HOST") || "example.com", port: 443, scheme: "https"]

      public_url ->
        uri = URI.parse(public_url)

        unless uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" and
                 uri.userinfo == nil and uri.query == nil and uri.fragment == nil and
                 uri.path in [nil, "", "/"],
               do:
                 raise(
                   "IXWAY_PUBLIC_URL must be an http:// or https:// origin such as " <>
                     "https://ixway.example.com or http://localhost:4000, with no path, " <>
                     "query or credentials"
                 )

        [host: uri.host, port: uri.port, scheme: uri.scheme]
    end

  config :ixway, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  config :ixway, IxwayWeb.Endpoint,
    url: endpoint_url,
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      # See the documentation on https://bandit.hexdocs.pm/Bandit.html#t:options/0
      # for details about using IPv6 vs IPv4 and loopback vs public addresses.
      ip: {0, 0, 0, 0, 0, 0, 0, 0}
    ],
    secret_key_base: secret_key_base

  # Metrics exposition (ADR-0019). `/metrics` is on by default and, with no
  # token set, serves only peers on loopback or a private range — which is
  # the right default for a Kubernetes or homelab scrape and the wrong one
  # the moment a reverse proxy is in front, because then every peer *is* the
  # proxy. Behind a proxy, set IXWAY_METRICS_SCRAPE_TOKEN.
  #
  # OTLP push is off unless an endpoint is set. OTEL_EXPORTER_OTLP_ENDPOINT
  # is the standard variable name, so a collector already wired for other
  # services needs nothing new here.
  config :ixway, Ixway.Metrics,
    enabled: System.get_env("IXWAY_METRICS_ENABLED", "true") == "true",
    scrape_token: System.get_env("IXWAY_METRICS_SCRAPE_TOKEN"),
    otlp: [
      endpoint:
        System.get_env("IXWAY_OTLP_ENDPOINT") || System.get_env("OTEL_EXPORTER_OTLP_ENDPOINT"),
      service_name: System.get_env("OTEL_SERVICE_NAME", "ixway"),
      interval_ms: String.to_integer(System.get_env("IXWAY_OTLP_INTERVAL_MS", "15000"))
    ]

  trace_export_headers =
    if System.get_env("IXWAY_TRACE_EXPORT_BEARER_TOKEN") do
      [{"authorization", {:bearer_env, "IXWAY_TRACE_EXPORT_BEARER_TOKEN"}}]
    else
      []
    end

  config :ixway, Ixway.Execution.Export,
    endpoint: System.get_env("IXWAY_TRACE_EXPORT_ENDPOINT"),
    headers: trace_export_headers

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :ixway, IxwayWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://plug.hexdocs.pm/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :ixway, IxwayWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.

  # ## Configuring the mailer
  #
  # Account creation and login are passwordless-capable: the confirmation and
  # magic-link emails carry one-time tokens, so with no mailer there is no way
  # into a fresh deployment. That is why `log` is the default rather than an
  # error — unlike a proxy provider, mail is not on the request path, and a
  # missing MAILER_* must never keep the gateway from booting.
  #
  #   - `log` (default) — keeps the latest message per recipient in the
  #     private, volatile operator mailbox for five minutes. Retrieve it with
  #     `Ixway.Release.take_local_mail/1` through the trusted release shell;
  #     account tokens never go to the server log. The login page points the
  #     operator at that mailbox.
  #
  #   - a provider name from the map below — delivery through that provider's
  #     HTTP API over the Req client `config/prod.exs` already configures.
  #     Needs MAILER_API_KEY and MAILER_FROM (plus MAILER_DOMAIN for mailgun).
  #
  # No SMTP and no SES: both would mean a new dependency (`gen_smtp`,
  # `ex_aws`) for a surface this project does not otherwise use. Adding
  # another Swoosh API adapter here is one line in the map.
  mailer_adapters = %{
    "resend" => Swoosh.Adapters.Resend,
    "brevo" => Swoosh.Adapters.Brevo,
    "postmark" => Swoosh.Adapters.Postmark,
    "sendgrid" => Swoosh.Adapters.Sendgrid,
    "mailgun" => Swoosh.Adapters.Mailgun
  }

  # An unset variable and one set to the empty string mean the same thing
  # here, and `System.get_env/1` distinguishes them: `""` is truthy, so a bare
  # `||` would let `MAILER_API_KEY=` through and hand Swoosh an empty key — a
  # boot that looks configured and fails at the first delivery. An env_file
  # with the keys present but blank is what a half-finished setup produces.
  mailer_env = fn name ->
    case System.get_env(name) do
      nil -> nil
      value -> if String.trim(value) == "", do: nil, else: String.trim(value)
    end
  end

  case mailer_env.("MAILER_ADAPTER") || "log" do
    "log" ->
      # Keep the persisted "log" setting usable for existing deployments.
      config :ixway, Ixway.Mailer, adapter: Ixway.Mailer.OperatorMailbox

    name when is_map_key(mailer_adapters, name) ->
      api_key =
        mailer_env.("MAILER_API_KEY") || raise("MAILER_ADAPTER=#{name} requires MAILER_API_KEY")

      # Required rather than defaulted: every provider rejects or junks mail
      # from a sender it has not verified, so there is no address that could
      # work by default.
      from =
        mailer_env.("MAILER_FROM") ||
          raise """
          MAILER_ADAPTER=#{name} requires MAILER_FROM — the address mail is sent from,
          which the provider must have verified. Either a bare address or
          MAILER_FROM=Ixway <ixway@your-domain.example>
          """

      # Either `Name <addr>` or a bare address.
      mailer_from =
        case Regex.run(~r/\A(.*)<(.+)>\z/, from) do
          [_, name_part, addr] -> {String.trim(name_part), String.trim(addr)}
          nil -> {"Ixway", from}
        end

      config :ixway, :mailer_from, mailer_from

      mailgun_domain =
        if name == "mailgun" do
          [domain: mailer_env.("MAILER_DOMAIN") || raise("mailgun requires MAILER_DOMAIN")]
        else
          []
        end

      config :ixway,
             Ixway.Mailer,
             [adapter: Map.fetch!(mailer_adapters, name), api_key: api_key] ++ mailgun_domain

    other ->
      raise """
      unknown MAILER_ADAPTER #{inspect(other)}.
      Supported: log (default), #{mailer_adapters |> Map.keys() |> Enum.join(", ")}
      """
  end
end
