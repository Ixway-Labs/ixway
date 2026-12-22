defmodule Ixway.RuntimeMetricsClusterTest do
  use ExUnit.Case, async: false
  @moduletag :distributed
  @moduletag timeout: 120_000
  alias Ixway.{RuntimeLifecycle, RuntimeMetrics}

  test "two actual peers keep distinct boot/profile windows and restart with no inherited sample" do
    repo = Application.fetch_env!(:ixway, Ixway.Repo)

    expected =
      System.get_env("MIX_TEST_DATABASE_PREFIX", "ixway_test") <>
        System.get_env("MIX_TEST_PARTITION", "")

    assert repo[:database] == expected and repo[:url] == nil
    repo = repo |> Keyword.put(:pool, DBConnection.ConnectionPool) |> Keyword.put(:pool_size, 4)
    cluster = start_supervised!({LocalCluster, {2, applications: [:mix, :logger]}})
    {:ok, [a, b] = peers} = LocalCluster.nodes(cluster)

    for {peer, profile} <- Enum.zip(peers, ["small", "medium"]) do
      :erpc.call(peer, Application, :put_env, [:ixway, Ixway.Repo, repo, [persistent: true]])

      :erpc.call(peer, Application, :put_env, [
        :ixway,
        Oban,
        Keyword.put(Application.fetch_env!(:ixway, Oban), :queues, false),
        [persistent: true]
      ])

      :erpc.call(peer, Application, :put_env, [:swoosh, :api_client, false, [persistent: true]])
      {:ok, _} = :erpc.call(peer, Application, :ensure_all_started, [:ixway])
      # Trusted test-only probes isolate node/cadence semantics. Real Linux
      # cgroups and resource limits require a separate container qualification.
      script = """
      {:ok,_} = Agent.start(fn -> 0 end,name: :ixway_runtime_metrics_clock)
      options = [enabled: true,profile_id: #{inspect(profile)},cpu_budget_millis: 250,memory_budget_bytes: 1073741824,interval_ms: 3600000,
        wall: fn -> 1790000000000+Agent.get(:ixway_runtime_metrics_clock,& &1) end,
        monotonic: fn -> Agent.get(:ixway_runtime_metrics_clock,& &1) end,
        probe: fn -> {:ok,%{cpu_usec: 1000,memory_bytes: 1000,streams: 0,run_queue: 0,observation_backlog: 0,job_backlog: 0}} end]
      Application.put_env(:ixway,Ixway.RuntimeMetrics,options)
      Supervisor.restart_child(Ixway.Supervisor,Ixway.RuntimeMetrics)
      """

      {{:ok, _}, _} = :erpc.call(peer, Code, :eval_string, [script])

      assert {:error, :runtime_metrics_unavailable} =
               :erpc.call(peer, RuntimeMetrics, :status, [])

      :erpc.call(peer, Code, :eval_string, [
        "Agent.update(:ixway_runtime_metrics_clock,&(&1+30000)); send(Ixway.RuntimeMetrics,:sample)"
      ])
    end

    {:ok, first} = :erpc.call(a, RuntimeMetrics, :status, [])
    {:ok, second} = :erpc.call(b, RuntimeMetrics, :status, [])
    assert first["profile_id"] == "small" and second["profile_id"] == "medium"
    assert first["node_instance"] != second["node_instance"]

    for {peer, frame} <- [{a, first}, {b, second}] do
      assert :erpc.call(peer, RuntimeLifecycle, :status, [])["node_instance"] ==
               frame["node_instance"]
    end

    :ok = :erpc.call(a, Supervisor, :terminate_child, [Ixway.Supervisor, RuntimeMetrics])
    {:ok, _} = :erpc.call(a, Supervisor, :restart_child, [Ixway.Supervisor, RuntimeMetrics])
    assert {:error, :runtime_metrics_unavailable} = :erpc.call(a, RuntimeMetrics, :status, [])
    assert {:ok, ^second} = :erpc.call(b, RuntimeMetrics, :status, [])
  end
end
