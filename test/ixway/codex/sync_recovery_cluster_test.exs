defmodule Ixway.Codex.SyncRecoveryClusterTest do
  use ExUnit.Case, async: false
  @moduletag :distributed
  @moduletag timeout: 120_000
  import Ecto.Query
  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.Codex.{Account, Accounts, Event}
  alias Ixway.Repo

  test "offboarding publishes a peer pause and fences an already running quota reply" do
    {user, account} =
      Sandbox.unboxed_run(Repo, fn ->
        user = Ixway.AccountsFixtures.user_fixture(%{role: "member"})

        attrs =
          Ixway.CodexAccountFixture.attrs(
            Ecto.UUID.generate(),
            Ecto.UUID.generate(),
            System.system_time(:second) + 3600
          )

        {:ok, account} = Accounts.import(Map.put(attrs, "contributor_user_id", user.id))
        {user, account}
      end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(from e in Event, where: e.account_id == ^account.id)
        Repo.delete_all(from a in Account, where: a.id == ^account.id)
        Repo.delete_all(from t in Ixway.Accounts.UserToken, where: t.user_id == ^user.id)
        Repo.delete!(Repo.get!(Ixway.Accounts.User, user.id))
      end)
    end)

    Ixway.DataCase.allow_committed_key_refreshes!()
    [peer] = start_committed_peers!(1)
    # This test needs the account projector subscribed and refreshing on the peer.
    :ok =
      :erpc.call(peer, Supervisor, :terminate_child, [Ixway.Supervisor, Ixway.Codex.Projector])

    :erpc.call(peer, Application, :put_env, [:ixway, :warm_caches, true])

    {:ok, _} =
      :erpc.call(peer, Supervisor, :restart_child, [Ixway.Supervisor, Ixway.Codex.Projector])

    :erpc.call(peer, Application, :put_env, [:ixway, :warm_caches, false])
    :ok = :erpc.call(peer, Accounts, :warm, [])
    :erpc.call(peer, :persistent_term, :put, [{Ixway.CodexSyncBarrier, :owner}, self()])

    task =
      Task.async(fn ->
        :erpc.call(peer, Accounts, :sync, [account.id, Ixway.CodexSyncBarrier])
      end)

    worker = await_quota_worker(task)

    Sandbox.unboxed_run(Repo, fn ->
      assert {:ok, _} =
               Ixway.Access.update_user(
                 Ixway.Access.deployment_operator(),
                 user.id,
                 %{status: "suspended"},
                 user.access_version
               )
    end)

    # The local context publishes only after its transaction. A remote cache is
    # repaired through the normal account notification, not a request-time read.
    await_peer_pause(peer, account.id)
    snapshot = :erpc.call(peer, Ixway.Gateway.CodexAccounts, :get, [account.id])
    assert snapshot.state == "paused"
    assert snapshot.revision == account.revision + 1
    send(worker, :continue)
    assert {:error, :superseded} = Task.await(task)

    assert {:error, :inactive} =
             :erpc.call(peer, Accounts, :sync, [account.id, Ixway.CodexAccountFixture])
  end

  test "a peer reclaims a quota-only claim and fences the stopped worker's reply" do
    attrs =
      Ixway.CodexAccountFixture.attrs(
        Ecto.UUID.generate(),
        Ecto.UUID.generate(),
        System.system_time(:second) + 3600
      )

    {:ok, account} = Sandbox.unboxed_run(Repo, fn -> Accounts.import(attrs) end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(from e in Event, where: e.account_id == ^account.id)
        Repo.delete_all(from a in Account, where: a.id == ^account.id)
      end)
    end)

    [first, second] = start_committed_peers!(2)

    :erpc.call(first, :persistent_term, :put, [{Ixway.CodexSyncBarrier, :owner}, self()])

    task =
      Task.async(fn ->
        :erpc.call(first, Accounts, :sync, [account.id, Ixway.CodexSyncBarrier])
      end)

    worker = await_quota_worker(task)

    assert {:error, :busy} =
             :erpc.call(second, Accounts, :sync, [account.id, Ixway.CodexAccountFixture])

    Sandbox.unboxed_run(Repo, fn ->
      current = Repo.get!(Account, account.id)
      assert current.claim_stage == "checking"

      current
      |> Ecto.Changeset.change(claim_until: System.system_time(:second) - 1)
      |> Repo.update!()
    end)

    assert {:ok, %{state: "active"}} =
             :erpc.call(second, Accounts, :sync, [account.id, Ixway.CodexAccountFixture])

    send(worker, :continue)
    assert {:error, :superseded} = Task.await(task)

    Sandbox.unboxed_run(Repo, fn ->
      current = Repo.get!(Account, account.id)
      assert current.state == "active"
      assert current.revision == account.revision + 1
      assert current.claim == nil
      assert current.last_sync_error == %{}
    end)
  end

  defp start_committed_peers!(count) do
    repo = Application.fetch_env!(:ixway, Repo)

    expected =
      System.get_env("MIX_TEST_DATABASE_PREFIX", "ixway_test") <>
        System.get_env("MIX_TEST_PARTITION", "")

    assert repo[:database] == expected and is_nil(repo[:url])
    assert System.get_env("QUERY_DATABASE_URL") in [nil, ""]
    # Auto sandbox ownership pins connections to long-lived peer processes.
    # The projector and quota worker exercise independent committed transactions.
    repo = Keyword.put(repo, :pool, DBConnection.ConnectionPool)
    cluster = start_supervised!({LocalCluster, {count, applications: [:mix, :logger]}})
    {:ok, peers} = LocalCluster.nodes(cluster)

    for peer <- peers do
      :erpc.call(peer, Application, :put_env, [:ixway, Repo, repo, [persistent: true]])
      :erpc.call(peer, Application, :put_env, [:swoosh, :api_client, false, [persistent: true]])
      :erpc.call(peer, :logger, :remove_handler, [Phoenix.LiveDashboard.LoggerPubSubBackend])
      {:ok, _} = :erpc.call(peer, Application, :ensure_all_started, [:ixway])
      assert :erpc.call(peer, Repo, :config, [])[:pool] == DBConnection.ConnectionPool
    end

    peers
  end

  # This handshake includes a remote node's first SQL/credential work. It is
  # not an assertion that a cold peer completes that work in one second. Keep
  # the wait bounded below the 60-second claim, and fail immediately if sync
  # returns without reaching the barrier instead of hiding that result.
  defp await_quota_worker(%Task{ref: ref}) do
    receive do
      {:quota_worker_waiting, worker} -> worker
      {^ref, result} -> flunk("quota sync returned before its barrier: #{inspect(result)}")
    after
      10_000 -> flunk("remote quota worker did not reach its barrier within 10 seconds")
    end
  end

  defp await_peer_pause(peer, id, remaining \\ 100)

  defp await_peer_pause(_peer, _id, 0),
    do: flunk("peer did not observe committed contribution pause")

  defp await_peer_pause(peer, id, remaining) do
    case :erpc.call(peer, Ixway.Gateway.CodexAccounts, :get, [id]) do
      %{state: "paused"} ->
        :ok

      _ ->
        Process.sleep(20)
        await_peer_pause(peer, id, remaining - 1)
    end
  end
end
