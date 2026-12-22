defmodule Ixway.Gateway.CredentialAuthorityClusterTest do
  # These exercise committed writes across nodes. A DataCase shared sandbox
  # would let the manager's PubSub refresh retain the authority transaction
  # lock while a peer RPC waited for that same lock.
  use ExUnit.Case, async: false
  @moduletag :distributed
  @moduletag timeout: 120_000
  alias Ixway.Gateway.{KeyCache, Keys}

  test "committed revocation reaches peers, invalidates role authority and fences stale snapshots" do
    [first, second] = start_committed_peers!()

    name = "cluster-authority-#{System.unique_integer([:positive])}"
    {:ok, key, token} = :erpc.call(first, Keys, :create_key_system, [%{name: name, role: "ask"}])

    try do
      assert persisted_status(second, key.id) == "active"
      :ok = :erpc.call(second, Keys, :refresh_key, [key.id])
      assert {:ok, _} = :erpc.call(second, Keys, :authenticate, [token])
      assert {:ok, _} = :erpc.call(second, Keys, :key_for_role, ["ask"])

      # The manager also subscribes. Its refresh must read committed authority
      # without a manual warm or holding the lock needed by the revoking peer.
      Ixway.TestSync.await(KeyCache, fn -> match?({:ok, _}, Keys.authenticate(token)) end, 5_000)
      ticket = :erpc.call(second, KeyCache, :snapshot_ticket, [])
      {rows, started} = :erpc.call(second, Keys, :load_projection, [])
      {:ok, _} = :erpc.call(first, Keys, :revoke_key_system, [name])
      assert persisted_status(second, key.id) == "revoked"

      Ixway.TestSync.await(
        {KeyCache, second},
        fn ->
          :erpc.call(second, Keys, :authenticate, [token]) == :error and
            :erpc.call(second, Keys, :key_for_role, ["ask"]) == :error
        end,
        5_000
      )

      Ixway.TestSync.await(KeyCache, fn -> Keys.authenticate(token) == :error end, 5_000)
      :ok = :erpc.call(second, KeyCache, :install_snapshot, [ticket, rows, started])
      assert :error = :erpc.call(second, Keys, :authenticate, [token])
      assert :error = :erpc.call(second, Keys, :key_for_role, ["ask"])
    after
      :erpc.call(first, Ixway.Repo, :query!, [
        "DELETE FROM virtual_keys WHERE id = $1",
        [Ecto.UUID.dump!(key.id)]
      ])
    end
  end

  test "each node enforces its own query-start lease without receiving a renewal from a peer" do
    [first, second] = start_committed_peers!()

    name = "cluster-lease-#{System.unique_integer([:positive])}"
    {:ok, key, token} = :erpc.call(first, Keys, :create_key_system, [%{name: name}])

    try do
      assert persisted_status(second, key.id) == "active"
      :ok = :erpc.call(second, Keys, :refresh_key, [key.id])
      second_now = :erpc.call(second, System, :monotonic_time, [:millisecond])
      :ok = :erpc.call(second, KeyCache, :put_projection, [key, true, second_now - 60_001])
      assert {:error, :authority_unavailable} = :erpc.call(second, Keys, :authenticate, [token])
      assert {:ok, _} = :erpc.call(first, Keys, :authenticate, [token])

      # Model the missed PubSub event together with database loss. Repeated
      # peer notifications can invalidate authority, but cannot renew a lease
      # without this node completing its own authoritative read.
      :ok = :erpc.call(second, Supervisor, :terminate_child, [Ixway.Supervisor, Ixway.Repo])
      :ok = :erpc.call(second, KeyCache, :reconcile, [])

      Ixway.TestSync.await(
        {KeyCache, second},
        fn ->
          state = :erpc.call(second, :sys, :get_state, [KeyCache])
          is_nil(state.sweep_ref)
        end,
        5_000
      )

      assert {:error, :authority_unavailable} = :erpc.call(second, Keys, :authenticate, [token])
      assert {:ok, _} = :erpc.call(first, Keys, :authenticate, [token])

      # A stalled/failed refresh cannot turn that expired local lease into
      # permission. The table's authority is measured from query start.
      ticket = :erpc.call(second, KeyCache, :snapshot_ticket, [])

      assert {:error, :authority_unavailable} =
               :erpc.call(second, KeyCache, :install_snapshot, [
                 ticket,
                 [{key, true}],
                 second_now - 60_001
               ])

      assert {:error, :authority_unavailable} = :erpc.call(second, Keys, :authenticate, [token])
    after
      :erpc.call(second, Supervisor, :restart_child, [Ixway.Supervisor, Ixway.Repo])

      :erpc.call(first, Ixway.Repo, :query!, [
        "DELETE FROM virtual_keys WHERE id = $1",
        [Ecto.UUID.dump!(key.id)]
      ])
    end
  end

  test "a peer's complete snapshot fences an older targeted read even without a change notification" do
    [first, second] = start_committed_peers!()
    name = "cluster-mixed-refresh-#{System.unique_integer([:positive])}"
    {:ok, key, token} = :erpc.call(first, Keys, :create_key_system, [%{name: name, role: "ask"}])

    try do
      # The creation notification triggers its own snapshot on the second peer.
      # Finish that refresh before staging our deliberately out-of-order reads.
      Ixway.TestSync.await(
        {KeyCache, second},
        fn -> match?({:ok, _}, :erpc.call(second, Keys, :authenticate, [token])) end,
        5_000
      )

      :ok = :erpc.call(second, KeyCache, :await_idle, [])
      old_ticket = :erpc.call(second, KeyCache, :snapshot_ticket, [])
      {[{old_key, true}], old_started} = :erpc.call(second, Keys, :load_projection, [[key.id]])

      # SQL models an authoritative change whose notification was lost. This
      # committed write is visible to the peer's next database reconciliation.
      :erpc.call(first, Ixway.Repo, :query!, [
        "UPDATE virtual_keys SET status = 'revoked' WHERE id = $1",
        [Ecto.UUID.dump!(key.id)]
      ])

      new_ticket = :erpc.call(second, KeyCache, :snapshot_ticket, [])
      {rows, new_started} = :erpc.call(second, Keys, :load_projection, [])
      :ok = :erpc.call(second, KeyCache, :install_snapshot, [new_ticket, rows, new_started])
      assert :error = :erpc.call(second, Keys, :authenticate, [token])

      assert {:error, :stale_projection} =
               :erpc.call(second, KeyCache, :put_projection, [
                 old_ticket,
                 old_key,
                 true,
                 old_started
               ])

      assert :error = :erpc.call(second, Keys, :authenticate, [token])
      assert :error = :erpc.call(second, Keys, :key_for_role, ["ask"])
    after
      :erpc.call(first, Ixway.Repo, :query!, [
        "DELETE FROM virtual_keys WHERE id = $1",
        [Ecto.UUID.dump!(key.id)]
      ])
    end
  end

  defp start_committed_peers! do
    repo = Application.fetch_env!(:ixway, Ixway.Repo)

    expected_database =
      System.get_env("MIX_TEST_DATABASE_PREFIX", "ixway_test") <>
        System.get_env("MIX_TEST_PARTITION", "")

    assert Mix.env() == :test
    assert repo[:database] == expected_database
    assert repo[:url] == nil
    assert System.get_env("QUERY_DATABASE_URL") in [nil, ""]
    Ixway.DataCase.allow_committed_key_refreshes!()

    repo =
      repo
      |> Keyword.put(:pool, DBConnection.ConnectionPool)
      |> Keyword.put(:pool_size, 8)
      |> Keyword.put(:parameters, synchronous_commit: "on")

    cluster = start_supervised!({LocalCluster, {2, applications: [:mix, :logger]}})
    {:ok, peers} = LocalCluster.nodes(cluster)

    for peer <- peers do
      # Persistent overrides survive loading the application's .app defaults;
      # apply the test connection before Repo can start on either peer.
      :ok =
        :erpc.call(peer, Application, :put_env, [:ixway, Ixway.Repo, repo, [persistent: true]])

      :ok =
        :erpc.call(peer, Application, :put_env, [:swoosh, :api_client, false, [persistent: true]])

      :erpc.call(peer, :logger, :remove_handler, [Phoenix.LiveDashboard.LoggerPubSubBackend])
      {:ok, _} = :erpc.call(peer, Application, :ensure_all_started, [:ixway])
      assert :erpc.call(peer, Ixway.Repo, :config, [])[:pool] == DBConnection.ConnectionPool
      assert :erpc.call(peer, Ixway.Repo, :config, [])[:database] == expected_database
      await_startup_seed(peer)
    end

    peers
  end

  defp await_startup_seed(peer) do
    # Finish the boot-time directory seed before creating our key, so no
    # asynchronous seed can leave a reporting principal behind its cleanup.
    Ixway.TestSync.await(
      {Ixway.Supervisor, peer},
      fn ->
        peer
        |> :erpc.call(Supervisor, :which_children, [Ixway.Supervisor])
        |> Enum.all?(&seed_finished?/1)
      end,
      10_000
    )
  end

  defp seed_finished?({Ixway.Org.KeySeed, pid, _type, _modules}), do: not is_pid(pid)
  defp seed_finished?(_child), do: true

  defp persisted_status(peer, id) do
    %{rows: [[status]]} =
      :erpc.call(peer, Ixway.Repo, :query!, [
        "SELECT status FROM virtual_keys WHERE id = $1",
        [Ecto.UUID.dump!(id)]
      ])

    status
  end
end
