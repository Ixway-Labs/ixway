defmodule Ixway.ManagementFixtures do
  @moduledoc false
  alias Ixway.{Installation, Management, Repo}
  alias Ixway.Management.Assertion

  def managed_fixture do
    previous = Application.get_env(:ixway, Installation)

    ExUnit.Callbacks.on_exit(fn ->
      if previous,
        do: Application.put_env(:ixway, Installation, previous),
        else: Application.delete_env(:ixway, Installation)

      # An activated snapshot arms an `{:authority_expired, tag}` timer up to
      # 55s out; left running it broadcasts `{:access_changed, :all, nil}` into
      # whichever later module is running, which empties `KeyCache`'s role
      # entries mid-test. Restart to drop the snapshot and its timer with the
      # fixture, as its entry already does.
      :ok = Supervisor.terminate_child(Ixway.Supervisor, Ixway.ManagedAuthority)
      {:ok, _} = Supervisor.restart_child(Ixway.Supervisor, Ixway.ManagedAuthority)
    end)

    Repo.query!("DELETE FROM management_receipts")
    Repo.query!("DELETE FROM managed_authority_snapshots")
    Repo.query!("DELETE FROM installation_identity")
    :ok = Supervisor.terminate_child(Ixway.Supervisor, Ixway.ManagedAuthority)
    {:ok, _} = Supervisor.restart_child(Ixway.Supervisor, Ixway.ManagedAuthority)
    id = Ecto.UUID.generate()
    token = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
    # Management tests exercise a deployment that is already initialized. Other
    # suites commit data to this database; only InstallationTest owns a fresh DB.
    Repo.query!(
      """
      INSERT INTO installation_identity (id,mode,bootstrap_hash,bootstrap_expires_at)
      VALUES ($1::text::uuid,'managed',$2,clock_timestamp()+interval '1 hour')
      """,
      [id, :crypto.hash(:sha256, token)]
    )

    Application.put_env(:ixway, Installation, mode: :managed, expected_id: id)
    key = JOSE.JWK.generate_key({:ec, :secp256r1})
    {_, public} = key |> JOSE.JWK.to_public() |> JOSE.JWK.to_map()

    trust = %{
      "issuer" => "urn:example:directory",
      "subject" => "directory",
      "keys" => [Map.put(public, "kid", "key-1")],
      "scopes" => Assertion.scopes()
    }

    payload = %{
      "installation_id" => id,
      "operation_id" => Ecto.UUID.generate(),
      "expected_revision" => 0,
      "trust" => trust
    }

    %{id: id, bootstrap: token, key: key, trust: trust, payload: payload}
  end

  def bound_fixture do
    fixture = managed_fixture()
    {:ok, _} = Management.bind(fixture.bootstrap, fixture.payload)
    fixture
  end

  def assertion(fixture, changes \\ %{}, opts \\ []) do
    now = System.system_time(:second)

    claims =
      Map.merge(
        %{
          "iss" => fixture.trust["issuer"],
          "sub" => fixture.trust["subject"],
          "aud" => "urn:ixway:installation:" <> fixture.id,
          "iat" => now,
          "nbf" => now,
          "exp" => now + 60,
          "jti" => Ecto.UUID.generate(),
          "epoch" => 1,
          "generation" => 1,
          "scope" => ["capabilities:read", "operations:read"]
        },
        changes
      )

    JOSE.JWT.sign(
      Keyword.get(opts, :key, fixture.key),
      %{
        "alg" => Keyword.get(opts, :alg, "ES256"),
        "kid" => "key-1",
        "typ" => Keyword.get(opts, :typ, "ixway-management+jwt")
      },
      claims
    )
    |> JOSE.JWS.compact()
    |> elem(1)
  end
end
