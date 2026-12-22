defmodule Ixway.Management.PrincipalsClusterTest do
  use Ixway.DataCase, async: false
  import Ixway.ManagementFixtures, only: [assertion: 1, assertion: 2]
  alias Ixway.{Installation, Management, Repo}
  alias Ixway.Management.Trust
  @moduletag :distributed
  @moduletag timeout: 120_000

  test "both real nodes use current SQL trust after key rotation and principal removal" do
    [a, b] = peers = Ixway.ManagementCluster.start!()
    id = Ecto.UUID.generate()
    bootstrap = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    directory =
      principal(
        id,
        "directory",
        ~w(capabilities:read operations:read directory:write authority:write)
      )

    runtime =
      principal(id, "runtime", ~w(capabilities:read operations:read runtime:read runtime:write))

    trust = %{"version" => 2, "principals" => [directory.trust, runtime.trust]}

    :erpc.call(a, Repo, :query!, ["DELETE FROM installation_identity", []])

    :erpc.call(a, Repo, :query!, [
      "INSERT INTO installation_identity(id,mode,bootstrap_hash,bootstrap_expires_at) VALUES($1::text::uuid,'managed',$2,clock_timestamp()+interval '1 hour')",
      [id, :crypto.hash(:sha256, bootstrap)]
    ])

    for peer <- peers do
      :erpc.call(peer, Application, :put_env, [
        :ixway,
        Installation,
        [mode: :managed, expected_id: id]
      ])
    end

    assert {:ok, _} =
             :erpc.call(a, Management, :bind, [
               bootstrap,
               %{
                 "installation_id" => id,
                 "operation_id" => Ecto.UUID.generate(),
                 "expected_revision" => 0,
                 "trust" => trust
               }
             ])

    token = assertion(runtime)
    for peer <- peers, do: assert({:ok, _} = :erpc.call(peer, Management, :discover, [token]))
    rotated = principal(id, "directory", directory.trust["scopes"])

    replacement = %{
      "operation_id" => Ecto.UUID.generate(),
      "installation_id" => id,
      "expected_epoch" => 1,
      "authority_epoch" => 2,
      "trust" => %{"version" => 2, "principals" => [rotated.trust]}
    }

    assert {:ok, receipt} = :erpc.call(a, Trust, :replace_from_deployment, [replacement])
    assert {:ok, ^receipt} = :erpc.call(b, Trust, :replace_from_deployment, [replacement])

    for peer <- peers do
      assert {:error, :unauthenticated} = :erpc.call(peer, Management, :discover, [token])

      for removed <- [runtime, directory] do
        assert {:error, :unauthenticated} =
                 :erpc.call(peer, Management, :discover, [assertion(removed, %{"epoch" => 2})])
      end

      assert {:ok, _} =
               :erpc.call(peer, Management, :discover, [assertion(rotated, %{"epoch" => 2})])
    end
  end

  defp principal(id, subject, scopes) do
    key = JOSE.JWK.generate_key({:ec, :secp256r1})
    {_, public} = key |> JOSE.JWK.to_public() |> JOSE.JWK.to_map()

    %{
      id: id,
      key: key,
      trust: %{
        "issuer" => "urn:example:" <> subject,
        "subject" => subject,
        "keys" => [Map.put(public, "kid", "key-1")],
        "scopes" => scopes
      }
    }
  end
end
