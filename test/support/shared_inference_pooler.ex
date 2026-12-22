defmodule Ixway.SharedRuntime.TestInferencePooler do
  @moduledoc false
  import ExUnit.Assertions
  alias Ixway.SharedRuntime.{InferenceService, ReadService, SQL, TestAdapter, TestDatabase}

  def start(db, dir, image) do
    conn = db.reader.connection
    true = conn[:hostname] in ["localhost", "127.0.0.1", "::1"]
    private = Path.join(dir, "pooler")
    File.mkdir!(private)
    File.chmod!(private, 0o700)
    name = "ixway-test-pooler-" <> Ecto.UUID.generate()
    files = for file <- ["users.txt", "pgbouncer.ini"], do: Path.join(private, file)
    [users, config] = files

    ExUnit.Callbacks.on_exit(fn ->
      System.cmd("docker", ["rm", "-f", name], stderr_to_stdout: true)
      File.rm_rf!(private)
    end)

    File.write!(
      users,
      for(
        pool <- [db.reader, db.writer],
        do: ~s("#{pool.role}" "#{pool.connection[:password]}"\n)
      )
    )

    File.write!(config, """
    [databases]
    #{conn[:database]} = host=#{upstream_ipv4()} port=#{conn[:port] || 5432} dbname=#{conn[:database]}
    [pgbouncer]
    listen_addr = 0.0.0.0
    listen_port = 6432
    unix_socket_dir =
    auth_type = scram-sha-256
    auth_file = /etc/pgbouncer/users.txt
    pool_mode = transaction
    default_pool_size = 1
    max_db_connections = 2
    max_prepared_statements = 200
    log_connections = 0
    log_disconnections = 0
    log_stats = 0
    """)

    # The Docker client streams these files to the guest's private tmpfs. The
    # daemon may live outside the test runner and never needs its workspace mounted.
    for file <- files, do: File.chmod!(file, 0o600)

    {id, 0} =
      System.cmd("docker", ["image", "inspect", "--format", "{{.Id}}", image],
        stderr_to_stdout: true
      )

    wait_for_configuration = """
    count=0
    until test -f /etc/pgbouncer/ready; do
      count=$((count+1))
      test "$count" -lt 200 || exit 1
      sleep 0.1
    done
    exec /usr/bin/pgbouncer /etc/pgbouncer/pgbouncer.ini
    """

    {_, 0} =
      System.cmd(
        "docker",
        [
          "run",
          "-d",
          "--name",
          name,
          "--read-only",
          "--cap-drop",
          "ALL",
          "--security-opt",
          "no-new-privileges:true",
          "-p",
          "127.0.0.1::6432",
          "--tmpfs",
          "/etc/pgbouncer:rw,noexec,nosuid,nodev,size=1m,mode=0700,uid=10001,gid=10001",
          "--entrypoint",
          "/bin/sh",
          String.trim(id),
          "-ec",
          wait_for_configuration
        ],
        stderr_to_stdout: true
      )

    stream_file = ~S{exec docker exec -i "$1" sh -c 'umask 077; cat > "$1"' sh "$2" < "$3"}

    for file <- files do
      {_, 0} =
        System.cmd(
          "sh",
          ["-ec", stream_file, "sh", name, "/etc/pgbouncer/" <> Path.basename(file), file],
          stderr_to_stdout: true
        )
    end

    ready = """
    touch /etc/pgbouncer/ready
    count=0
    until nc -z -w 1 127.0.0.1 6432; do
      count=$((count+1))
      test "$count" -lt 100 || exit 1
      sleep 0.1
    done
    """

    {_, 0} = System.cmd("docker", ["exec", name, "sh", "-ec", ready], stderr_to_stdout: true)

    {port, 0} = System.cmd("docker", ["port", name, "6432/tcp"])
    "127.0.0.1:" <> number = String.trim(port)
    port = String.to_integer(number)

    for pool <- [db.reader, db.writer] do
      options = Keyword.merge(pool.connection, hostname: "127.0.0.1", port: port)
      {:ok, probe} = Postgrex.start_link(options)

      try do
        assert %{rows: [[role, database]]} =
                 Postgrex.query!(probe, "SELECT session_user::text,current_database()::text", [])

        assert {role, database} == {pool.role, conn[:database]}
      after
        GenServer.stop(probe)
      end
    end

    port
  end

  defp upstream_ipv4 do
    # The SQL port is published on the local Docker host. A numeric address also
    # works with PgBouncer images whose asynchronous DNS cannot resolve Desktop aliases.
    address = System.get_env("MIX_TEST_PGBOUNCER_UPSTREAM") || docker_gateway()
    {:ok, _} = :inet.parse_ipv4_address(String.to_charlist(address))
    address
  end

  defp docker_gateway do
    {ip, 0} =
      System.cmd("docker", [
        "network",
        "inspect",
        "bridge",
        "--format",
        "{{(index .IPAM.Config 0).Gateway}}"
      ])

    String.trim(ip)
  end

  def route(db, port) do
    Map.new(db, fn
      {key, pool} when key in [:reader, :writer] ->
        {key,
         %{pool | connection: Keyword.merge(pool.connection, hostname: "127.0.0.1", port: port)}}

      other ->
        other
    end)
  end

  # These two clients must observe the same backend. One executes signed tenant
  # transactions. The other is a separate unbound client using a named statement.
  def check_reassignment(db, a, b) do
    for {pool, repo, access, purpose} <- [
          {db.reader, ReadService.Repo, :read, :inference_snapshot},
          {db.writer, InferenceService.Writer, :write, :request_dispatch}
        ] do
      first = TestDatabase.delegate(db, a, purpose)
      second = TestDatabase.delegate(db, b, purpose)
      tenant_a = a.tenant_id
      tenant_b = b.tenant_id
      {:ok, other} = Postgrex.start_link(pool.connection)

      try do
        assert {:ok, [pid, ^tenant_a]} = bound(repo, access, first, :ok)
        assert {:error, [^pid, ^tenant_a]} = bound(repo, access, first, :error)

        {statement, %{rows: [[^pid, nil]]}} =
          Postgrex.prepare_execute!(
            other,
            "unbound_tenant",
            "SELECT pg_backend_pid(), #{tenant_sql(access)}",
            []
          )

        assert {:ok, [^pid, ^tenant_b]} = bound(repo, access, second, :ok)
        assert %{rows: [[^pid, nil]]} = Postgrex.execute!(other, statement, [])

        assert %{rows: [[true]]} =
                 Postgrex.query!(
                   db.admin,
                   """
                   SELECT pg_terminate_backend(pid,5000) FROM pg_stat_activity
                   WHERE pid=$1 AND usename=$2::text AND datname=current_database()
                   """,
                   [pid, pool.role]
                 )

        assert {:ok, [replacement, ^tenant_b]} = bound(repo, access, second, :ok)
        refute replacement == pid
        assert %{rows: [[^replacement, nil]]} = Postgrex.execute!(other, statement, [])

        IO.puts(
          "PgBouncer #{access} confirmed A/rollback/B on one backend and a fresh backend after disconnect"
        )
      after
        GenServer.stop(other)
      end
    end
  end

  defp tenant_sql(:read), do: "ixway_scope.current_tenant()::text"
  defp tenant_sql(:write), do: "(SELECT tenant_id::text FROM ixway_scope.current_work_scope())"

  defp bound(repo, access, ctx, outcome) do
    SQL.transact(TestAdapter, ctx, repo, access, fn ->
      %{rows: [[pid, tenant, read_only, timeout, work_mem]]} =
        repo.query!(
          """
          SELECT pg_backend_pid(), #{tenant_sql(access)}, current_setting('transaction_read_only'),
            current_setting('statement_timeout'), current_setting('work_mem')
          """,
          [],
          log: false
        )

      if access == :read,
        do: assert({read_only, timeout, work_mem} == {"on", "2s", "16MB"}),
        else: assert(read_only == "off")

      {outcome, [pid, tenant]}
    end)
  end
end
