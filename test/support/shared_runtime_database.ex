defmodule Ixway.SharedRuntime.TestDatabase do
  @moduledoc false
  alias Ecto.Adapters.Postgres
  alias ExUnit.Callbacks
  alias Ixway.Gateway.Keys
  alias Ixway.Repo
  alias Ixway.SharedRuntime.{Context, TestAdapter}

  @fixture Path.expand("fixtures/shared_runtime/rls.sql", __DIR__)
  @authority Path.expand("../../priv/shared_runtime/authority-v1.sql", __DIR__)
  @routing_state Path.expand("../../priv/shared_runtime/routing-state-v1.sql", __DIR__)
  @pricing Path.expand("../../priv/shared_runtime/pricing-v1.sql", __DIR__)
  @query_policy Path.expand("../../priv/shared_runtime/query-policy-v1.sql", __DIR__)
  @inference_keys Path.expand("../../priv/shared_runtime/inference-keys-v1.sql", __DIR__)
  @usage_receipts Path.expand("../../priv/shared_runtime/usage-receipts-v1.sql", __DIR__)
  @settlement Path.expand("../../priv/shared_runtime/settlement-v1.sql", __DIR__)
  @external_resource @settlement
  @external_resource @usage_receipts
  @external_resource @inference_keys
  @external_resource @query_policy
  @external_resource @authority
  @external_resource @fixture
  @external_resource @routing_state
  @external_resource @pricing
  @authority_sql @authority |> File.read!() |> String.split("\n-- statement\n")
  @fixture_sql @fixture |> File.read!() |> String.split("\n-- statement\n")
  @routing_state_sql @routing_state |> File.read!() |> String.split("\n-- statement\n")
  @pricing_sql @pricing |> File.read!() |> String.split("\n-- statement\n")
  @query_policy_sql @query_policy |> File.read!() |> String.split("\n-- statement\n")

  @inference_keys_sql @inference_keys |> File.read!() |> String.split("\n-- statement\n")

  @usage_receipts_sql @usage_receipts |> File.read!() |> String.split("\n-- statement\n")

  @settlement_sql @settlement |> File.read!() |> String.split("\n-- statement\n")

  @default_project "00000000-0000-0000-0000-000000000001"

  def start(supervisor, layout \\ :fixture, opts \\ []) do
    admin_opts = Keyword.take(Repo.config(), [:hostname, :port, :username, :password])
    suffix = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    config = Keyword.put(admin_opts, :database, "ixway_scope_" <> suffix)
    writer = login("ixway_writer_" <> suffix)
    reader = login("ixway_reader_" <> suffix)

    controllers =
      if opts[:boot_controls],
        do: [fencer: login("ixway_fencer_" <> suffix), witness: login("ixway_witness_" <> suffix)],
        else: []

    :ok = Postgres.storage_up(config)

    Callbacks.on_exit(fn ->
      Ixway.DataCase.drop_database!(config)
      {:ok, conn} = Postgrex.start_link(Keyword.put(admin_opts, :database, "postgres"))

      try do
        for {role, _password} <- [writer, reader] ++ Keyword.values(controllers) do
          Postgrex.query!(conn, "DROP ROLE IF EXISTS #{role}", [])
        end
      after
        GenServer.stop(conn)
      end
    end)

    admin = supervisor.({Postgrex, config})
    install(supervisor, config, admin, layout)

    writer_pool = start_pool(supervisor, config, admin, writer, :write, layout)
    reader_pool = start_pool(supervisor, config, admin, reader, :read, layout)

    controls =
      Map.new(controllers, fn {kind, {name, password}} ->
        Postgrex.query!(admin, "CREATE ROLE #{name} LOGIN PASSWORD '#{password}'", [])
        Postgrex.query!(admin, "GRANT USAGE ON SCHEMA ixway_scope TO #{name}", [])
        opts = Keyword.merge(config, username: name, password: password)
        client = supervisor.(Supervisor.child_spec({Postgrex, opts}, id: kind))
        {kind, %{role: name, client: client}}
      end)

    %{
      admin: admin,
      writer: writer_pool,
      reader: reader_pool,
      project: @default_project,
      boot_controls: controls
    }
  end

  # Exercise a real online pg_dump/pg_restore while the source still serves its
  # sibling. Only these disposable databases and their existing logins are copied.
  def with_restored_copy(db, fun) do
    container = System.fetch_env!("MIX_TEST_SHARED_PG_CONTAINER")
    %{rows: [[source]]} = Postgrex.query!(db.admin, "SELECT current_database()::text", [])
    true = Regex.match?(~r/\Aixway_scope_[0-9a-f]{16}\z/, source)
    conn = Keyword.take(Repo.config(), [:hostname, :port, :username, :password])
    restored = Keyword.put(conn, :database, source <> "_restore")
    :ok = Postgres.storage_up(restored)

    try do
      file = String.trim(pg_tool!(container, conn, ["mktemp", "/tmp/ixway-shared-XXXXXXXX"]))

      try do
        pg_tool!(container, conn, ["pg_dump", "--format=custom", "--file", file, source])

        pg_tool!(container, conn, [
          "pg_restore",
          "--single-transaction",
          "--exit-on-error",
          "--dbname",
          restored[:database],
          file
        ])
      after
        pg_tool!(container, conn, ["rm", "-f", file])
      end

      {:ok, admin} = Postgrex.start_link(restored)

      try do
        pools =
          for pool <- [db.reader, db.writer] do
            Keyword.merge(pool.connection, Keyword.take(restored, [:hostname, :port, :database]))
          end

        fun.(admin, pools)
      after
        GenServer.stop(admin)
      end
    after
      Ixway.DataCase.drop_database!(restored)
    end
  end

  defp pg_tool!(container, conn, [command | _] = args) do
    env = [{"PGUSER", conn[:username]}, {"PGPASSWORD", conn[:password]}]

    case System.cmd("docker", ["exec", "-e", "PGUSER", "-e", "PGPASSWORD", container | args],
           env: env,
           stderr_to_stdout: true
         ) do
      {result, 0} -> result
      {_output, status} -> raise "#{command} for disposable restore exited with status #{status}"
    end
  end

  defp login(name), do: {name, Base.encode16(:crypto.strong_rand_bytes(24))}

  defp install(_supervisor, _config, admin, :fixture) do
    for sql <- @authority_sql ++ @fixture_sql, do: Postgrex.query!(admin, sql, [])
  end

  defp install(supervisor, config, admin, layout) when layout in [:routing_state, :pricing] do
    options = Keyword.merge(config, name: nil, pool: DBConnection.ConnectionPool, pool_size: 2)
    migrator = supervisor.(Supervisor.child_spec({Repo, options}, id: :migrator))
    migrate_candidate(migrator)

    {:ok, _} =
      Postgrex.transaction(admin, fn transaction ->
        for sql <- @authority_sql ++ conversion_sql(layout),
            do: Postgrex.query!(transaction, sql, [])
      end)
  end

  defp conversion_sql(:routing_state), do: @routing_state_sql

  defp conversion_sql(:pricing),
    do:
      @pricing_sql ++
        @query_policy_sql ++ @inference_keys_sql ++ @usage_receipts_sql ++ @settlement_sql

  defp migrate_candidate(migrator) do
    # Serial tests load the same shipped migration modules for several separate databases.
    previous = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)

    try do
      Ecto.Migrator.run(Repo, :up, all: true, dynamic_repo: migrator, log: false)
    after
      Code.put_compiler_option(:ignore_module_conflict, previous)
    end
  end

  defp start_pool(supervisor, config, admin, {role, password}, access, layout) do
    Postgrex.query!(admin, "CREATE ROLE #{role} LOGIN PASSWORD '#{password}'", [])
    grant_fixture(admin, role, access, layout)

    options =
      Keyword.merge(config,
        name: nil,
        username: role,
        password: password,
        pool: DBConnection.ConnectionPool,
        pool_size: 1,
        log: false,
        parameters: [
          statement_timeout: "2000",
          idle_in_transaction_session_timeout: "5000",
          work_mem: "16MB",
          default_transaction_read_only: if(access == :read, do: "on", else: "off")
        ]
      )

    %{
      role: role,
      connection:
        Keyword.take(options, [:hostname, :database, :port, :username, :password, :pool_size]),
      pid: supervisor.(Supervisor.child_spec({Repo, options}, id: access)),
      connect_peer: fn peer, boot ->
        :erpc.call(peer, Ixway.SharedRuntime.PeerFixture, :start, [options, boot])
      end
    }
  end

  defp grant_fixture(_admin, _role, _access, layout) when layout in [:routing_state, :pricing],
    do: :ok

  defp grant_fixture(admin, role, access, :fixture) do
    Postgrex.query!(
      admin,
      "GRANT USAGE ON SCHEMA ixway_scope, tenant_fixture TO #{role}",
      []
    )

    Postgrex.query!(
      admin,
      """
      GRANT EXECUTE ON FUNCTION
        ixway_scope.bind(text, uuid, uuid, uuid, uuid, bigint, bigint, bigint, text, bigint),
        ixway_scope.current_tenant() TO #{role}
      """,
      []
    )

    Postgrex.query!(
      admin,
      "GRANT SELECT ON tenant_fixture.projects, tenant_fixture.events, tenant_fixture.project_report TO #{role}",
      []
    )

    if access == :write do
      Postgrex.query!(
        admin,
        "GRANT INSERT, UPDATE (label), DELETE ON tenant_fixture.projects TO #{role}",
        []
      )

      Postgrex.query!(admin, "GRANT INSERT ON tenant_fixture.events TO #{role}", [])
    end
  end

  def project(database, tenant, label, project \\ @default_project) do
    Postgrex.query!(
      database.admin,
      "INSERT INTO tenant_fixture.projects VALUES ($1::text::uuid, $2::text::uuid, $3)",
      [tenant, project, label]
    )
  end

  def convert_routing_state(database, installation, tenant) do
    Postgrex.query(
      database.admin,
      """
      SELECT ixway_scope.convert_routing_state($1::text::uuid, $2::text::uuid, $3::text::name, $4::text::name)
      """,
      [installation, tenant, database.writer.role, database.reader.role]
    )
  end

  def convert_query_policy(database, installation, tenant) do
    Postgrex.query(
      database.admin,
      """
      SELECT ixway_scope.convert_query_policy($1::text::uuid, $2::text::uuid, $3::text::name)
      """,
      [installation, tenant, database.reader.role]
    )
  end

  def convert_inference_keys(database, installation, tenant) do
    Postgrex.query(
      database.admin,
      """
      SELECT ixway_scope.convert_inference_keys($1::text::uuid, $2::text::uuid, $3::text::name)
      """,
      [installation, tenant, database.reader.role]
    )
  end

  def inference_key(database, tenant, project, token, key \\ Ecto.UUID.generate()) do
    Postgrex.query!(
      database.admin,
      """
      INSERT INTO public.virtual_keys (tenant_id, id, project_id, name, key_hash, inserted_at, updated_at)
      VALUES ($1::text::uuid, $2::text::uuid, $3::text::uuid, 'client', $4, now(), now())
      """,
      [tenant, key, project, Keys.hash_token(token)]
    )

    key
  end

  def inference_project(database, tenant, id) do
    Postgrex.query!(
      database.admin,
      """
      INSERT INTO public.projects (tenant_id, id, slug, name, inserted_at, updated_at)
      VALUES ($1::text::uuid, $2::text::uuid, 'default', 'Default', now(), now())
      """,
      [tenant, id]
    )
  end

  def convert_usage_receipts(database, installation, tenant) do
    Postgrex.query(
      database.admin,
      """
      SELECT ixway_scope.convert_usage_receipts($1::text::uuid, $2::text::uuid, $3::text::name)
      """,
      [installation, tenant, database.reader.role]
    )
  end

  def convert_settlement(database, installation, tenant) do
    Postgrex.query(
      database.admin,
      """
      SELECT ixway_scope.convert_settlement($1::text::uuid, $2::text::uuid, $3::text::name)
      """,
      [installation, tenant, database.writer.role]
    )
  end

  def context(database, attrs) do
    context = TestAdapter.issue(attrs)

    Postgrex.query!(
      database.admin,
      """
      INSERT INTO ixway_scope.assignments
        (id, cell_id, boot_id, tenant_id, storage_era, authority_epoch, generation)
      VALUES ($1::text::uuid, $2::text::uuid, $3::text::uuid, $4::text::uuid, $5, $6, $7)
      """,
      [
        context.assignment_id,
        context.cell_id,
        context.boot_id,
        context.tenant_id,
        context.storage_era,
        context.authority_epoch,
        context.placement_generation
      ]
    )

    delegate(database, context, context.purpose)
  end

  def delegate(database, assignment, purpose) do
    credentials =
      for access <- [:read, :write],
          into: %{},
          do: {access, Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)}

    attrs = %{Map.from_struct(assignment) | purpose: purpose}
    context = TestAdapter.issue(attrs, credentials)
    insert_binding(database.admin, context, database.writer.role, credentials.write, true)
    insert_binding(database.admin, context, database.reader.role, credentials.read, false)

    context
  end

  defp insert_binding(admin, %Context{} = context, role, credential, write?) do
    Postgrex.query!(
      admin,
      """
      INSERT INTO ixway_scope.bindings
        (digest, cell_id, boot_id, assignment_id, tenant_id, storage_era,
         authority_epoch, generation, purpose, expires_at, principal, can_write)
      VALUES ($1, $2::text::uuid, $3::text::uuid, $4::text::uuid, $5::text::uuid,
              $6, $7, $8, $9, $10, $11::text::name, $12)
      """,
      [
        :crypto.hash(:sha256, credential),
        context.cell_id,
        context.boot_id,
        context.assignment_id,
        context.tenant_id,
        context.storage_era,
        context.authority_epoch,
        context.placement_generation,
        Atom.to_string(context.purpose),
        context.expires_at,
        role,
        write?
      ]
    )
  end

  def on_pool(%{pid: pid}, fun) do
    previous = Repo.put_dynamic_repo(pid)

    try do
      fun.()
    after
      Repo.put_dynamic_repo(previous)
    end
  end
end
