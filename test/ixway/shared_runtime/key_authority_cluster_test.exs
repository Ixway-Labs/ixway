defmodule Ixway.SharedRuntime.KeyAuthorityClusterTest do
  use ExUnit.Case, async: false

  alias Ixway.Gateway.Keys
  alias Ixway.SharedRuntime.{PeerFixture, TestDatabase}

  @moduletag :distributed

  test "each replica admits keys for the verified tenant and fences revoked authority" do
    db = TestDatabase.start(&start_supervised!/1, :pricing)
    installation = Ecto.UUID.generate()
    tenant_a = Ecto.UUID.generate()
    tenant_b = Ecto.UUID.generate()
    project_a = db.project
    project_b = Ecto.UUID.generate()
    cell = Ecto.UUID.generate()

    Postgrex.query!(
      db.admin,
      "INSERT INTO public.installation_identity (id, mode) VALUES ($1::text::uuid, 'standalone')",
      [installation]
    )

    auth_a = "ixk_shared_fixture_a"
    auth_b = "ixk_shared_fixture_b"
    key_a = seed_legacy(db, project_a, auth_a)

    assert {:error, %Postgrex.Error{postgres: %{code: :invalid_parameter_value}}} =
             TestDatabase.convert_inference_keys(db, Ecto.UUID.generate(), tenant_a)

    project_revision = "SELECT revision FROM public.projects WHERE id = $1::text::uuid"
    assert %{rows: [[revision]]} = Postgrex.query!(db.admin, project_revision, [project_a])
    assert {:ok, _} = TestDatabase.convert_inference_keys(db, installation, tenant_a)
    assert %{rows: [[^revision]]} = Postgrex.query!(db.admin, project_revision, [project_a])
    TestDatabase.inference_project(db, tenant_b, project_b)
    key_b = TestDatabase.inference_key(db, tenant_b, project_b, auth_b)

    assert {:error, %Postgrex.Error{postgres: %{code: :foreign_key_violation}}} =
             Postgrex.query(
               db.admin,
               "UPDATE public.virtual_keys SET tenant_id = $1::text::uuid, name = 'cross-tenant' WHERE id = $2::text::uuid",
               [tenant_a, key_b]
             )

    cluster = start_supervised!({LocalCluster, {2, applications: [:mix, :logger]}})
    {:ok, peers} = LocalCluster.nodes(cluster)

    bindings =
      for peer <- peers do
        boot = Ecto.UUID.generate()
        assert {:ok, _} = db.reader.connect_peer.(peer, boot)
        assert :ok = :erpc.call(peer, PeerFixture, :key_authority, [cell, boot])

        attrs = %{cell_id: cell, boot_id: boot, purpose: :gateway_key_snapshot}
        {peer, context(db, attrs, tenant_a), context(db, attrs, tenant_b)}
      end

    for {peer, a, b} <- bindings do
      assert {:error, :authority_unavailable} = check(peer, a, auth_a)
      assert :ok = refresh(peer, a)
      assert :ok = refresh(peer, b)

      assert {:ok, %{key_id: ^key_a, project_id: ^project_a, credential_version: 7}} =
               check(peer, a, auth_a)

      assert {:ok, %{key_id: ^key_b, project_id: ^project_b}} = check(peer, b, auth_b)
      assert {:error, :unauthenticated} = check(peer, b, auth_a)
      assert {:error, :unauthenticated} = check(peer, a, auth_b)
    end

    [{_, a_first, _}, {second, _, _}] = bindings
    assert {:error, :unauthenticated} = check(second, a_first, auth_a)

    Postgrex.query!(
      db.admin,
      "UPDATE public.virtual_keys SET status = 'revoked' WHERE id = $1::text::uuid",
      [key_a]
    )

    for {peer, a, b} <- bindings do
      assert :ok = refresh(peer, a)
      assert {:error, :unauthenticated} = check(peer, a, auth_a)
      assert {:ok, %{key_id: ^key_b}} = check(peer, b, auth_b)
    end

    # A disconnected or stalled refresher cannot extend the last database lease.
    Process.sleep(5_050)

    for {peer, a, b} <- bindings do
      assert {:error, :authority_unavailable} = check(peer, a, auth_a)
      assert {:error, :authority_unavailable} = check(peer, b, auth_b)
    end
  end

  defp context(db, attrs, tenant),
    do: TestDatabase.context(db, Map.put(attrs, :tenant_id, tenant))

  defp refresh(peer, context), do: :erpc.call(peer, PeerFixture, :key_refresh, [context])

  defp check(peer, context, token),
    do: :erpc.call(peer, PeerFixture, :key_check, [context, token])

  defp seed_legacy(db, project, token) do
    key = Ecto.UUID.generate()

    Postgrex.query!(
      db.admin,
      """
      INSERT INTO public.virtual_keys (id, project_id, name, key_hash, inserted_at, updated_at, credential_version)
      VALUES ($1::text::uuid, $2::text::uuid, 'client', $3, now(), now(), 7)
      """,
      [key, project, Keys.hash_token(token)]
    )

    key
  end
end
