defmodule Ixway.Management.AuthorityManifestClusterTest do
  use Ixway.DataCase, async: false
  alias Ixway.{AuthorityManifestFixtures, ManagedAuthority, ManagementCluster, Repo}
  alias Ixway.Management.{Assertion, Authority, AuthorityManifest}
  import Ixway.AuthorityFixtures, only: [signed: 3]
  import Ixway.ManagementFixtures, only: [assertion: 2]
  @moduletag :distributed
  @moduletag timeout: 120_000

  test "two SQL-backed nodes atomically adopt 1,000 principals and retain their own boot challenges" do
    [a, b] = peers = ManagementCluster.start!()
    f = fixture()
    :ok = ManagementCluster.bind!(peers, f)
    {users, bindings} = :erpc.call(a, AuthorityManifestFixtures, :population, [1000])
    ids = Enum.map(users, & &1.id)
    entries = Enum.map(bindings, &AuthorityManifestFixtures.principal/1)
    {hash, packets} = AuthorityManifestFixtures.pages(f, entries, 1)

    packets
    |> Task.async_stream(
      fn p ->
        peer = Enum.at(peers, rem(p["page_index"], 2))
        :erpc.call(peer, AuthorityManifest, :stage, [signed(f, p, "authority.manifest.stage"), p])
      end,
      max_concurrency: 2,
      timeout: 30_000
    )
    |> Enum.each(fn result -> assert {:ok, {:ok, _}} = result end)

    for peer <- peers,
        do: assert(:erpc.call(peer, ManagementCluster, :eligible_count, [ids]) == 0)

    ownership = %{
      "revision" => 1,
      "grants" => [
        %{
          "directory_id" => hd(bindings).directory_id,
          "grant_id" => Ecto.UUID.generate(),
          "membership_generation" => 1
        }
      ]
    }

    issued = System.system_time(:millisecond)
    publications = Enum.map(peers, &{&1, publication(&1, f, hash, ownership, issued)})

    publications
    |> Task.async_stream(
      fn {peer, p} ->
        :erpc.call(peer, Authority, :publish_manifest, [
          signed(f, p, "authority.manifest.publish"),
          p
        ])
      end,
      max_concurrency: 2,
      timeout: 30_000
    )
    |> Enum.each(fn result -> assert {:ok, {:ok, _}} = result end)

    for peer <- peers do
      assert :erpc.call(peer, ManagementCluster, :eligible_count, [ids]) == 1000
    end

    assert %{rows: [[1000]]} =
             :erpc.call(a, Repo, :query!, [
               "SELECT count(*) FROM managed_authority_principals WHERE eligible",
               []
             ])

    [{_, first}, {_, second}] = publications
    refute first["node_instance"] == second["node_instance"]

    assert {:error, :fresh_challenge_required} =
             :erpc.call(b, Authority, :publish_manifest, [
               signed(f, first, "authority.manifest.publish"),
               first
             ])

    :ok = :erpc.call(b, Supervisor, :terminate_child, [Ixway.Supervisor, ManagedAuthority])
    {:ok, _} = :erpc.call(b, Supervisor, :restart_child, [Ixway.Supervisor, ManagedAuthority])
    assert :erpc.call(b, ManagementCluster, :eligible_count, [ids]) == 0
    assert :erpc.call(a, ManagementCluster, :eligible_count, [ids]) == 1000

    assert {:error, :fresh_challenge_required} =
             :erpc.call(b, Authority, :publish_manifest, [
               signed(f, second, "authority.manifest.publish"),
               second
             ])

    renewed = publication(b, f, hash, ownership, System.system_time(:millisecond))

    assert {:ok, _} =
             :erpc.call(b, Authority, :publish_manifest, [
               signed(f, renewed, "authority.manifest.publish"),
               renewed
             ])

    assert :erpc.call(b, ManagementCluster, :eligible_count, [ids]) == 1000
  end

  defp publication(peer, f, hash, ownership, now) do
    {:ok, challenge} =
      :erpc.call(peer, Authority, :challenge, [assertion(f, %{"scope" => ["authority:write"]})])

    challenge
    |> Map.delete("max_validity_ms")
    |> Map.merge(%{
      "operation_id" => Ecto.UUID.generate(),
      "revision" => 1,
      "issued_at_ms" => now,
      "expires_at_ms" => now + 55_000,
      "security_eligible" => true,
      "inference_allowed" => true,
      "manifest_sha256" => hash,
      "ownership" => ownership
    })
  end

  defp fixture do
    id = Ecto.UUID.generate()
    key = JOSE.JWK.generate_key({:ec, :secp256r1})
    {_, public} = key |> JOSE.JWK.to_public() |> JOSE.JWK.to_map()

    trust = %{
      "issuer" => "urn:example:directory",
      "subject" => "directory",
      "keys" => [Map.put(public, "kid", "key-1")],
      "scopes" => Assertion.scopes()
    }

    %{
      id: id,
      key: key,
      trust: trust,
      bootstrap: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false),
      payload: %{
        "installation_id" => id,
        "operation_id" => Ecto.UUID.generate(),
        "expected_revision" => 0,
        "trust" => trust
      }
    }
  end
end
