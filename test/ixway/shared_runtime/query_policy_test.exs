defmodule Ixway.SharedRuntime.QueryPolicyTest do
  use ExUnit.Case, async: false

  alias Ixway.Repo
  alias Ixway.SharedRuntime.{Context, QueryPolicy, SQL, TestAdapter, TestDatabase}

  test "populated override, actor attribution and reset revision survive tenant conversion" do
    db = TestDatabase.start(&start_supervised!/1, :pricing)
    installation = Ecto.UUID.generate()
    tenant_a = Ecto.UUID.generate()
    tenant_b = Ecto.UUID.generate()
    actor = Ecto.UUID.generate()
    seed(db.admin, installation, actor)

    assert {:error, %Postgrex.Error{postgres: %{code: :invalid_parameter_value}}} =
             TestDatabase.convert_query_policy(db, Ecto.UUID.generate(), tenant_a)

    assert %{rows: [[^actor]]} =
             Postgrex.query!(
               db.admin,
               """
               SELECT updated_by_id::text FROM public.operator_settings WHERE key = 'query.enabled'
               """,
               []
             )

    assert {:ok, _} = TestDatabase.convert_query_policy(db, installation, tenant_a)

    assert %{rows: [[^tenant_a, ^actor]]} =
             Postgrex.query!(
               db.admin,
               """
               SELECT tenant_id::text, updated_by_id::text
               FROM public.operator_settings WHERE key = 'query.enabled'
               """,
               []
             )

    assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
             Postgrex.query(
               db.admin,
               """
               INSERT INTO public.operator_settings (tenant_id, key, value, updated_by_id, inserted_at, updated_at)
               VALUES ($1::text::uuid, 'query.enabled', '{"value": true}', $2::text::uuid, now(), now())
               """,
               [tenant_b, actor]
             )

    insert_override(db.admin, tenant_b, true)

    fields = %{
      purpose: :query_policy_read,
      cell_id: Ecto.UUID.generate(),
      boot_id: Ecto.UUID.generate()
    }

    a = TestDatabase.context(db, Map.put(fields, :tenant_id, tenant_a))
    b = TestDatabase.context(db, Map.put(fields, :tenant_id, tenant_b))

    TestDatabase.on_pool(db.reader, fn ->
      assert %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")

      assert {:ok, %{tenant_id: ^tenant_a, settings: settings}} = read(a)
      assert settings["query.enabled"] == %{state: :override, value: false, revision: 3}
      assert settings["query.row_cap"] == %{state: :unset, revision: 7}
      refute Map.has_key?(settings, "routing.dispatch")

      assert {:ok, %{tenant_id: ^tenant_b, settings: settings}} = read(b)
      assert settings["query.enabled"] == %{state: :override, value: true, revision: 1}
      assert settings["query.row_cap"] == %{state: :unset, revision: 0}

      assert {:ok, %{rows: [[^tenant_a, "query.enabled"]]}} =
               SQL.transact(TestAdapter, a, Repo, :read, fn ->
                 Repo.query("SELECT tenant_id::text, key FROM public.operator_settings")
               end)

      assert %{rows: [[^pid, 0]]} =
               Repo.query!(
                 "SELECT pg_backend_pid(), count(tenant_id) FROM public.operator_settings"
               )

      assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
               SQL.transact(TestAdapter, a, Repo, :read, fn ->
                 Repo.query("SELECT updated_by_id FROM public.operator_settings")
               end)

      Postgrex.query!(
        db.admin,
        """
        UPDATE public.operator_settings SET value = 'null'::jsonb
        WHERE tenant_id = $1::text::uuid AND key = 'query.enabled'
        """,
        [tenant_a]
      )

      assert {:error, :policy_unavailable} = read(a)
      assert {:ok, %{tenant_id: ^tenant_b}} = read(b)

      Postgrex.query!(
        db.admin,
        """
        UPDATE public.operator_settings SET value = '{"value": false}'::jsonb
        WHERE tenant_id = $1::text::uuid AND key = 'query.enabled'
        """,
        [tenant_a]
      )

      assert {:ok, %{tenant_id: ^tenant_a}} = read(a)
      assert {:error, :unauthenticated} = QueryPolicy.read(TestAdapter, Repo)
      assert {:error, :policy_unavailable} = read_unbound(db, a)
      assert {:ok, %{tenant_id: ^tenant_b}} = read(b)

      Postgrex.query!(
        db.admin,
        "ALTER TABLE public.operator_setting_revisions DISABLE ROW LEVEL SECURITY",
        []
      )

      assert {:error, :policy_unavailable} = read(b)
    end)
  end

  defp read(context) do
    {:ok, result} =
      Context.within(TestAdapter, context, fn -> QueryPolicy.read(TestAdapter, Repo) end)

    result
  end

  defp read_unbound(db, context) do
    Postgrex.query!(
      db.admin,
      """
      UPDATE ixway_scope.assignments SET generation = generation + 1 WHERE id = $1::text::uuid
      """,
      [context.assignment_id]
    )

    read(context)
  end

  defp insert_override(admin, tenant, value) do
    Postgrex.query!(
      admin,
      """
      INSERT INTO public.operator_settings (tenant_id, key, value, inserted_at, updated_at)
      VALUES ($1::text::uuid, 'query.enabled', $2, now(), now())
      """,
      [tenant, %{"value" => value}]
    )

    Postgrex.query!(
      admin,
      """
      INSERT INTO public.operator_setting_revisions (tenant_id, key, revision)
      VALUES ($1::text::uuid, 'query.enabled', 1)
      """,
      [tenant]
    )
  end

  defp seed(admin, installation, actor) do
    Postgrex.query!(
      admin,
      """
      INSERT INTO public.installation_identity (id, mode) VALUES ($1::text::uuid, 'standalone')
      """,
      [installation]
    )

    Postgrex.query!(
      admin,
      """
      INSERT INTO public.users (id, email, inserted_at, updated_at)
      VALUES ($1::text::uuid, 'legacy-actor@example.test', now(), now())
      """,
      [actor]
    )

    Postgrex.query!(
      admin,
      """
      INSERT INTO public.operator_settings (key, value, updated_by_id, inserted_at, updated_at)
      VALUES ('query.enabled', '{"value": false}', $1::text::uuid, now(), now()),
             ('routing.dispatch', '{"value": {}}', NULL, now(), now())
      """,
      [actor]
    )

    Postgrex.query!(
      admin,
      """
      INSERT INTO public.operator_setting_revisions (key, revision)
      VALUES ('query.enabled', 3), ('query.row_cap', 7), ('routing.dispatch', 2)
      """,
      []
    )
  end
end
