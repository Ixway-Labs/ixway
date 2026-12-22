defmodule Ixway.Demo.Safety do
  @moduledoc """
  The boundary around a disposable, offline synthetic organization.

  One OSS database serves one organization. A project inside a working
  deployment is therefore not a demo isolation boundary. `configure/1` runs
  before the application or Repo starts, selects an explicitly named local
  demo database, and disables every automatic producer used by replay.

  Start the Repo alone, migrate, and call `authorize_seed/1` before starting
  the application. The first authorization requires an empty application
  database and writes a private `ixway_demo_manifest` table there. That table
  is deliberately absent from production migrations. Further authorizations
  must match its dataset and specification; its original clock is reused.
  There is no reset or database deletion operation.

  `validate_context/1` checks the connected database and the stored manifest
  again immediately before replay. A context is not an authorization token:
  supplying a map never bypasses those checks.
  """

  import Ecto.Query, only: [from: 2]

  alias Ixway.Accounts.OIDC
  alias Ixway.Demo.{Catalog, ExtractionBackend, Personas, Showcase, Topology}
  alias Ixway.Demo.GatewayRehearsalBoundary, as: GatewayBoundary
  alias Ixway.Execution.Project
  alias Ixway.Gateway.Registry
  alias Ixway.Gateway.UsagePolicy
  alias Ixway.Installation
  alias Ixway.Observe.Extract
  alias Ixway.Observe.UsageReceipts
  alias Ixway.Operator.Settings
  alias Ixway.Repo

  # Build identity belongs to the compiled module, never mutable application
  # configuration. Reading its persisted metadata keeps the boundary's return
  # contract valid for callers compiled in every environment.
  Module.register_attribute(__MODULE__, :demo_build_env, persist: true)
  @demo_build_env Mix.env()

  @manifest_table "ixway_demo_manifest"
  @always_empty_tables ~w(operator_secrets codex_accounts
                          applications telemetry_credentials app_spans app_traces
                          external_identities oidc_login_attempts management_receipts
                          managed_authority_snapshots managed_authority_principals
                          managed_ownership_state managed_owner_grants usage_receipts
                          usage_policy_state)
  @empty_tables ~w(users operator_settings gateway_requests principals org_units virtual_keys) ++
                  @always_empty_tables
  @manifest_lock 1_872_604_219
  @run_lock 1_872_604_220
  @connection_options ~w(hostname port username password database socket_dir ssl ssl_opts
                         socket_options connect_timeout parameters)a

  @type context :: %{
          database: String.t(),
          dataset_id: String.t(),
          anchored_at: DateTime.t(),
          specification: map()
        }

  @doc "Selects the isolated database and offline settings before any application startup."
  @spec configure(opts :: keyword()) :: :ok | {:error, atom() | tuple()}
  def configure(opts) do
    database = Keyword.get(opts, :database)
    repo = Application.get_env(:ixway, Repo, [])
    target = Keyword.put(repo, :database, database)

    with :ok <- development_only(),
         :ok <- stopped(),
         :ok <- external_environment(),
         :ok <- standalone_configuration(),
         :ok <- validate_target(target) do
      Application.put_env(
        :ixway,
        Repo,
        target
        |> Keyword.put(:pool, DBConnection.ConnectionPool)
        |> Keyword.put(:pool_size, 12)
      )

      Application.put_env(:ixway, :demo_runtime, %{database: database})

      Enum.each(offline_settings(), fn {app, key, value} ->
        Application.put_env(app, key, value)
      end)

      :ok
    end
  end

  @doc """
  Runs a complete import under a database-scoped, nonwaiting session lock.

  Call after creating the selected database and before migrations. The lock
  lives on its own one-connection Postgrex pool, so Repo may start and stop
  and the settlement writer may use every Repo connection. A competing run
  returns `{:error, :already_running}` without invoking the callback.

  Successful callbacks return `{:ok, result}`. Callback exceptions propagate
  after releasing the lock. The dedicated pool is linked to the caller and
  cannot restart its connection: losing that session aborts the run instead
  of silently continuing without its lock.
  """
  @spec with_run_lock(fun :: (-> result)) :: {:ok, result} | {:error, term()} when result: term()
  def with_run_lock(fun) when is_function(fun, 0) do
    with :ok <- development_only(),
         :ok <- runtime_configuration(),
         {:ok, config, database} <- configured_target(),
         {:ok, connection} <- open_lock_connection(config) do
      try do
        acquire_run_lock(connection, database, fun)
      after
        # A session close releases the advisory lock even if the callback
        # failed. No Repo checkout is held across callback execution.
        GenServer.stop(connection, :normal, 5_000)
      end
    end
  end

  defp configured_target do
    config = Application.get_env(:ixway, Repo, [])

    with %{database: expected} <- Application.get_env(:ixway, :demo_runtime),
         true <- config[:database] == expected,
         :ok <- connected_target(config) do
      {:ok, config, expected}
    else
      {:error, _reason} = error -> error
      _ -> {:error, :unowned_database}
    end
  end

  defp open_lock_connection(config) do
    options =
      config
      |> Keyword.take(@connection_options)
      |> Keyword.merge(
        pool_size: 1,
        backoff_type: :stop,
        max_restarts: 0,
        show_sensitive_data_on_connection_error: false
      )

    case Postgrex.start_link(options) do
      {:ok, connection} -> {:ok, connection}
      {:error, _reason} -> {:error, :lock_connection_unavailable}
    end
  end

  defp acquire_run_lock(connection, database, fun) do
    case Postgrex.query(
           connection,
           "SELECT current_database(), pg_try_advisory_lock($1)",
           [@run_lock]
         ) do
      {:ok, %{rows: [[^database, true]]}} ->
        try do
          {:ok, fun.()}
        after
          Postgrex.query(connection, "SELECT pg_advisory_unlock($1)", [@run_lock])
        end

      {:ok, %{rows: [[^database, false]]}} ->
        {:error, :already_running}

      {:ok, _other} ->
        {:error, :unowned_database}

      {:error, _reason} ->
        {:error, :lock_connection_unavailable}
    end
  end

  @doc false
  @spec offline_settings() :: [{atom(), atom(), term()}]
  def offline_settings do
    [
      {:ixway, :dns_cluster_query, nil},
      {:libcluster, :topologies, []},
      {:ixway, :warm_caches, false},
      {:ixway, :drain_timeout_ms, 0},
      {:ixway, Oban, Keyword.merge(options(Oban), queues: false, plugins: [])},
      {:ixway, Ixway.Gateway,
       Keyword.merge(options(Ixway.Gateway),
         backends: [],
         aliases: [],
         intents: [],
         baseline: nil,
         policies: [],
         raw_capture: true
       )},
      {:ixway, Extract, [backend: :off]},
      {:ixway, Ixway.Intel, [embedder: :off, serve: false, offline: true]},
      {:ixway, Ixway.Observe.Tokenizer, [enabled: false]},
      {:ixway, Ixway.Execution.Export, [endpoint: nil, headers: []]},
      {:ixway, Ixway.Mailer, [adapter: Swoosh.Adapters.Local]},
      # Deployment composition may otherwise start discovery or arbitrary
      # extension workers before the endpoint. Keep offline work standalone;
      # never overwrite the installation identity to make it fit the demo.
      {:ixway, OIDC, [enabled: false]},
      {:ixway, Ixway.Extensions, [module: nil]},
      {:ixway, UsagePolicy, [provider: nil]},
      {:ixway, UsageReceipts, [enabled: false]},
      {:ixway, Ixway.Metrics, Keyword.put(options(Ixway.Metrics), :otlp, endpoint: nil)},
      {:ixway, IxwayWeb.Endpoint,
       Keyword.merge(options(IxwayWeb.Endpoint),
         server: false,
         code_reloader: false,
         watchers: []
       )}
    ]
  end

  @doc "Rejects normal database names, connection URLs, and non-loopback database hosts."
  @spec validate_target(config :: keyword()) :: :ok | {:error, atom()}
  def validate_target(config) do
    cond do
      not demo_database?(config[:database]) -> {:error, :not_demo_database}
      not is_nil(config[:url]) -> {:error, :database_url_override}
      config[:hostname] not in ["localhost", "127.0.0.1", "::1"] -> {:error, :remote_database}
      not is_nil(config[:endpoints]) -> {:error, :database_endpoints_override}
      not is_nil(config[:socket]) -> {:error, :database_socket_override}
      true -> :ok
    end
  end

  @doc """
  Creates or reads the ownership manifest on the already migrated, Repo-only database.

  `:dataset_id` and a JSON-shaped `:specification` are required. An omitted
  `:anchored_at` chooses the current clock on the first run and the persisted
  clock thereafter. A supplied clock must match on subsequent runs.
  `:existing_only` refuses a database without a prior manifest, before any
  application table is read; use it before migrating an existing database.
  """
  @spec authorize_seed(opts :: keyword()) :: {:ok, context()} | {:error, term()}
  def authorize_seed(opts) do
    with :ok <- development_only(),
         :ok <- runtime_configuration(),
         {:ok, database} <- connected_database(),
         :ok <- standalone_database(),
         {:ok, requested} <- requested_manifest(opts) do
      Repo.transaction(fn ->
        Repo.query!("SELECT pg_advisory_xact_lock($1)", [@manifest_lock])
        ensure_manifest(database, requested, Keyword.get(opts, :existing_only, false))
      end)
    end
  end

  @doc "Rechecks the database, offline runtime, provenance and persisted manifest before replay."
  @spec validate_context(context :: term(), opts :: keyword()) :: :ok | {:error, term()}
  def validate_context(context, opts \\ [])

  def validate_context(
        %{
          database: expected_database,
          dataset_id: dataset_id,
          anchored_at: %DateTime{} = anchored_at,
          specification: specification
        },
        opts
      ) do
    phase = Keyword.get(opts, :phase, :replay)

    with :ok <- current_catalog(specification),
         :ok <- allowed_phase(specification, phase),
         :ok <- development_only(),
         :ok <- runtime_configuration(phase),
         {:ok, ^expected_database} <- connected_database(),
         :ok <- standalone_database(),
         true <- manifest_exists?(),
         {:ok, stored} <- read_manifest(expected_database),
         true <- stored.dataset_id == dataset_id and stored.specification == specification,
         :eq <- DateTime.compare(stored.anchored_at, anchored_at),
         :ok <- owned_rows(dataset_id, specification, phase),
         :ok <- running_configuration(phase) do
      :ok
    else
      {:error, _reason} = error -> error
      _ -> {:error, :manifest_mismatch}
    end
  end

  def validate_context(_, _), do: {:error, :invalid_context}

  @doc "Enables only the compiled fixture backend for one authorized, synchronous phase."
  @spec with_fixture_extraction(context(), (-> result)) :: result | {:error, term()}
        when result: term()
  def with_fixture_extraction(context, fun) when is_function(fun, 0) do
    with :ok <- validate_context(context),
         :ok <- allowed_phase(context.specification, :extraction),
         false <- Settings.value!("extract.decisions")["enabled"] do
      previous = Application.fetch_env(:ixway, Extract)

      try do
        Application.put_env(:ixway, Extract, fixture_settings())
        with :ok <- validate_context(context, phase: :extraction), do: fun.()
      after
        case previous do
          {:ok, settings} -> Application.put_env(:ixway, Extract, settings)
          :error -> Application.delete_env(:ixway, Extract)
        end
      end
    else
      true -> {:error, {:unsafe_runtime, :decisions}}
      error -> error
    end
  end

  @doc "Temporarily permits only the fixed, bounded loopback wire rehearsal on its own manifest."
  @spec with_gateway_rehearsal(context :: context(), allowance :: map(), fun :: (-> result)) ::
          result | {:error, term()}
        when result: var
  def with_gateway_rehearsal(context, allowance, fun) when is_function(fun, 0) do
    with :ok <- validate_context(context),
         true <- context.dataset_id == GatewayBoundary.dataset_id(),
         true <- GatewayBoundary.profile?(context.specification),
         true <- GatewayBoundary.safe_allowance?(allowance),
         :ok <- GatewayBoundary.fresh?() do
      result = gateway_runtime(context, allowance, fun)
      with :ok <- validate_context(context), do: result
    else
      false -> {:error, :unsafe_gateway_rehearsal_allowance}
      error -> error
    end
  end

  defp gateway_runtime(context, allowance, fun) do
    previous_gateway = Application.fetch_env(:ixway, Ixway.Gateway)
    previous_runtime = Application.get_env(:ixway, :demo_runtime)

    Application.put_env(
      :ixway,
      :demo_runtime,
      Map.put(previous_runtime, :gateway_rehearsal, allowance)
    )

    Application.put_env(:ixway, Ixway.Gateway, allowance.gateway)

    try do
      Registry.reload()
      with :ok <- validate_context(context, phase: :gateway_rehearsal), do: fun.()
    after
      restore_gateway_runtime(allowance, previous_gateway, previous_runtime)
    end
  end

  defp restore_gateway_runtime(allowance, previous_gateway, previous_runtime) do
    GatewayBoundary.revoke(allowance)
  after
    restore_gateway(previous_gateway)
    Application.put_env(:ixway, :demo_runtime, previous_runtime)
    Registry.reload()
  end

  defp restore_gateway({:ok, config}), do: Application.put_env(:ixway, Ixway.Gateway, config)
  defp restore_gateway(:error), do: Application.delete_env(:ixway, Ixway.Gateway)

  defp current_catalog(%{"catalog_sha256" => hash}) do
    if hash == Catalog.fingerprint(), do: :ok, else: {:error, :catalog_changed}
  end

  defp current_catalog(_), do: :ok

  defp allowed_phase(_specification, :replay), do: :ok
  defp allowed_phase(%{"profile" => "showcase"}, phase) when phase in [:showcase, :serve], do: :ok
  defp allowed_phase(%{"extraction" => "fixture-v2"}, :extraction), do: :ok

  defp allowed_phase(
         %{"profile" => "gateway-rehearsal", "lane" => "loopback-v1"},
         :gateway_rehearsal
       ),
       do: :ok

  defp allowed_phase(_, _), do: {:error, :unauthorized_demo_phase}

  defp fixture_settings do
    [
      backend: ExtractionBackend,
      session_tier: true,
      ephemeral: false,
      escalation: :off,
      call_policy: :all
    ]
  end

  defp safe_extraction?(:extraction), do: options(Extract) == fixture_settings()
  defp safe_extraction?(_), do: options(Extract)[:backend] == :off

  defp running_extraction?(:extraction) do
    Extract.configured_backend() == {:ok, ExtractionBackend} and
      not Settings.value!("extract.decisions")["enabled"]
  end

  defp running_extraction?(_), do: Extract.configured_backend() == :off

  defp safe_endpoint?(:serve) do
    options(IxwayWeb.Endpoint)[:server] == false or
      (not Ixway.Commands.writable?() and Showcase.safe_endpoint?(options(IxwayWeb.Endpoint)))
  end

  defp safe_endpoint?(_), do: options(IxwayWeb.Endpoint)[:server] == false

  defp owned_settings(%{"profile" => "showcase"}) do
    case Repo.query!("SELECT key, value FROM operator_settings") do
      %{rows: []} ->
        :ok

      %{rows: [["gateway.topology", %{"value" => document}]]} ->
        case Topology.validated() do
          {:ok, %{document: ^document}} -> :ok
          _ -> {:error, :foreign_demo_settings}
        end

      _ ->
        {:error, :foreign_demo_settings}
    end
  end

  defp owned_settings(_), do: empty_tables(["operator_settings"])

  defp owned_key_names(%{"profile" => "showcase"}), do: Personas.key_names()

  defp owned_key_names(_),
    do: Enum.map(Catalog.employees(), &(Catalog.namespace() <> ":" <> &1.slug))

  defp owned_accounts(%{"profile" => "showcase"}) do
    case Repo.query!("SELECT EXISTS (SELECT 1 FROM users WHERE NOT (email = ANY($1)))", [
           Personas.emails()
         ]) do
      %{rows: [[false]]} -> :ok
      _ -> {:error, {:nonempty_table, "users"}}
    end
  end

  defp owned_accounts(_), do: empty_tables(["users"])

  # A production build refuses even if runtime deployment settings change.
  defp development_only do
    case __MODULE__.__info__(:attributes)[:demo_build_env] do
      [environment] when is_atom(environment) and environment != :prod ->
        if Application.get_env(:ixway, :deployment) == :production,
          do: {:error, :production},
          else: :ok

      _ ->
        {:error, :production}
    end
  end

  defp stopped do
    if Process.whereis(Ixway.Supervisor) || Process.whereis(Repo),
      do: {:error, :already_started},
      else: :ok
  end

  defp external_environment do
    cond do
      System.get_env("QUERY_DATABASE_URL") not in [nil, ""] ->
        {:error, :query_database_url_override}

      Enum.any?(System.get_env(), fn {name, _value} -> String.starts_with?(name, "IXWAY_") end) ->
        {:error, :ixway_environment_override}

      true ->
        :ok
    end
  end

  defp runtime_configuration(phase \\ :replay) do
    with :ok <- external_environment(),
         :ok <- standalone_configuration(),
         do: check_runtime_options(phase)
  end

  @doc false
  @spec standalone_configuration() :: :ok | {:error, :managed_installation}
  def standalone_configuration do
    if Keyword.get(Installation.configured(), :mode, :standalone) == :standalone,
      do: :ok,
      else: {:error, :managed_installation}
  end

  # Existing fixture databases are checked before migrations, so the identity
  # table may not exist yet. A new standalone identity is created by normal
  # application boot; an existing managed identity is never adopted or changed.
  defp standalone_database do
    with :ok <- standalone_identity(), do: local_identity_policy()
  end

  defp standalone_identity do
    case Repo.query!("SELECT to_regclass('installation_identity')").rows do
      [[nil]] ->
        :ok

      _ ->
        case Installation.current() do
          nil -> :ok
          %{mode: "standalone"} -> :ok
          _ -> {:error, :managed_installation}
        end
    end
  end

  defp local_identity_policy do
    case Repo.query!("SELECT to_regclass('oidc_identity_policy')").rows do
      [[nil]] ->
        :ok

      _ ->
        case Repo.query!(
               "SELECT revision,mode,connection,minimum_auth_time FROM oidc_identity_policy"
             ).rows do
          [[0, "optional", nil, 0]] -> :ok
          _ -> {:error, :foreign_identity_policy}
        end
    end
  end

  defp check_runtime_options(phase) do
    checks = [
      {:queues, options(Oban)[:queues] == false},
      {:plugins, options(Oban)[:plugins] == []},
      {:providers, safe_gateway_options?(phase)},
      {:extraction, safe_extraction?(phase)},
      {:intel, options(Ixway.Intel)[:embedder] == :off and options(Ixway.Intel)[:serve] == false},
      {:tokenizer, options(Ixway.Observe.Tokenizer)[:enabled] == false},
      {:trace_export, is_nil(options(Ixway.Execution.Export)[:endpoint])},
      {:metrics_export, is_nil((options(Ixway.Metrics)[:otlp] || [])[:endpoint])},
      {:mailer, options(Ixway.Mailer)[:adapter] in [Swoosh.Adapters.Local, Swoosh.Adapters.Test]},
      {:oidc, not OIDC.enabled?() and is_nil(Process.whereis(:ixway_oidc))},
      {:extensions, is_nil(Ixway.Extensions.module())},
      {:usage_policy, is_nil(UsagePolicy.provider())},
      {:usage_receipts, not UsageReceipts.enabled?()},
      {:http_server, safe_endpoint?(phase)},
      {:cluster, Node.list() == [] and Application.get_env(:libcluster, :topologies, []) == []},
      {:dns_cluster, Application.get_env(:ixway, :dns_cluster_query) in [nil, :ignore]}
    ]

    case Enum.find(checks, fn {_name, safe?} -> not safe? end) do
      nil -> :ok
      {name, _} -> {:error, {:unsafe_runtime, name}}
    end
  end

  defp safe_gateway_options?(:gateway_rehearsal), do: GatewayBoundary.runtime_safe?()
  defp safe_gateway_options?(_), do: options(Ixway.Gateway)[:backends] == []
  defp safe_gateway_registry?(:gateway_rehearsal), do: GatewayBoundary.running_safe?()
  defp safe_gateway_registry?(_), do: Registry.backends() == [] or Topology.running_safe?()

  defp running_configuration(phase) do
    if Process.whereis(Ixway.Supervisor) do
      cond do
        not safe_gateway_registry?(phase) ->
          {:error, {:unsafe_runtime, :live_providers}}

        not running_extraction?(phase) ->
          {:error, {:unsafe_runtime, :live_extraction}}

        Ixway.Intel.embedder() != :off ->
          {:error, {:unsafe_runtime, :live_intel}}

        true ->
          :ok
      end
    else
      :ok
    end
  end

  defp connected_database do
    with %{database: expected} <- Application.get_env(:ixway, :demo_runtime),
         :ok <- connected_target(Repo.config()),
         true <- Repo.config()[:database] == expected,
         %{rows: [[^expected]]} <- Repo.query!("SELECT current_database()") do
      {:ok, expected}
    else
      {:error, _reason} = error -> error
      _ -> {:error, :unowned_database}
    end
  end

  # Sandbox custody is available only in the test build, with its explicit marker.
  if Mix.env() == :test do
    defp connected_target(config) do
      sandbox? =
        config[:pool] == Ecto.Adapters.SQL.Sandbox and
          match?(%{sandbox: true}, Application.get_env(:ixway, :demo_runtime))

      if sandbox?, do: :ok, else: validate_target(config)
    end
  else
    defp connected_target(config), do: validate_target(config)
  end

  defp requested_manifest(opts) do
    dataset_id = Keyword.get(opts, :dataset_id)
    specification = Keyword.get(opts, :specification)
    anchored_at = Keyword.get(opts, :anchored_at)

    with true <- is_binary(dataset_id) and byte_size(dataset_id) in 1..120,
         true <- is_map(specification),
         {:ok, encoded} <- Jason.encode(specification),
         {:ok, normalized} <- Jason.decode(encoded),
         true <- is_nil(anchored_at) or match?(%DateTime{}, anchored_at) do
      {:ok, %{dataset_id: dataset_id, specification: normalized, anchored_at: anchored_at}}
    else
      _ -> {:error, :invalid_manifest}
    end
  end

  defp ensure_manifest(database, requested, existing_only?) do
    cond do
      manifest_exists?() -> matching_manifest(database, requested)
      existing_only? -> Repo.rollback(:missing_manifest)
      true -> new_manifest(database, requested)
    end
  end

  defp matching_manifest(database, requested) do
    with {:ok, stored} <- read_manifest(database),
         true <- stored.dataset_id == requested.dataset_id,
         true <- stored.specification == requested.specification,
         true <-
           is_nil(requested.anchored_at) or
             DateTime.compare(stored.anchored_at, requested.anchored_at) == :eq,
         :ok <- owned_rows(stored.dataset_id, stored.specification) do
      stored
    else
      {:error, reason} -> Repo.rollback(reason)
      _ -> Repo.rollback(:manifest_mismatch)
    end
  end

  defp new_manifest(database, requested) do
    case empty_database() do
      :ok -> create_manifest(database, requested)
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp create_manifest(database, requested) do
    anchored_at = requested.anchored_at || DateTime.utc_now()
    {microseconds, _precision} = anchored_at.microsecond
    anchored_at = %{anchored_at | microsecond: {microseconds, 6}}

    Repo.query!("""
    CREATE TABLE ixway_demo_manifest (
      singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
      dataset_id text NOT NULL,
      anchored_at timestamptz NOT NULL,
      specification jsonb NOT NULL
    )
    """)

    Repo.query!(
      "INSERT INTO ixway_demo_manifest (dataset_id, anchored_at, specification) VALUES ($1, $2, $3)",
      [requested.dataset_id, anchored_at, requested.specification]
    )

    Map.merge(requested, %{database: database, anchored_at: anchored_at})
  end

  defp read_manifest(database) do
    case Repo.query!(
           "SELECT dataset_id, anchored_at, specification FROM ixway_demo_manifest WHERE singleton"
         ) do
      %{rows: [[dataset_id, anchored_at, specification]]} ->
        {:ok,
         %{
           database: database,
           dataset_id: dataset_id,
           anchored_at: anchored_at,
           specification: specification
         }}

      _ ->
        {:error, :invalid_manifest}
    end
  end

  defp manifest_exists?,
    do: Repo.query!("SELECT to_regclass($1) IS NOT NULL", [@manifest_table]).rows == [[true]]

  defp empty_database do
    with :ok <- empty_tables(@empty_tables),
         %{rows: [[false]]} <-
           Repo.query!(
             "SELECT EXISTS (SELECT 1 FROM projects WHERE id <> $1::uuid)",
             [Ecto.UUID.dump!(Project.default_id())]
           ) do
      :ok
    else
      {:error, _reason} = error -> error
      _ -> {:error, :nonempty_database}
    end
  end

  defp owned_rows(dataset_id, specification, phase \\ :replay) do
    if GatewayBoundary.profile?(specification),
      do: owned_gateway_rows(dataset_id, specification, phase),
      else: owned_replay_rows(dataset_id, specification)
  end

  defp owned_gateway_rows(dataset_id, specification, phase) do
    with :ok <- empty_tables(@always_empty_tables),
         :ok <- empty_tables(["users", "operator_settings"]),
         :ok <- owned_directory(),
         do: GatewayBoundary.owned_rows(dataset_id, specification, phase)
  end

  defp owned_replay_rows(dataset_id, specification) do
    with :ok <- empty_tables(@always_empty_tables),
         :ok <- owned_accounts(specification),
         :ok <- owned_settings(specification),
         %{rows: [[false]]} <-
           Repo.query!(
             """
             SELECT EXISTS (
               SELECT 1 FROM virtual_keys
               WHERE status <> 'revoked' OR name IS NULL OR NOT (name = ANY($1))
                 OR (custody_kind = 'personal' AND NOT EXISTS (
                   SELECT 1 FROM users u WHERE u.id = owner_user_id AND u.email = ANY($2)
                 ))
             )
             """,
             [owned_key_names(specification), Personas.emails()]
           ),
         %{rows: [[false]]} <-
           Repo.query!(
             """
             SELECT EXISTS (
               SELECT 1 FROM gateway_requests
               WHERE capture_provenance->'demo'->>'dataset_id' IS DISTINCT FROM $1
             )
             """,
             [dataset_id]
           ),
         :ok <- owned_directory() do
      :ok
    else
      {:error, _reason} = error -> error
      _ -> {:error, :foreign_traffic}
    end
  end

  defp owned_directory do
    default_project = Ecto.UUID.dump!(Project.default_id())

    checks = [
      {"projects",
       Repo.query!("SELECT EXISTS (SELECT 1 FROM projects WHERE id <> $1::uuid)", [
         default_project
       ]).rows},
      {"principals",
       Repo.query!(
         """
         SELECT EXISTS (SELECT 1 FROM principals
           WHERE project_id <> $1::uuid OR external_ref IS NULL
             OR external_ref NOT LIKE $2)
         """,
         [default_project, Catalog.namespace() <> ":%"]
       ).rows},
      {"principal_identities",
       Repo.query!(
         """
         SELECT EXISTS (
           SELECT 1 FROM principal_identities i
           WHERE i.project_id <> $1::uuid OR NOT (
             (i.kind IN ('asserted_user', 'application') AND i.value LIKE $2)
             OR (i.kind = 'virtual_key' AND EXISTS (
               SELECT 1 FROM virtual_keys k WHERE k.id::text = i.value
                 AND k.name LIKE $2 AND k.status = 'revoked'
             ))
           )
         )
         """,
         [default_project, Catalog.namespace() <> ":%"]
       ).rows}
    ]

    result =
      Enum.reduce_while(checks, :ok, fn {table, rows}, :ok ->
        if rows == [[false]],
          do: {:cont, :ok},
          else: {:halt, {:error, {:foreign_directory, table}}}
      end)

    with :ok <- result, do: owned_units(default_project)
  end

  defp owned_units(default_project) do
    units = Catalog.units()
    names = Map.new(units, &{&1.id, &1.name})
    expected = MapSet.new(units, &{&1.name, names[&1.parent_id]})

    rows =
      Repo.query!(
        """
        SELECT u.name, parent.name, u.project_id = $1::uuid
        FROM org_units u LEFT JOIN org_units parent ON parent.id = u.parent_id
        """,
        [default_project]
      ).rows

    if Enum.all?(rows, fn [name, parent, same_project?] ->
         same_project? and MapSet.member?(expected, {name, parent})
       end),
       do: :ok,
       else: {:error, {:foreign_directory, "org_units"}}
  end

  defp empty_tables(tables) do
    Enum.reduce_while(tables, :ok, fn table, :ok ->
      # The identifiers are fixed module attributes, never caller input.
      present? = Repo.query!("SELECT to_regclass($1) IS NOT NULL", [table]).rows == [[true]]

      if present? and Repo.exists?(from row in table, select: 1),
        do: {:halt, {:error, {:nonempty_table, table}}},
        else: {:cont, :ok}
    end)
  end

  defp demo_database?(value) when is_binary(value),
    do: Regex.match?(~r/^ixway_demo_[a-z0-9_]{1,48}$/, value)

  defp demo_database?(_), do: false

  defp options(module), do: Application.get_env(:ixway, module, [])
end
