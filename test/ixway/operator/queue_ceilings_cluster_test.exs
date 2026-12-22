defmodule Ixway.Operator.QueueCeilingsClusterTest do
  use ExUnit.Case, async: false
  @moduletag :distributed
  @moduletag timeout: 120_000
  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.Operator.{ConfiguredOban, Setting, SettingRevision, Settings, SettingsCache}
  alias Ixway.Repo

  test "actual paused producers on shared SQL obey distinct node ceilings at boot and on updates" do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    Sandbox.mode(Repo, {:shared, self()})
    key = "jobs.default_concurrency"

    original =
      {Repo.get(Setting, key), Repo.get(SettingRevision, key),
       :ets.lookup(SettingsCache.table(), key)}

    source = "queue-ceiling-#{Ecto.UUID.generate()}"
    repo = Application.fetch_env!(:ixway, Repo)

    expected =
      System.get_env("MIX_TEST_DATABASE_PREFIX", "ixway_test") <>
        System.get_env("MIX_TEST_PARTITION", "")

    assert repo[:database] == expected and repo[:url] == nil
    repo = repo |> Keyword.put(:pool, DBConnection.ConnectionPool) |> Keyword.put(:pool_size, 4)

    oban =
      Application.fetch_env!(:ixway, Oban)
      |> Keyword.merge(
        queues: [default: [limit: 10, paused: true]],
        testing: :disabled,
        plugins: []
      )

    cluster = start_supervised!({LocalCluster, {2, applications: [:mix, :logger]}})
    {:ok, [small, large] = peers} = LocalCluster.nodes(cluster)

    try do
      for {peer, ceiling} <- [{small, 1}, {large, 3}] do
        :erpc.call(peer, Application, :put_env, [:ixway, Repo, repo, [persistent: true]])
        :erpc.call(peer, Application, :put_env, [:ixway, Oban, oban, [persistent: true]])

        :erpc.call(peer, Application, :put_env, [
          :ixway,
          ConfiguredOban,
          [queue_ceilings: [default: ceiling]],
          [persistent: true]
        ])

        :erpc.call(peer, Application, :put_env, [:swoosh, :api_client, false, [persistent: true]])
        {:ok, _} = :erpc.call(peer, Application, :ensure_all_started, [:ixway])
        assert %{limit: actual, paused: true} = queue(peer)
        assert actual <= ceiling
      end

      for shared <- [8, 1, 20] do
        assert {:ok, _} = :erpc.call(small, Settings, :put, [key, shared, nil, source])

        for {peer, ceiling} <- [{small, 1}, {large, 3}] do
          wanted = min(shared, ceiling)
          Ixway.TestSync.await({SettingsCache, peer}, fn -> queue(peer).limit == wanted end, 5000)
          assert %{limit: ^wanted, paused: true} = queue(peer)
        end
      end

      for peer <- peers, do: assert(:erpc.call(peer, Repo, :config, [])[:database] == expected)
    after
      {setting, revision, cached} = original

      Repo.query!("DELETE FROM operator_setting_changes WHERE setting_key=$1 AND source=$2", [
        key,
        source
      ])

      Repo.query!("DELETE FROM operator_settings WHERE key=$1", [key])
      Repo.query!("DELETE FROM operator_setting_revisions WHERE key=$1", [key])
      if setting, do: Repo.insert!(setting)
      if revision, do: Repo.insert!(revision)
      :ets.delete(SettingsCache.table(), key)
      Enum.each(cached, &:ets.insert(SettingsCache.table(), &1))
      Sandbox.checkin(Repo)
    end
  end

  defp queue(peer), do: :erpc.call(peer, Oban, :check_queue, [[queue: :default]])
end
