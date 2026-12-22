defmodule Ixway.SharedRuntime.SQLClusterTest do
  use ExUnit.Case, async: false
  alias Ixway.SharedRuntime.{PeerFixture, TestDatabase}

  @moduletag :distributed

  test "two BEAM peers independently bind the same tenants and refuse a misrouted boot" do
    database = TestDatabase.start(&start_supervised!/1)
    cluster = start_supervised!({LocalCluster, {2, applications: [:mix, :logger]}})
    {:ok, [first, second]} = LocalCluster.nodes(cluster)
    cell = Ecto.UUID.generate()
    boot_a = Ecto.UUID.generate()
    boot_b = Ecto.UUID.generate()

    assert {:ok, _} = database.reader.connect_peer.(first, boot_a)
    assert {:ok, _} = database.reader.connect_peer.(second, boot_b)

    assignments =
      for label <- ["A", "B"], into: %{} do
        tenant = Ecto.UUID.generate()
        TestDatabase.project(database, tenant, label)
        attrs = %{tenant_id: tenant, cell_id: cell}

        {label,
         {TestDatabase.context(database, Map.put(attrs, :boot_id, boot_a)),
          TestDatabase.context(database, Map.put(attrs, :boot_id, boot_b))}}
      end

    {a_first, a_second} = assignments["A"]
    {b_first, b_second} = assignments["B"]

    assert {:ok, {first_pid, [["A"]]}} = projects(first, a_first)
    assert {:ok, {second_pid, [["B"]]}} = projects(second, b_second)
    refute first_pid == second_pid

    assert {:error, :unauthenticated} = projects(second, a_first)
    assert {:ok, {^second_pid, [["A"]]}} = projects(second, a_second)
    assert {:ok, {^first_pid, [["B"]]}} = projects(first, b_first)

    Postgrex.query!(
      database.admin,
      "UPDATE ixway_scope.assignments SET generation = generation + 1 WHERE id = $1::text::uuid",
      [a_first.assignment_id]
    )

    assert {:error, :sql_scope_refused} = projects(first, a_first)
    assert {:ok, {^second_pid, [["A"]]}} = projects(second, a_second)
    assert {:ok, {^first_pid, [["B"]]}} = projects(first, b_first)
  end

  test "two boots serve independent query policy from the converted operator tables" do
    db = TestDatabase.start(&start_supervised!/1, :pricing)
    cluster = start_supervised!({LocalCluster, {2, applications: [:mix, :logger]}})
    {:ok, [first, second]} = LocalCluster.nodes(cluster)
    tenant_a = Ecto.UUID.generate()
    tenant_b = Ecto.UUID.generate()
    installation = Ecto.UUID.generate()
    cell = Ecto.UUID.generate()
    boot_a = Ecto.UUID.generate()
    boot_b = Ecto.UUID.generate()

    Postgrex.query!(
      db.admin,
      "INSERT INTO public.installation_identity (id, mode) VALUES ($1::text::uuid, 'standalone')",
      [installation]
    )

    assert {:ok, _} = TestDatabase.convert_query_policy(db, installation, tenant_a)
    assert {:ok, _} = db.reader.connect_peer.(first, boot_a)
    assert {:ok, _} = db.reader.connect_peer.(second, boot_b)

    a = policy_context(db, tenant_a, cell, boot_a, true)
    b = policy_context(db, tenant_b, cell, boot_b, false)

    assert {:ok, %{tenant_id: ^tenant_a, settings: %{"query.enabled" => %{value: true}}}} =
             :erpc.call(first, PeerFixture, :query_policy, [a])

    assert {:ok, %{tenant_id: ^tenant_b, settings: %{"query.enabled" => %{value: false}}}} =
             :erpc.call(second, PeerFixture, :query_policy, [b])

    assert {:error, :unauthenticated} = :erpc.call(first, PeerFixture, :query_policy, [b])

    Postgrex.query!(
      db.admin,
      "UPDATE ixway_scope.assignments SET generation = generation + 1 WHERE id = $1::text::uuid",
      [a.assignment_id]
    )

    assert {:error, :policy_unavailable} = :erpc.call(first, PeerFixture, :query_policy, [a])

    assert {:ok, %{tenant_id: ^tenant_b, settings: %{"query.enabled" => %{value: false}}}} =
             :erpc.call(second, PeerFixture, :query_policy, [b])
  end

  defp policy_context(db, tenant, cell, boot, enabled) do
    Postgrex.query!(
      db.admin,
      """
      INSERT INTO public.operator_settings (tenant_id, key, value, inserted_at, updated_at)
      VALUES ($1::text::uuid, 'query.enabled', $2, now(), now())
      """,
      [tenant, %{"value" => enabled}]
    )

    Postgrex.query!(
      db.admin,
      """
      INSERT INTO public.operator_setting_revisions (tenant_id, key, revision)
      VALUES ($1::text::uuid, 'query.enabled', 1)
      """,
      [tenant]
    )

    TestDatabase.context(db, %{
      tenant_id: tenant,
      cell_id: cell,
      boot_id: boot,
      purpose: :query_policy_read
    })
  end

  defp projects(peer, context), do: :erpc.call(peer, PeerFixture, :projects, [context])
end
