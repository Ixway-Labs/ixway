defmodule Ixway.RuntimeLifecycleClusterTest do
  use ExUnit.Case, async: false
  @moduletag :distributed
  @moduletag timeout: 120_000
  alias Ixway.{Drain, RuntimeLifecycle}
  alias Ixway.Gateway.Admission

  test "one exact node drains real empty queues and observations while its peer stays open" do
    repo = Application.fetch_env!(:ixway, Ixway.Repo)

    expected =
      System.get_env("MIX_TEST_DATABASE_PREFIX", "ixway_test") <>
        System.get_env("MIX_TEST_PARTITION", "")

    assert repo[:database] == expected and repo[:url] == nil
    repo = repo |> Keyword.put(:pool, DBConnection.ConnectionPool) |> Keyword.put(:pool_size, 4)
    oban = Application.fetch_env!(:ixway, Oban) |> Keyword.put(:queues, false)
    cluster = start_supervised!({LocalCluster, {2, applications: [:mix, :logger]}})
    {:ok, [first, second]} = LocalCluster.nodes(cluster)

    for peer <- [first, second] do
      :erpc.call(peer, Application, :put_env, [:ixway, Ixway.Repo, repo, [persistent: true]])
      :erpc.call(peer, Application, :put_env, [:ixway, Oban, oban, [persistent: true]])

      :erpc.call(peer, Application, :put_env, [
        :ixway,
        :drain_timeout_ms,
        2000,
        [persistent: true]
      ])

      :erpc.call(peer, Application, :put_env, [:swoosh, :api_client, false, [persistent: true]])
      {:ok, _} = :erpc.call(peer, Application, :ensure_all_started, [:ixway])
    end

    status = :erpc.call(first, RuntimeLifecycle, :status, [])

    command = %{
      "operation_id" => Ecto.UUID.generate(),
      "node_instance" => status["node_instance"],
      "deadline_ms" => System.system_time(:millisecond) + 1500
    }

    assert {:error, :wrong_node_instance} =
             :erpc.call(second, RuntimeLifecycle, :begin, [command])

    assert {:ok, _} = :erpc.call(first, RuntimeLifecycle, :begin, [command])

    assert %{"phase" => phase, "observations_flushed" => true} = result = finished(first)

    fence? = :erpc.call(first, Ixway.ObserveDurabilityFixtures, :fence_available?, [])
    assert phase == if(fence?, do: "complete", else: "unconfirmed")
    assert result["active_requests"] == if(fence?, do: 0)
    assert result["running_jobs"] == if(fence?, do: 0)
    assert result["usage_policy_drained"] == if(fence?, do: true)
    proof = :erpc.call(first, RuntimeLifecycle, :durability_status, [])
    assert proof["complete"] == fence?
    assert proof["durability"]["status"] == if(fence?, do: "confirmed", else: "unconfirmed")

    assert :erpc.call(first, Drain, :admission_closed?, [])
    refute :erpc.call(second, Drain, :admission_closed?, [])
    assert :ok = :erpc.call(second, Admission, :enter, [])
    :erpc.call(second, Admission, :leave, [])
    assert {:ok, _} = :erpc.call(first, RuntimeLifecycle, :begin, [command])
    :ok = :erpc.call(first, Supervisor, :terminate_child, [Ixway.Supervisor, RuntimeLifecycle])
    {:ok, _} = :erpc.call(first, Supervisor, :restart_child, [Ixway.Supervisor, RuntimeLifecycle])
    restarted = :erpc.call(first, RuntimeLifecycle, :status, [])
    assert restarted["node_instance"] == status["node_instance"]
    assert restarted["phase"] == "unconfirmed"
    assert restarted["active_requests"] == nil

    assert {:error, :reconciliation_required} =
             :erpc.call(first, RuntimeLifecycle, :begin, [command])

    refute :erpc.call(second, Drain, :admission_closed?, [])
  end

  defp finished(peer, remaining \\ 100)
  defp finished(peer, 0), do: :erpc.call(peer, RuntimeLifecycle, :status, [])

  defp finished(peer, remaining) do
    case :erpc.call(peer, RuntimeLifecycle, :status, []) do
      %{"phase" => "draining"} ->
        Process.sleep(20)
        finished(peer, remaining - 1)

      status ->
        status
    end
  end
end
