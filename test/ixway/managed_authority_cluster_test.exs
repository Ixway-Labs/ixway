defmodule Ixway.ManagedAuthorityClusterTest do
  use ExUnit.Case, async: false
  @moduletag :distributed
  @moduletag timeout: 120_000
  alias Ixway.ManagedAuthority

  test "a peer cannot reuse another boot's challenge or renew its expired authority" do
    repo = Application.fetch_env!(:ixway, Ixway.Repo)

    expected =
      System.get_env("MIX_TEST_DATABASE_PREFIX", "ixway_test") <>
        System.get_env("MIX_TEST_PARTITION", "")

    assert repo[:database] == expected and repo[:url] == nil
    repo = repo |> Keyword.put(:pool, DBConnection.ConnectionPool) |> Keyword.put(:pool_size, 4)
    cluster = start_supervised!({LocalCluster, {2, applications: [:mix, :logger]}})
    {:ok, [first, second]} = LocalCluster.nodes(cluster)
    id = Ecto.UUID.generate()

    for peer <- [first, second] do
      :erpc.call(peer, Application, :put_env, [:ixway, Ixway.Repo, repo, [persistent: true]])
      :erpc.call(peer, Application, :put_env, [:swoosh, :api_client, false, [persistent: true]])
      :erpc.call(peer, :logger, :remove_handler, [Phoenix.LiveDashboard.LoggerPubSubBackend])
      {:ok, _} = :erpc.call(peer, Application, :ensure_all_started, [:ixway])
      # This test isolates the volatile primitive. Signed/persisted source
      # authorization is tested separately through the HTTP contract.
      :erpc.call(peer, Application, :put_env, [
        :ixway,
        Ixway.Installation,
        [mode: :managed, expected_id: id]
      ])

      refute :erpc.call(peer, ManagedAuthority, :installation?, [])
    end

    {:ok, challenge} = :erpc.call(first, ManagedAuthority, :challenge, [])
    snapshot = snapshot(id, challenge, 45_000)
    op = Ecto.UUID.generate()

    assert {:error, :fresh_challenge_required} =
             :erpc.call(second, ManagedAuthority, :prepare, [op, challenge["challenge"], snapshot])

    assert :ok =
             :erpc.call(first, ManagedAuthority, :prepare, [op, challenge["challenge"], snapshot])

    assert :ok = :erpc.call(first, ManagedAuthority, :activate, [op])
    {:ok, challenge_b} = :erpc.call(second, ManagedAuthority, :challenge, [])
    op_b = Ecto.UUID.generate()

    assert :ok =
             :erpc.call(second, ManagedAuthority, :prepare, [
               op_b,
               challenge_b["challenge"],
               snapshot(id, challenge_b, 6_300)
             ])

    assert :ok = :erpc.call(second, ManagedAuthority, :activate, [op_b])
    Process.sleep(1_350)
    refute :erpc.call(second, ManagedAuthority, :installation?, [])
    assert :erpc.call(first, ManagedAuthority, :installation?, [])
    :ok = :erpc.call(second, Supervisor, :terminate_child, [Ixway.Supervisor, ManagedAuthority])

    {:ok, _} =
      :erpc.call(second, Supervisor, :restart_child, [Ixway.Supervisor, ManagedAuthority])

    refute :erpc.call(second, ManagedAuthority, :installation?, [])

    assert {:error, :fresh_challenge_required} =
             :erpc.call(second, ManagedAuthority, :prepare, [
               op_b,
               challenge_b["challenge"],
               snapshot(id, challenge_b, 45_000)
             ])

    assert :erpc.call(first, ManagedAuthority, :installation?, [])

    [{:snapshot, before_denial}] = :erpc.call(first, :ets, :lookup, [ManagedAuthority, :snapshot])
    {:ok, denial_challenge} = :erpc.call(second, ManagedAuthority, :challenge, [])
    denial_op = Ecto.UUID.generate()

    denial =
      snapshot(id, denial_challenge, 45_000)
      |> Map.merge(%{revision: 2, security_eligible: false})

    assert :ok =
             :erpc.call(second, ManagedAuthority, :prepare, [
               denial_op,
               denial_challenge["challenge"],
               denial
             ])

    assert :ok = :erpc.call(second, ManagedAuthority, :activate, [denial_op])

    Ixway.TestSync.await(
      {ManagedAuthority, first},
      fn -> not :erpc.call(first, ManagedAuthority, :installation?, []) end,
      5_000
    )

    [{:snapshot, after_denial}] = :erpc.call(first, :ets, :lookup, [ManagedAuthority, :snapshot])
    assert after_denial.deadline == before_denial.deadline
    assert after_denial.expires_at == before_denial.expires_at
    {:ok, older_challenge} = :erpc.call(first, ManagedAuthority, :challenge, [])
    older_op = Ecto.UUID.generate()

    assert :ok =
             :erpc.call(first, ManagedAuthority, :prepare, [
               older_op,
               older_challenge["challenge"],
               snapshot(id, older_challenge, 45_000)
             ])

    assert {:error, :fresh_challenge_required} =
             :erpc.call(first, ManagedAuthority, :activate, [older_op])
  end

  defp snapshot(id, challenge, remaining),
    do: %{
      installation_id: id,
      node_instance: challenge["node_instance"],
      revision: 1,
      expires_at_ms: System.system_time(:millisecond) + remaining,
      security_eligible: true,
      inference_allowed: true,
      members: %{}
    }
end
