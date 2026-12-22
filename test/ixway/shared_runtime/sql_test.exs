defmodule Ixway.SharedRuntime.SQLTest do
  use ExUnit.Case, async: true
  import Ecto.Query, only: [from: 2]
  alias Ixway.Repo
  alias Ixway.SharedRuntime.{Context, SQL, TestAdapter, TestDatabase}

  @projects "SELECT label FROM tenant_fixture.projects ORDER BY label"
  @plan_uses """
  SELECT generic_plans FROM pg_prepared_statements WHERE name = 'ixway_fixture_projects'
  """
  @backend """
  SELECT pg_backend_pid(), session_user::text, current_user::text,
    current_setting('transaction_read_only'), current_setting('transaction_isolation'),
    current_setting('statement_timeout'), current_setting('idle_in_transaction_session_timeout'),
    current_setting('work_mem')
  """

  setup_all do
    TestDatabase.start(&start_supervised!/1)
  end

  setup database do
    a = TestDatabase.context(database, %{audience: "https://a.example.test"})

    b =
      TestDatabase.context(database, %{
        audience: "https://b.example.test",
        cell_id: a.cell_id,
        boot_id: a.boot_id
      })

    TestDatabase.project(database, a.tenant_id, "A")
    TestDatabase.project(database, b.tenant_id, "B")
    TestDatabase.project(database, Ecto.UUID.generate(), "Unassigned")
    %{a: a, b: b}
  end

  test "both real logins alternate tenants on the same backend and leave it unbound", f do
    for {pool, mode, expected} <- [{f.writer, :write, "off"}, {f.reader, :read, "on"}] do
      TestDatabase.on_pool(pool, fn ->
        role = pool.role

        for _ <- 1..2 do
          assert {:ok,
                  {[pid, ^role, ^role, ^expected, "read committed", "2s", "5s", "16MB"], [["A"]]}} =
                   SQL.transact(TestAdapter, f.a, Repo, mode, &backend_and_projects/0)

          [[first_uses]] = Repo.query!(@plan_uses).rows
          assert first_uses > 0

          assert {:error, :rolled_back} =
                   SQL.transact(TestAdapter, f.a, Repo, mode, fn ->
                     assert Repo.query!(@projects).rows == [["A"]]
                     {:error, :rolled_back}
                   end)

          assert {:ok,
                  {[^pid, ^role, ^role, ^expected, "read committed", "2s", "5s", "16MB"], [["B"]]}} =
                   SQL.transact(TestAdapter, f.b, Repo, mode, &backend_and_projects/0)

          assert Repo.query!(@plan_uses).rows == [[first_uses + 1]]
          assert Repo.query!("SELECT pg_backend_pid()").rows == [[pid]]
          assert Repo.query!(@projects).rows == []
          assert Repo.all(project_labels()) == []
          assert {:error, :unauthenticated} = Context.current()
        end
      end)
    end
  end

  test "read guards and tenant binding end on the same backend after a server cancellation", f do
    TestDatabase.on_pool(f.reader, fn ->
      Repo.query!("SET statement_timeout = 0")
      Repo.query!("SET idle_in_transaction_session_timeout = 0")
      Repo.query!("SET work_mem = '4MB'")
      Repo.query!("SET jit = on")
      assert %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")

      assert {:error, %Postgrex.Error{postgres: %{code: :query_canceled}}} =
               SQL.transact(TestAdapter, f.a, Repo, :read, fn ->
                 assert {:ok, {[^pid, _, _, "on", "read committed", "2s", "5s", "16MB"], [["A"]]}} =
                          backend_and_projects()

                 assert Repo.query!("SHOW jit").rows == [["off"]]
                 Repo.query!("SET LOCAL statement_timeout = '20ms'")
                 Repo.query("SELECT pg_sleep(1)")
               end)

      assert %{rows: [[^pid, "0", "0", "4MB", "on"]]} =
               Repo.query!("""
               SELECT pg_backend_pid(), current_setting('statement_timeout'),
                 current_setting('idle_in_transaction_session_timeout'),
                 current_setting('work_mem'), current_setting('jit')
               """)

      assert Repo.query!(@projects).rows == []

      assert {:ok, {[^pid, _, _, "on", "read committed", "2s", "5s", "16MB"], [["B"]]}} =
               SQL.transact(TestAdapter, f.b, Repo, :read, &backend_and_projects/0)
    end)
  end

  test "refuses pre-existing checkouts, missing or stale credentials and a wrong login", f do
    TestDatabase.on_pool(f.writer, fn ->
      callback = fn -> flunk("unverified SQL scope entered") end
      assert {:error, :unauthenticated} = SQL.transact(TestAdapter, nil, Repo, :write, callback)

      assert {:error, :checkout_already_bound} =
               Repo.checkout(fn -> SQL.transact(TestAdapter, f.a, Repo, :write, callback) end)

      assert {:ok, {:error, :checkout_already_bound}} =
               Repo.transaction(fn -> SQL.transact(TestAdapter, f.a, Repo, :write, callback) end)

      assert {:error, :sql_scope_refused} = SQL.transact(TestAdapter, f.a, Repo, :read, callback)

      assert {:ok, :nested_refused} =
               SQL.transact(TestAdapter, f.a, Repo, :write, fn ->
                 assert {:error, :checkout_already_bound} =
                          SQL.transact(TestAdapter, f.a, Repo, :write, callback)

                 assert {:error, :context_conflict} =
                          SQL.transact(TestAdapter, f.b, Repo, :write, callback)

                 {:ok, :nested_refused}
               end)

      {:ok, a_credential} = TestAdapter.sql_credential(f.a, :write)

      stale =
        f.a
        |> Map.from_struct()
        |> Map.put(:placement_generation, f.a.placement_generation + 1)
        |> TestAdapter.issue(%{write: a_credential})

      assert {:error, :sql_scope_refused} =
               SQL.transact(TestAdapter, stale, Repo, :write, callback)

      assert {:ok, {_, [["B"]]}} =
               SQL.transact(TestAdapter, f.b, Repo, :write, &backend_and_projects/0)
    end)
  end

  test "views, partitions and composite relationships obey tenant ownership", f do
    foreign_project = Ecto.UUID.generate()
    TestDatabase.project(f, f.b.tenant_id, "B private project", foreign_project)

    TestDatabase.on_pool(f.writer, fn ->
      assert {:ok, :committed} =
               SQL.transact(TestAdapter, f.a, Repo, :write, fn ->
                 assert Repo.query!("SELECT label FROM tenant_fixture.project_report").rows == [
                          ["A"]
                        ]

                 assert Repo.query!(
                          "UPDATE tenant_fixture.projects SET label = 'hidden' WHERE tenant_id = $1::text::uuid",
                          [f.b.tenant_id]
                        ).num_rows == 0

                 assert Repo.query!(
                          "DELETE FROM tenant_fixture.projects WHERE tenant_id = $1::text::uuid",
                          [f.b.tenant_id]
                        ).num_rows == 0

                 assert Repo.query!(
                          """
                          INSERT INTO tenant_fixture.projects VALUES ($1::text::uuid, $2::text::uuid, 'A updated')
                          ON CONFLICT (tenant_id, id) DO UPDATE SET label = excluded.label
                          """,
                          [f.a.tenant_id, f.project]
                        ).num_rows == 1

                 assert Repo.query!(
                          """
                          INSERT INTO tenant_fixture.events VALUES
                          ($1::text::uuid, $2::text::uuid, '2026-04-01'),
                          ($1::text::uuid, $2::text::uuid, '2027-04-01')
                          """,
                          [f.a.tenant_id, f.project]
                        ).num_rows == 2

                 {:ok, :committed}
               end)

      assert_pg_error(:foreign_key_violation, f.a, :write, fn ->
        Repo.query!(
          "INSERT INTO tenant_fixture.events VALUES ($1::text::uuid, $2::text::uuid, '2026-04-01')",
          [f.a.tenant_id, foreign_project]
        )
      end)

      assert_pg_error(:insufficient_privilege, f.a, :write, fn ->
        Repo.query!("UPDATE tenant_fixture.projects SET tenant_id = $1::text::uuid", [
          f.b.tenant_id
        ])
      end)

      assert_pg_error(:insufficient_privilege, f.a, :write, fn ->
        Repo.query!("SELECT * FROM tenant_fixture.events_default")
      end)

      assert_pg_error(:insufficient_privilege, f.a, :write, fn ->
        Repo.query!(
          "INSERT INTO tenant_fixture.projects VALUES ($1::text::uuid, $2::text::uuid, 'forbidden')",
          [f.b.tenant_id, Ecto.UUID.generate()]
        )
      end)
    end)

    TestDatabase.on_pool(f.reader, fn ->
      assert {:ok, [[0]]} =
               SQL.transact(TestAdapter, f.b, Repo, :read, fn ->
                 assert Repo.query!(
                          "SELECT label FROM tenant_fixture.project_report ORDER BY label"
                        ).rows ==
                          [["B"], ["B private project"]]

                 {:ok, Repo.query!("SELECT count(*) FROM tenant_fixture.events").rows}
               end)

      assert {:ok, [[2]]} =
               SQL.transact(TestAdapter, f.a, Repo, :read, fn ->
                 assert Repo.query!(@projects).rows == [["A updated"]]
                 {:ok, Repo.query!("SELECT count(*) FROM tenant_fixture.events").rows}
               end)
    end)
  end

  test "unbound queries, revocation, and cancellation cannot carry authority across a checkout",
       f do
    TestDatabase.on_pool(f.writer, fn ->
      [[pid]] = Repo.query!("SELECT pg_backend_pid()").rows

      assert {:ok, []} =
               Repo.transaction(fn ->
                 Repo.query!("SELECT set_config('ixway_scope.tenant_id', $1, true)", [
                   f.a.tenant_id
                 ])

                 Repo.query!(@projects).rows
               end)

      assert_pg_error(:insufficient_privilege, f.a, :write, fn ->
        Repo.query!("SELECT * FROM ixway_scope.bindings")
      end)

      assert_pg_error(:query_canceled, f.a, :write, fn ->
        Repo.query!("SET LOCAL statement_timeout = '15ms'")
        Repo.query!("SELECT pg_sleep(2)")
      end)

      assert {:ok, {[^pid | _], [["B"]]}} =
               SQL.transact(TestAdapter, f.b, Repo, :write, &backend_and_projects/0)

      assert {:ok, %{num_rows: 2}} = revoke(f, f.a)

      assert {:error, :sql_scope_refused} =
               SQL.transact(TestAdapter, f.a, Repo, :write, fn ->
                 flunk("revoked SQL scope entered")
               end)

      assert {:ok, {[^pid | _], [["B"]]}} =
               SQL.transact(TestAdapter, f.b, Repo, :write, &backend_and_projects/0)
    end)
  end

  test "a credential or a previously issued ticket cannot authorize an unbound transaction", f do
    for {pool, mode} <- [{f.writer, :write}, {f.reader, :read}] do
      TestDatabase.on_pool(pool, fn ->
        assert {:ok, credential} = TestAdapter.sql_credential(f.a, mode)

        assert {:ok, {pid, ticket}} =
                 SQL.transact(TestAdapter, f.a, Repo, mode, fn ->
                   assert Repo.query!(@projects).rows == [["A"]]

                   [[pid, ticket]] =
                     Repo.query!("SELECT pg_backend_pid(), current_setting('ixway_scope.ticket')").rows

                   refute ticket =~ credential
                   {:ok, {pid, ticket}}
                 end)

        assert {:ok, []} =
                 Repo.transaction(fn ->
                   assert Repo.query!("SELECT pg_backend_pid()").rows == [[pid]]

                   Repo.query!("SELECT set_config('ixway_scope.credential', $1, true)", [
                     credential
                   ])

                   Repo.query!("SELECT set_config('ixway_scope.ticket', $1, true)", [ticket])
                   Repo.query!(@projects).rows
                 end)

        assert {:ok, {[^pid | _], [["B"]]}} =
                 SQL.transact(TestAdapter, f.b, Repo, mode, &backend_and_projects/0)
      end)
    end
  end

  test "writer revocation waits for the accepted transaction and reads see the next revision",
       f do
    TestDatabase.on_pool(f.writer, fn ->
      assert {:ok, :committed} =
               SQL.transact(TestAdapter, f.a, Repo, :write, fn ->
                 assert Postgrex.query!(f.admin, "SET lock_timeout = '50ms'", []).command == :set

                 try do
                   assert {:error, %Postgrex.Error{postgres: %{code: :lock_not_available}}} =
                            revoke(f, f.a)

                   assert {:error, %Postgrex.Error{postgres: %{code: :lock_not_available}}} =
                            Postgrex.query(
                              f.admin,
                              "UPDATE ixway_scope.assignments SET active = false WHERE id = $1::text::uuid",
                              [f.a.assignment_id]
                            )
                 after
                   Postgrex.query!(f.admin, "RESET lock_timeout", [])
                 end

                 {:ok, :committed}
               end)

      assert {:ok, %{num_rows: 2}} = revoke(f, f.a)

      assert {:error, :sql_scope_refused} =
               SQL.transact(TestAdapter, f.a, Repo, :write, fn ->
                 flunk("revoked write entered")
               end)
    end)

    TestDatabase.on_pool(f.reader, fn ->
      assert {:ok, :revocation_visible} =
               SQL.transact(TestAdapter, f.b, Repo, :read, fn ->
                 assert Repo.query!(@projects).rows == [["B"]]
                 assert {:ok, %{num_rows: 2}} = revoke(f, f.b)
                 assert Repo.query!(@projects).rows == []
                 {:ok, :revocation_visible}
               end)
    end)
  end

  defp revoke(f, context) do
    Postgrex.query(
      f.admin,
      "UPDATE ixway_scope.bindings SET revoked = true WHERE assignment_id = $1::text::uuid",
      [context.assignment_id]
    )
  end

  defp backend_and_projects do
    [backend] = Repo.query!(@backend).rows

    Repo.query!("SET LOCAL plan_cache_mode = force_generic_plan")
    rows = Repo.query!(@projects, [], cache_statement: "ixway_fixture_projects").rows
    assert Repo.all(project_labels()) == List.flatten(rows)
    {:ok, {backend, rows}}
  end

  defp project_labels do
    from p in "projects", prefix: "tenant_fixture", order_by: p.label, select: p.label
  end

  defp assert_pg_error(code, context, mode, fun) do
    error =
      assert_raise Postgrex.Error, fn ->
        SQL.transact(TestAdapter, context, Repo, mode, fn -> {:ok, fun.()} end)
      end

    assert error.postgres.code == code
  end
end
