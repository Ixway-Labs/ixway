defmodule Ixway.Operator.SettingsClusterTest do
  use ExUnit.Case, async: false
  require Ecto.Query
  @moduletag :distributed
  @moduletag timeout: 120_000
  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.{Accounts, Repo}
  alias Ixway.Accounts.{AccessAudit, User, UserToken}
  alias Ixway.Operator.{Setting, SettingRevision, Settings, SettingsCache}
  alias Ixway.PlatformAnalytics.{Buffer, Policy, Rollup}

  test "node-local usage counters add atomically and primary withdrawal fences a peer's stale queue" do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    Sandbox.mode(Repo, {:shared, self()})
    keys = ~w(analytics.local_enabled analytics.maintainer_enabled)

    original =
      for key <- keys,
          do:
            {key, Repo.get(Setting, key), Repo.get(SettingRevision, key),
             :ets.lookup(SettingsCache.table(), key)}

    source = "usage-peer-#{Ecto.UUID.generate()}"
    peers = start_committed_peers!()
    Buffer.reset()

    try do
      Settings.put("analytics.maintainer_enabled", false, nil, source)
      Settings.put("analytics.local_enabled", true, nil, source)
      policy = Policy.current()

      for peer <- peers do
        assert :ok = :erpc.call(peer, Buffer, :record, [policy, "explore", "view", "none", %{}])
      end

      results = Task.async_stream(peers, &:erpc.call(&1, Buffer, :flush, [])) |> Enum.to_list()
      assert results == [{:ok, :ok}, {:ok, :ok}]

      assert [%{count: 2}] =
               Repo.all(
                 Ecto.Query.from(r in Rollup, where: r.generation == ^policy.local_generation)
               )

      first = hd(peers)
      :erpc.call(first, Buffer, :record, [policy, "explore", "view", "none", %{}])
      # Persist without a cache publication, then re-enable before the peer
      # flushes. Primary revisions, not a notification, must fence this queue.
      Settings.persist("analytics.local_enabled", false, nil, source)
      Settings.persist("analytics.local_enabled", true, nil, source)
      assert :ok = :erpc.call(first, Buffer, :flush, [])
      assert :erpc.call(first, Buffer, :stats, []).stale_dropped == 1

      assert [%{count: 2}] =
               Repo.all(
                 Ecto.Query.from(r in Rollup, where: r.generation == ^policy.local_generation)
               )

      Repo.delete_all(
        Ecto.Query.from(r in Rollup, where: r.generation == ^policy.local_generation)
      )
    after
      restore_settings(original, source)
      Buffer.reset()
      Sandbox.checkin(Repo)
    end
  end

  defp restore_settings(original, source) do
    Repo.query!("DELETE FROM operator_setting_changes WHERE source = $1", [source])

    for {key, setting, revision, cached} <- original do
      Repo.query!("DELETE FROM operator_settings WHERE key = $1", [key])
      Repo.query!("DELETE FROM operator_setting_revisions WHERE key = $1", [key])
      if setting, do: Repo.insert!(setting)
      if revision, do: Repo.insert!(revision)
      :ets.delete(SettingsCache.table(), key)
      Enum.each(cached, &:ets.insert(SettingsCache.table(), &1))
    end
  end

  test "peers enforce committed inactivity reductions despite a stale timeout cache" do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    Sandbox.mode(Repo, {:shared, self()})
    key = "security.browser_session_idle_minutes"
    source = "browser-idle-peer-#{Ecto.UUID.generate()}"

    original = [
      {key, Repo.get(Setting, key), Repo.get(SettingRevision, key),
       :ets.lookup(SettingsCache.table(), key)}
    ]

    fences = Repo.query!("SELECT minutes, revision FROM browser_session_idle_fences").rows
    [first, second] = start_committed_peers!()
    now = DateTime.utc_now(:second)

    user =
      Repo.insert!(%User{
        email: "#{source}@example.invalid",
        status: "active",
        confirmed_at: now
      })

    try do
      assert {:ok, _} = :erpc.call(first, Settings, :put, [key, 240, nil, source])
      assert :ok = :erpc.call(second, SettingsCache, :refresh, [key])
      assert :erpc.call(second, Settings, :value!, [key]) == 240

      token =
        :erpc.call(first, Accounts, :generate_user_session_token, [
          %{user | authenticated_at: now, authenticated_method: "magic_link"}
        ])

      assert is_binary(token)
      last_activity = DateTime.add(now, -20, :minute)
      session = Repo.get_by!(UserToken, token: token)
      Repo.update!(Ecto.Changeset.change(session, active_at: last_activity))
      assert {:ok, _, _} = :erpc.call(second, Accounts, :browser_session, [token])

      # Both transitions commit without publishing an update to the other node.
      assert {:ok, _} = :erpc.call(first, Settings, :persist, [key, 15, nil, source])
      assert {:ok, _} = :erpc.call(first, Settings, :persist, [key, 120, nil, source])
      assert :erpc.call(second, Settings, :value!, [key]) == 240
      assert {:error, :expired} = :erpc.call(second, Accounts, :record_browser_activity, [token])
      assert {:error, :expired} = :erpc.call(first, Accounts, :browser_session, [token])
      assert Repo.reload!(session).active_at == last_activity
    after
      Repo.delete_all(Ecto.Query.from(a in AccessAudit, where: a.actor_id == ^user.id))
      Repo.delete!(user)
      restore_settings(original, source)
      Repo.query!("DELETE FROM browser_session_idle_fences")

      for fence <- fences do
        Repo.query!(
          "INSERT INTO browser_session_idle_fences(minutes, revision) VALUES ($1, $2)",
          fence
        )
      end

      Sandbox.checkin(Repo)
    end
  end

  test "peers recover missed settings updates and resets, and delayed messages reload current state" do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    Sandbox.mode(Repo, {:shared, self()})
    key = "query.row_cap"

    original =
      {Repo.get(Setting, key), Repo.get(SettingRevision, key),
       :ets.lookup(SettingsCache.table(), key)}

    source = "settings-peer-#{Ecto.UUID.generate()}"
    [first, second] = start_committed_peers!()

    try do
      assert {:ok, _} = :erpc.call(first, Settings, :put, [key, 123, nil, source])

      Ixway.TestSync.await(
        {SettingsCache, second},
        fn ->
          :erpc.call(second, Settings, :value!, [key]) == 123
        end,
        5_000
      )

      assert {:ok, current} = :erpc.call(first, Settings, :persist, [key, 456, nil, source])
      assert :erpc.call(second, Settings, :value!, [key]) == 123
      assert :ok = :erpc.call(second, SettingsCache, :reconcile, [])
      assert :erpc.call(second, Settings, :value!, [key]) == 456

      # The committed delete deliberately loses its notification too.
      :erpc.call(first, Repo, :delete!, [current])
      assert :erpc.call(second, Settings, :value!, [key]) == 456
      :erpc.call(second, Kernel, :send, [SettingsCache, :reconcile])

      Ixway.TestSync.await(
        {SettingsCache, second},
        fn ->
          :erpc.call(second, :ets, :lookup, [SettingsCache.table(), key]) == []
        end,
        5_000
      )

      # A delayed update notification cannot restore the deleted value.
      :erpc.call(second, Kernel, :send, [SettingsCache, {Settings, first, {:updated, key}}])
      :erpc.call(second, :sys, :get_state, [SettingsCache])
      assert :erpc.call(second, :ets, :lookup, [SettingsCache.table(), key]) == []

      assert {:ok, _} = :erpc.call(first, Settings, :put, [key, 789, nil, source])

      Ixway.TestSync.await(
        {SettingsCache, second},
        fn ->
          :erpc.call(second, Settings, :value!, [key]) == 789
        end,
        5_000
      )

      # A delayed reset notification cannot delete the later committed edit.
      :erpc.call(second, Kernel, :send, [SettingsCache, {Settings, first, {:reset, key}}])
      :erpc.call(second, :sys, :get_state, [SettingsCache])
      assert :erpc.call(second, Settings, :value!, [key]) == 789
      Ixway.TestSync.await(SettingsCache, fn -> Settings.value!(key) == 789 end, 5_000)
    after
      {setting, revision, cached} = original

      Repo.query!("DELETE FROM operator_setting_changes WHERE setting_key = $1 AND source = $2", [
        key,
        source
      ])

      Repo.query!("DELETE FROM operator_settings WHERE key = $1", [key])
      Repo.query!("DELETE FROM operator_setting_revisions WHERE key = $1", [key])
      if setting, do: Repo.insert!(setting)
      if revision, do: Repo.insert!(revision)
      :ets.delete(SettingsCache.table(), key)
      Enum.each(cached, &:ets.insert(SettingsCache.table(), &1))
      Sandbox.checkin(Repo)
    end
  end

  defp start_committed_peers! do
    repo = Application.fetch_env!(:ixway, Repo)

    expected_database =
      System.get_env("MIX_TEST_DATABASE_PREFIX", "ixway_test") <>
        System.get_env("MIX_TEST_PARTITION", "")

    assert Mix.env() == :test
    assert repo[:database] == expected_database
    assert repo[:url] == nil
    assert System.get_env("QUERY_DATABASE_URL") in [nil, ""]

    repo =
      repo
      |> Keyword.put(:pool, DBConnection.ConnectionPool)
      |> Keyword.put(:pool_size, 8)
      |> Keyword.put(:parameters, synchronous_commit: "on")

    cluster = start_supervised!({LocalCluster, {2, applications: [:mix, :logger]}})
    {:ok, peers} = LocalCluster.nodes(cluster)

    for peer <- peers do
      :ok = :erpc.call(peer, Application, :put_env, [:ixway, Repo, repo, [persistent: true]])

      :ok =
        :erpc.call(peer, Application, :put_env, [:ixway, :warm_caches, false, [persistent: true]])

      :ok =
        :erpc.call(peer, Application, :put_env, [:swoosh, :api_client, false, [persistent: true]])

      :erpc.call(peer, :logger, :remove_handler, [Phoenix.LiveDashboard.LoggerPubSubBackend])
      {:ok, _} = :erpc.call(peer, Application, :ensure_all_started, [:ixway])
      assert :erpc.call(peer, Repo, :config, [])[:database] == expected_database

      Ixway.TestSync.await(
        {Ixway.Supervisor, peer},
        fn ->
          :erpc.call(peer, Supervisor, :which_children, [Ixway.Supervisor])
          |> Enum.all?(&seed_finished?/1)
        end,
        10_000
      )
    end

    peers
  end

  defp seed_finished?({Ixway.Org.KeySeed, pid, _, _}), do: not is_pid(pid)
  defp seed_finished?(_child), do: true
end
