defmodule Ixway.InstallationRestoreTest do
  use ExUnit.Case, async: false
  alias Ecto.Adapters.Postgres
  alias Ixway.{Drain, Installation, Management, Repo}
  alias Ixway.Installation.Restore
  alias Ixway.Management.Assertion
  @moduletag :capture_log

  setup_all do
    key = JOSE.JWK.generate_key({:ec, :secp256r1})
    {_, public} = key |> JOSE.JWK.to_public() |> JOSE.JWK.to_map()
    id = Ecto.UUID.generate()

    trust = %{
      "issuer" => "urn:restore:directory",
      "subject" => "directory",
      "keys" => [Map.put(public, "kid", "restore")],
      "scopes" => Assertion.scopes()
    }

    binding = %{
      "version" => 1,
      "installation_id" => id,
      "operation_id" => Ecto.UUID.generate(),
      "authority_epoch" => 4,
      "placement_generation" => 2,
      "trust" => trust
    }

    assert {:error, :runtime_running} = Restore.run(binding)

    previous = Application.get_env(:ixway, Installation)

    config =
      Repo.config()
      |> Keyword.delete(:url)
      |> Keyword.merge(
        database: "ixway_restore_test_" <> Base.encode16(:crypto.strong_rand_bytes(8)),
        pool: DBConnection.ConnectionPool
      )

    :ok = Postgres.storage_up(config)
    :ok = Application.stop(:ixway)
    {:ok, pool} = Repo.start_link(config)
    Process.unlink(pool)

    on_exit(fn ->
      if Process.alive?(pool), do: Supervisor.stop(pool)
      Ixway.DataCase.drop_database!(config)

      if previous,
        do: Application.put_env(:ixway, Installation, previous),
        else: Application.delete_env(:ixway, Installation)

      # The offline drill models a fresh VM. Application.stop/1 ran the real
      # shutdown drain, whose boot-long flag deliberately survives app restarts.
      Drain.reset()
      {:ok, _} = Application.ensure_all_started(:ixway)
      refute Drain.draining?()
      # As at initial test boot, let the real principal seed finish before the
      # next module takes the restored original pool back to manual ownership.
      case List.keyfind(Supervisor.which_children(Ixway.Supervisor), Ixway.Org.KeySeed, 0) do
        {_, seed, _, _} when is_pid(seed) ->
          ref = Process.monitor(seed)

          receive do
            {:DOWN, ^ref, :process, ^seed, :normal} -> :ok
          after
            10_000 -> raise "restored test application seed did not finish"
          end

        _ ->
          :ok
      end
    end)

    # This VM already migrated the ordinary test database. Reuse those exact
    # modules rather than compiling their files again for the owned restore DB.
    migrations =
      Application.app_dir(:ixway, "priv/repo/migrations")
      |> Path.join("*.exs")
      |> Path.wildcard()
      |> Enum.map(fn file ->
        [version, name] = file |> Path.basename(".exs") |> String.split("_", parts: 2)
        module = Module.concat(Ixway.Repo.Migrations, Macro.camelize(name))
        unless Code.ensure_loaded?(module), do: Code.compile_file(file)
        {String.to_integer(version), module}
      end)

    Ecto.Migrator.run(Repo, migrations, :up, all: true, log: false)
    Application.put_env(:ixway, Installation, mode: :managed, expected_id: id)
    secret = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    {:ok, _} = Installation.initialize(id, secret)

    {:ok, _} =
      Management.bind(secret, %{
        "installation_id" => id,
        "operation_id" => Ecto.UUID.generate(),
        "expected_revision" => 0,
        "trust" => trust
      })

    %{binding: binding, key: key}
  end

  test "offline restore invalidates rolled-back authority once and preserves application evidence",
       %{binding: b} do
    user =
      Repo.insert!(%Ixway.Accounts.User{
        email: "restore@example.invalid",
        identity_source: "external",
        status: "active",
        role: "operator",
        people_read: true
      })

    local =
      Repo.insert!(%Ixway.Accounts.User{
        email: "local-restore@example.invalid",
        hashed_password: "old-password-hash",
        totp_secret: <<1, 2, 3>>,
        status: "active"
      })

    key =
      Repo.insert!(%Ixway.Gateway.Key{
        name: "restored",
        key_hash: :crypto.strong_rand_bytes(32),
        owner_user_id: user.id,
        issued_by_user_id: user.id,
        custody_kind: "personal",
        expires_at: DateTime.add(DateTime.utc_now(:second), 3600),
        project_id: "00000000-0000-0000-0000-000000000001"
      })

    token =
      Repo.insert!(%Ixway.Accounts.UserToken{
        token: :crypto.strong_rand_bytes(32),
        context: "session",
        user_id: local.id,
        authenticated_method: "password",
        authenticated_at: DateTime.utc_now(:second)
      })

    Repo.query!(
      "INSERT INTO usage_policy_state(id,document,updated_at) VALUES('deployment-evidence',$1,now())",
      [%{"custody" => "preserve byte-for-byte"}]
    )

    before = evidence()

    assert {:error, :invalid_binding} = Restore.run(Map.put(b, "extra", true))

    assert {:error, :installation_mismatch} =
             Restore.run(%{b | "installation_id" => Ecto.UUID.generate()})

    assert {:error, :stale_restore} = Restore.run(%{b | "authority_epoch" => 1})
    assert {:ok, {:error, :outer_transaction}} = Repo.transaction(fn -> Restore.run(b) end)
    assert Repo.get!(Ixway.Gateway.Key, key.id).status == "active"

    assert {:ok, result} = Restore.run(b)
    assert result["authority_epoch"] == 4
    assert result["credentials_invalidated"] == 1
    assert Installation.current().authority_epoch == 4
    assert Installation.current().placement_generation == 2

    assert {:error, :installation_mismatch} =
             Installation.ensure(
               mode: :managed,
               expected_id: b["installation_id"],
               expected_authority_epoch: 5
             )

    assert {:error, :installation_mismatch} =
             Installation.ensure(
               mode: :managed,
               expected_id: b["installation_id"],
               expected_placement_generation: 3
             )

    assert {:ok, _} =
             Installation.ensure(
               mode: :managed,
               expected_id: b["installation_id"],
               expected_authority_epoch: 4,
               expected_placement_generation: 2
             )

    assert Repo.get!(Ixway.Gateway.Key, key.id).status == "revoked"
    assert Repo.get(Ixway.Accounts.UserToken, token.id) == nil

    assert %{hashed_password: nil, totp_secret: nil, status: "suspended"} =
             Repo.get!(Ixway.Accounts.User, local.id)

    assert %{role: "member", people_read: false, access_version: 2} =
             Repo.get!(Ixway.Accounts.User, user.id)

    assert evidence() == before

    replacement =
      Repo.insert!(%Ixway.Gateway.Key{
        name: "new",
        key_hash: :crypto.strong_rand_bytes(32),
        owner_user_id: user.id,
        issued_by_user_id: user.id,
        custody_kind: "personal",
        expires_at: DateTime.add(DateTime.utc_now(:second), 3600),
        project_id: "00000000-0000-0000-0000-000000000001"
      })

    assert {:ok, ^result} = Restore.run(b)
    assert Repo.get!(Ixway.Gateway.Key, replacement.id).status == "active"
    assert {:error, :restore_conflict} = Restore.run(put_in(b, ["trust", "subject"], "changed"))
    assert {:error, :stale_restore} = Restore.run(%{b | "operation_id" => Ecto.UUID.generate()})
    assert evidence() == before

    assert [[1]] =
             Repo.query!("SELECT count(*) FROM management_receipts WHERE kind='storage.restore'").rows
  end

  defp evidence,
    do: Repo.query!("SELECT document FROM usage_policy_state WHERE id='deployment-evidence'").rows
end
