defmodule Ixway.ManagementCluster do
  @moduledoc false
  alias Ecto.Adapters.Postgres
  alias ExUnit.Callbacks

  def start!(count \\ 2) do
    configured = Application.fetch_env!(:ixway, Ixway.Repo)
    prefix = System.fetch_env!("MIX_TEST_DATABASE_PREFIX")
    expected = prefix <> System.get_env("MIX_TEST_PARTITION", "")
    true = configured[:database] == expected and configured[:url] == nil
    database = prefix <> "mgmt_" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    true = byte_size(database) <= 63

    repo =
      configured
      |> Keyword.put(:database, database)
      |> Keyword.put(:pool, DBConnection.ConnectionPool)
      |> Keyword.put(:pool_size, 3)

    :ok = Postgres.storage_up(repo)

    Callbacks.on_exit(fn ->
      # The ExUnit supervisor has already stopped the owned peer VMs.
      Ixway.DataCase.drop_database!(repo)
    end)

    cluster =
      Callbacks.start_supervised!({LocalCluster, {count, applications: [:mix, :logger]}})

    {:ok, peers} = LocalCluster.nodes(cluster)

    Enum.each(peers, fn peer ->
      :erpc.call(peer, Application, :put_env, [:ixway, Ixway.Repo, repo, [persistent: true]])
      :erpc.call(peer, Application, :put_env, [:swoosh, :api_client, false, [persistent: true]])

      :erpc.call(peer, Application, :put_env, [
        :ixway,
        Oban,
        Keyword.put(Application.fetch_env!(:ixway, Oban), :queues, false),
        [persistent: true]
      ])
    end)

    :erpc.call(hd(peers), __MODULE__, :migrate!, [])

    Enum.each(peers, fn peer ->
      {:ok, _} = :erpc.call(peer, Application, :ensure_all_started, [:ixway])
    end)

    peers
  end

  # A separately owned VM can be halted without taking LocalCluster's linked
  # controller down. Clone only test-peer application configuration and code.
  def replacement!(template) do
    name = String.to_atom("ixway_crash_" <> Base.encode16(:crypto.strong_rand_bytes(6)))

    {:ok, controller, peer} =
      :peer.start(%{
        name: name,
        host: ~c"127.0.0.1",
        args: [
          ~c"-loader",
          ~c"inet",
          ~c"-hosts",
          ~c"127.0.0.1",
          ~c"-setcookie",
          Atom.to_charlist(:erlang.get_cookie())
        ],
        peer_down: :continue
      })

    Callbacks.on_exit(fn -> :peer.stop(controller) end)
    :ok = :erpc.call(peer, :code, :add_paths, [:code.get_path()])

    for {application, _, _} <- Application.loaded_applications(),
        {key, value} <- :erpc.call(template, Application, :get_all_env, [application]) do
      :ok = :erpc.call(peer, Application, :put_env, [application, key, value, [persistent: true]])
    end

    {:ok, _} = :erpc.call(peer, Application, :ensure_all_started, [:ixway])
    peer
  end

  def migrate! do
    {:ok, _} = Application.ensure_all_started(:ecto_sql)

    {:ok, _, _} =
      Ecto.Migrator.with_repo(Ixway.Repo, &Ecto.Migrator.run(&1, :up, all: true, log: false))

    :ok
  end

  def bind!(peers, f) do
    first = hd(peers)
    :erpc.call(first, Ixway.Repo, :query!, ["DELETE FROM installation_identity", []])

    :erpc.call(first, Ixway.Repo, :query!, [
      "INSERT INTO installation_identity(id,mode,bootstrap_hash,bootstrap_expires_at) VALUES($1::text::uuid,'managed',$2,clock_timestamp()+interval '1 hour')",
      [f.id, :crypto.hash(:sha256, f.bootstrap)]
    ])

    for peer <- peers do
      :erpc.call(peer, Application, :put_env, [
        :ixway,
        Ixway.Installation,
        [mode: :managed, expected_id: f.id]
      ])
    end

    {:ok, _} = :erpc.call(first, Ixway.Management, :bind, [f.bootstrap, f.payload])
    :ok
  end

  def eligible_count(ids), do: Enum.count(ids, &Ixway.ManagedAuthority.user?/1)
end
