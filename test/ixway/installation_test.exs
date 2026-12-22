defmodule Ixway.InstallationTest do
  use ExUnit.Case, async: false
  alias Ecto.Adapters.Postgres
  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.{Installation, Repo}
  alias Ixway.Installation.Guard

  @moduletag :capture_log

  setup_all do
    # The ordinary suite intentionally exercises committed writes. A fresh-DB
    # invariant must own its database, not depend on test order or erase fixtures.
    database = "ixway_installation_test_" <> Base.encode16(:crypto.strong_rand_bytes(8))
    config = Repo.config() |> Keyword.delete(:url) |> Keyword.put(:database, database)
    :ok = Postgres.storage_up(config)
    on_exit(fn -> Ixway.DataCase.drop_database!(config) end)

    pool = start_supervised!({Repo, Keyword.put(config, :name, nil)})
    previous = Repo.put_dynamic_repo(pool)

    try do
      :ok = Sandbox.mode(pool, :auto)

      Ecto.Migrator.run(Repo, Application.app_dir(:ixway, "priv/repo/migrations"), :up,
        all: true,
        dynamic_repo: pool,
        log: false
      )

      {:ok, _} = Installation.ensure(mode: :standalone)
    after
      :ok = Sandbox.mode(pool, :manual)
      Repo.put_dynamic_repo(previous)
    end

    %{pool: pool}
  end

  setup %{pool: pool} do
    owner = Sandbox.start_owner!(pool, shared: true)
    on_exit(fn -> Sandbox.stop_owner(owner) end)
    previous = Repo.put_dynamic_repo(pool)
    on_exit(fn -> Repo.put_dynamic_repo(previous) end)
    :ok
  end

  test "standalone boot keeps its identity and cannot silently become managed" do
    original = Installation.current().id
    assert {:ok, %{id: ^original, mode: "standalone"}} = Installation.ensure(mode: :standalone)

    assert {:error, :installation_mismatch} =
             Installation.ensure(mode: :managed, expected_id: original)

    assert {:error, :already_initialized} = Installation.initialize(original, token())
  end

  test "a managed database must be initialized explicitly and refuses missing or wrong deployment identity" do
    Repo.query!("DELETE FROM installation_identity")
    id = Ecto.UUID.generate()
    secret = token()

    assert {:error, :managed_initialization_required} =
             Installation.ensure(mode: :managed, expected_id: id)

    assert {:ok, %{id: ^id, mode: "managed"}} = Installation.initialize(id, secret)
    assert {:ok, %{id: ^id}} = Installation.initialize(id, secret)
    assert {:error, :already_initialized} = Installation.initialize(id, token())
    assert {:error, :already_initialized} = Installation.initialize(Ecto.UUID.generate(), secret)
    assert {:ok, %{id: ^id}} = Installation.ensure(mode: :managed, expected_id: id)
    assert {:error, :installation_mismatch} = Installation.ensure(mode: :standalone)

    assert {:stop, :installation_mismatch} =
             Guard.init(mode: :managed, expected_id: Ecto.UUID.generate())
  end

  test "populated legacy databases cannot be claimed as a fresh managed installation" do
    Repo.query!("DELETE FROM installation_identity")
    Ixway.AccountsFixtures.user_fixture()
    assert {:error, :database_not_fresh} = Installation.initialize(Ecto.UUID.generate(), token())
    assert is_nil(Installation.current())
    assert {:ok, %{mode: "standalone"}} = Installation.ensure(mode: :standalone)
  end

  test "a changed connection policy is existing configuration, even when optional" do
    Repo.query!("DELETE FROM installation_identity")
    Repo.query!("UPDATE oidc_identity_policy SET connection='configured'")
    assert {:error, :database_not_fresh} = Installation.initialize(Ecto.UUID.generate(), token())
  end

  test "database constraints refuse relabeling even through a direct update" do
    assert_raise Postgrex.Error, ~r/installation binding is immutable/, fn ->
      Repo.query!("UPDATE installation_identity SET id=$1::text::uuid", [Ecto.UUID.generate()])
    end
  end

  test "a changed default project is existing configuration, even without a revision bump" do
    Repo.query!("DELETE FROM installation_identity")
    Repo.query!("UPDATE projects SET max_batch_bytes=max_batch_bytes+1")
    assert {:error, :database_not_fresh} = Installation.initialize(Ecto.UUID.generate(), token())
  end

  test "changed library metadata is not a fresh managed installation" do
    Repo.query!("DELETE FROM installation_identity")
    Repo.query!("UPDATE phoenix_mountable_schema SET version=version+1 WHERE library='tayori'")
    assert {:error, :database_not_fresh} = Installation.initialize(Ecto.UUID.generate(), token())
  end

  test "product news is existing customer data even with default library metadata" do
    Repo.query!("DELETE FROM installation_identity")
    Repo.insert!(%Tayori.Entry{slug: "existing-news"})
    assert {:error, :database_not_fresh} = Installation.initialize(Ecto.UUID.generate(), token())
  end

  defp token, do: :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
end
