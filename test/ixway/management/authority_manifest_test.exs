defmodule Ixway.Management.AuthorityManifestTest do
  use Ixway.DataCase, async: false
  import Ixway.AuthorityFixtures, only: [signed: 3]
  import Ixway.AuthorityManifestFixtures, except: [principal: 1]
  alias Ixway.AuthorityFixtures
  alias Ixway.{ManagedAuthority, Management}
  alias Ixway.Management.{Authority, AuthorityManifest, Canonical, Contract}

  setup do
    {f, owner, binding} = Ixway.OIDCFixtures.external_user_fixture()
    %{f: f, owner: owner, owner_entry: AuthorityFixtures.principal(binding)}
  end

  test "1,000 separately bound principals adopt atomically after a complete sixteen-page manifest",
       ctx do
    {users, bindings} = population(999)
    entries = [ctx.owner_entry | Enum.map(bindings, &Ixway.AuthorityManifestFixtures.principal/1)]
    {hash, packets} = pages(ctx.f, entries)
    assert length(packets) == 16
    refute ManagedAuthority.user?(hd(users).id)

    for packet <- packets do
      assert byte_size(Canonical.encode(packet)) < 32_768
      assert {:ok, result} = stage(ctx.f, packet)
      valid_contract!("authority_manifest_page", packet)
      valid_contract!("authority_manifest_stage_result", result)
      assert result["complete"] == (packet["page_index"] == 15)
      refute ManagedAuthority.user?(hd(users).id)
    end

    full =
      AuthorityFixtures.payload_fixture(ctx.f, [], %{"principals" => entries, "revision" => 2})

    assert {:error, :invalid_input} =
             Authority.publish(AuthorityFixtures.signed(ctx.f, full), full)

    publication = lease(ctx.f, hash)
    valid_contract!("authority_manifest_request", publication)
    assert {:ok, receipt} = publish(ctx.f, publication)
    valid_contract!("authority_result", receipt)
    assert Enum.all?(users, &ManagedAuthority.user?(&1.id))
    assert ManagedAuthority.user?(ctx.owner.id)

    assert Repo.query!(
             "SELECT count(*),count(DISTINCT user_id) FROM managed_authority_principals WHERE eligible"
           ).rows == [[1000, 1000]]
  end

  test "missing pages, contradictory pages and duplicate identities never grant a partial projection",
       ctx do
    {users, bindings} = population(64)
    entries = [ctx.owner_entry | Enum.map(bindings, &Ixway.AuthorityManifestFixtures.principal/1)]
    {hash, [first, second]} = pages(ctx.f, entries)
    assert {:ok, %{"complete" => false}} = stage(ctx.f, first)
    assert {:error, :manifest_incomplete} = publish(ctx.f, lease(ctx.f, hash))
    changed = put_in(first, ["principals", Access.at(0), "eligible"], false)
    assert {:error, :idempotency_conflict} = stage(ctx.f, fresh(changed))
    duplicate = %{second | "principals" => [ctx.owner_entry]}
    assert {:error, :invalid_manifest} = stage(ctx.f, fresh(duplicate))
    refute Enum.any?(users, &ManagedAuthority.user?(&1.id))
    assert Repo.query!("SELECT complete FROM managed_authority_manifests").rows == [[false]]
    assert {:ok, %{"complete" => true}} = stage(ctx.f, second)
    assert {:ok, _} = publish(ctx.f, lease(ctx.f, hash))
    assert Enum.all?(users, &ManagedAuthority.user?(&1.id))
  end

  test "foreign eras, page ceilings, unknown keys and invalid content hashes fail closed", ctx do
    {_hash, [packet]} = pages(ctx.f, [ctx.owner_entry])

    for changes <- [
          %{"installation_id" => Ecto.UUID.generate()},
          %{"authority_epoch" => 2},
          %{"placement_generation" => 2},
          %{"page_count" => 17},
          %{"page_index" => 1},
          %{"extra" => true},
          %{"manifest_sha256" => String.duplicate("0", 64)},
          %{"principals" => List.duplicate(ctx.owner_entry, 65)}
        ] do
      assert {:error, _} = stage(ctx.f, fresh(Map.merge(packet, changes))), inspect(changes)
    end

    assert Repo.query!("SELECT count(*) FROM managed_authority_manifests").rows == [[0]]
    assert ManagedAuthority.user?(ctx.owner.id)
  end

  test "bounded cleanup and explicit discard retain immutable stage receipts", ctx do
    {_users, bindings} = population(64)
    entries = [ctx.owner_entry | Enum.map(bindings, &Ixway.AuthorityManifestFixtures.principal/1)]

    staged =
      for revision <- 2..5 do
        {hash, [first | _]} = pages(ctx.f, entries, revision)
        assert {:ok, _} = stage(ctx.f, first)
        {hash, first}
      end

    {hash, [next | _]} = pages(ctx.f, entries, 6)
    assert {:error, :staging_capacity} = stage(ctx.f, next)
    {expired_hash, expired} = hd(staged)

    Repo.query!(
      "UPDATE managed_authority_manifests SET expires_at=clock_timestamp()-interval '1 second' WHERE manifest_hash=$1",
      [Base.decode16!(expired_hash, case: :lower)]
    )

    assert {:ok, _} = stage(ctx.f, next)

    assert {:ok, %{"receipts" => [%{"kind" => "authority.manifest.stage"}]}} =
             Management.operation(
               Ixway.ManagementFixtures.assertion(ctx.f),
               expired["operation_id"]
             )

    assert Repo.query!("SELECT count(*) FROM managed_authority_manifests").rows == [[4]]

    discard =
      Map.take(
        next,
        ~w(operation_id installation_id authority_epoch placement_generation manifest_sha256)
      )
      |> fresh()

    assert {:ok, %{"discarded" => true} = receipt} =
             AuthorityManifest.discard(
               signed(ctx.f, discard, "authority.manifest.discard"),
               discard
             )

    valid_contract!("authority_manifest_discard", discard)
    valid_contract!("authority_manifest_discard_result", receipt)
    assert Repo.query!("SELECT count(*) FROM managed_authority_manifests").rows == [[3]]
    assert {:error, :manifest_unavailable} = publish(ctx.f, lease(ctx.f, hash, 6))

    assert Repo.query!(
             "SELECT count(*) FROM management_receipts WHERE kind='authority.manifest.stage'"
           ).rows == [[5]]
  end

  test "a cached projection cannot revive a consumed challenge or a replacement authority process",
       ctx do
    {hash, packets} = pages(ctx.f, [ctx.owner_entry])
    Enum.each(packets, fn packet -> assert {:ok, _} = stage(ctx.f, packet) end)
    publication = lease(ctx.f, hash)
    assert {:ok, _} = publish(ctx.f, publication)
    assert {:error, :fresh_challenge_required} = publish(ctx.f, publication)
    :ok = Supervisor.terminate_child(Ixway.Supervisor, ManagedAuthority)
    {:ok, _} = Supervisor.restart_child(Ixway.Supervisor, ManagedAuthority)
    refute ManagedAuthority.user?(ctx.owner.id)
    assert {:error, :fresh_challenge_required} = publish(ctx.f, publication)
    refute ManagedAuthority.user?(ctx.owner.id)
    assert {:ok, _} = publish(ctx.f, lease(ctx.f, hash))
    assert ManagedAuthority.user?(ctx.owner.id)
  end

  defp fresh(payload), do: Map.put(payload, "operation_id", Ecto.UUID.generate())
  defp stage(f, p), do: AuthorityManifest.stage(signed(f, p, "authority.manifest.stage"), p)

  defp publish(f, p),
    do: Authority.publish_manifest(signed(f, p, "authority.manifest.publish"), p)

  defp valid_contract!(name, value) do
    assert {:ok, _} = JSV.validate(value, Contract.schema(name) |> JSV.build!())
  end
end
