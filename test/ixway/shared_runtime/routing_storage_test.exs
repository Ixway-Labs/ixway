defmodule Ixway.SharedRuntime.RoutingStorageTest do
  use ExUnit.Case, async: false

  alias Ixway.Repo
  alias Ixway.Routing.{ControlState, TariffImport}
  alias Ixway.SharedRuntime.{SQL, TestAdapter, TestDatabase}

  @state_id "tariff:fixture"
  @source "fixture"

  test "populated routing state uses tenant keys on the same restricted database backends" do
    db = TestDatabase.start(&start_supervised!/1, :routing_state)
    installation = Ecto.UUID.generate()
    tenant_a = Ecto.UUID.generate()
    tenant_b = Ecto.UUID.generate()
    tariff_id = Ecto.UUID.generate()

    seed(db.admin, installation, tariff_id)

    assert {:error, %Postgrex.Error{postgres: %{code: :invalid_parameter_value}}} =
             TestDatabase.convert_routing_state(db, Ecto.UUID.generate(), tenant_a)

    assert %{rows: [["legacy"]]} =
             Postgrex.query!(
               db.admin,
               "SELECT document->>'status' FROM public.routing_control_state",
               []
             )

    assert {:ok, _} = TestDatabase.convert_routing_state(db, installation, tenant_a)

    cell = Ecto.UUID.generate()
    boot = Ecto.UUID.generate()
    attrs = %{cell_id: cell, boot_id: boot}
    a = TestDatabase.context(db, Map.put(attrs, :tenant_id, tenant_a))
    b = TestDatabase.context(db, Map.put(attrs, :tenant_id, tenant_b))

    assert {:ok, {reader_pid, %{"status" => "legacy"}, "legacy-digest"}} =
             snapshot(db, a, tariff_id)

    assert {:ok, {^reader_pid, nil, nil}} = snapshot(db, b, tariff_id)

    TestDatabase.on_pool(db.reader, fn ->
      assert %{rows: [[^reader_pid, 0, 0]]} =
               Repo.query!("""
               SELECT pg_backend_pid(),
                 (SELECT count(*) FROM public.routing_control_state),
                 (SELECT count(*) FROM public.routing_tariff_imports)
               """)
    end)

    assert {:error, :aborted} =
             scoped(db.writer, b, :write, fn ->
               assert {:ok, :changed} = replace_state(%{"status" => "rolled back"})
               {:error, :aborted}
             end)

    assert {:ok, {^reader_pid, nil, nil}} = snapshot(db, b, tariff_id)

    assert {:ok, writer_pid} =
             scoped(db.writer, b, :write, fn ->
               assert {:ok, :changed} = replace_state(%{"status" => "sibling"})

               Repo.insert!(%TariffImport{
                 id: tariff_id,
                 source: @source,
                 digest: "sibling-digest",
                 document: %{"version" => 1}
               })

               {:ok, backend()}
             end)

    assert {:ok, {^reader_pid, %{"status" => "sibling"}, "sibling-digest"}} =
             snapshot(db, b, tariff_id)

    assert {:ok, {^reader_pid, %{"status" => "legacy"}, "legacy-digest"}} =
             snapshot(db, a, tariff_id)

    assert {:ok, ^writer_pid} =
             scoped(db.writer, a, :write, fn ->
               assert {:ok, :changed} = replace_state(%{"status" => "updated legacy"})
               {:ok, backend()}
             end)

    assert {:ok, {^reader_pid, %{"status" => "sibling"}, "sibling-digest"}} =
             snapshot(db, b, tariff_id)

    assert {:ok, {^reader_pid, %{"status" => "updated legacy"}, "legacy-digest"}} =
             snapshot(db, a, tariff_id)

    assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
             scoped(db.writer, a, :write, fn ->
               Repo.query(
                 "UPDATE public.routing_control_state SET tenant_id = $1::text::uuid",
                 [tenant_b]
               )
             end)

    assert {:error, %Postgrex.Error{postgres: %{code: :read_only_sql_transaction}}} =
             scoped(db.reader, a, :read, fn ->
               Repo.query("UPDATE public.routing_control_state SET document = '{}'::jsonb")
             end)

    assert {:ok, {^reader_pid, %{"status" => "updated legacy"}, "legacy-digest"}} =
             snapshot(db, a, tariff_id)
  end

  defp snapshot(db, context, tariff_id) do
    scoped(db.reader, context, :read, fn ->
      state = Repo.get(ControlState, @state_id)
      tariff = Repo.get(TariffImport, tariff_id)
      {:ok, {backend(), state && state.document, tariff && tariff.digest}}
    end)
  end

  defp scoped(pool, context, access, fun) do
    TestDatabase.on_pool(pool, fn -> SQL.transact(TestAdapter, context, Repo, access, fun) end)
  end

  defp backend do
    %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")
    pid
  end

  defp replace_state(document),
    do: ControlState.transact(@state_id, fn _ -> {document, :changed} end)

  defp seed(admin, installation, tariff_id) do
    Postgrex.query!(
      admin,
      "INSERT INTO public.installation_identity (id, mode) VALUES ($1::text::uuid, 'standalone')",
      [installation]
    )

    Postgrex.query!(
      admin,
      """
      INSERT INTO public.routing_control_state (id, document, inserted_at, updated_at)
      VALUES ($1, '{"status":"legacy"}', now(), now())
      """,
      [@state_id]
    )

    Postgrex.query!(
      admin,
      """
      INSERT INTO public.routing_tariff_imports (id, source, digest, document, inserted_at)
      VALUES ($1::text::uuid, $2, 'legacy-digest', '{"version":1}', now())
      """,
      [tariff_id, @source]
    )
  end
end
