defmodule Ixway.RuntimeMetricsTest do
  use ExUnit.Case, async: false
  alias Ixway.RuntimeMetrics

  test "sampler is disabled by default and does not invent host measurements" do
    assert :ignore = RuntimeMetrics.start_link([])
    assert {:error, :runtime_metrics_unavailable} = RuntimeMetrics.status()
  end

  test "actual cumulative CPU/request counters produce one boot-bound, budget-normalized window" do
    {server, clock, boot} = sampler()
    assert {:error, :runtime_metrics_unavailable} = RuntimeMetrics.status(server)

    RuntimeMetrics.event(
      [:ixway, :gateway, :request, :settled],
      %{},
      %{},
      :sys.get_state(server).counters
    )

    RuntimeMetrics.event(
      [:ixway, :gateway, :request, :settled],
      %{},
      %{},
      :sys.get_state(server).counters
    )

    advance(clock, 30_000, %{cpu_usec: 1_500_000, memory_bytes: 536_870_912, streams: 2})
    send(server, :sample)
    assert {:ok, frame} = RuntimeMetrics.status(server)
    assert frame["node_instance"] == boot
    assert frame["profile_id"] == "250m-1GiB"
    assert frame["window_ms"] == 30_000
    assert frame["cpu_permille"] == 200
    assert frame["memory_permille"] == 500
    assert frame["rps"] == 1
    assert frame["streams"] == 2
    assert frame["job_backlog"] == 1
    assert byte_size(Jason.encode!(frame)) < 1024
    advance(clock, 46_000, %{})
    assert {:error, :runtime_metrics_unavailable} = RuntimeMetrics.status(server)
  end

  test "failed probe, reset CPU and delayed windows never attest idle or inherit a stale window" do
    for failure <- [:missing, :reset, :delayed] do
      {server, clock, _} = sampler()
      advance(clock, 30_000, %{cpu_usec: 1_000_000})
      send(server, :sample)
      assert {:ok, _} = RuntimeMetrics.status(server)

      case failure do
        :missing ->
          Agent.update(clock, &Map.put(&1, :failed, true))
          advance(clock, 30_000, %{})

        :reset ->
          advance(clock, 30_000, %{cpu_usec: 1})

        :delayed ->
          advance(clock, 40_000, %{cpu_usec: 2_000_000})
      end

      send(server, :sample)
      assert {:error, :runtime_metrics_unavailable} = RuntimeMetrics.status(server)
    end
  end

  test "database identity survives replica replacement while partial boot windows remain explicit" do
    {server, clock, boot} = sampler()
    {replacement, replacement_clock, replacement_boot} = sampler()
    database = String.duplicate("b", 64)
    advance(clock, 30_000, %{database_instance: database, job_backlog: 4, cpu_usec: 1_000_000})

    advance(replacement_clock, 30_000, %{
      database_instance: database,
      job_backlog: 0,
      cpu_usec: nil
    })

    send(server, :sample)
    send(replacement, :sample)

    assert {:ok, original} = RuntimeMetrics.scoped_status(server)
    assert {:ok, next} = RuntimeMetrics.scoped_status(replacement)
    assert original["boot"]["node_instance"] == boot
    assert next["boot"]["node_instance"] == replacement_boot
    refute boot == replacement_boot
    assert original["database"]["database_instance"] == database
    assert next["database"]["database_instance"] == database
    assert original["database"]["job_backlog"] == 4
    assert next["database"]["job_backlog"] == 0
    assert next["boot"]["window_ms"] == 30_000
    assert next["boot"]["cpu_permille"] == nil
    assert next["boot"]["sql_queue_ms"] == nil
    assert next["boot"]["rps"] == 0
    assert {:ok, _} = RuntimeMetrics.status(server)
    assert {:error, :runtime_metrics_unavailable} = RuntimeMetrics.status(replacement)
  end

  test "scoped checkout average excludes missing measurements and keeps measured zero" do
    {server, clock, _boot} = sampler()
    counters = :sys.get_state(server).counters
    event = [:ixway, :repo, :query]

    RuntimeMetrics.event(event, %{}, %{}, counters)

    RuntimeMetrics.event(
      event,
      %{queue_time: System.convert_time_unit(10, :millisecond, :native)},
      %{},
      counters
    )

    advance(clock, 30_000, %{cpu_usec: 1_000_000})
    send(server, :sample)

    assert {:ok, %{"sql_queue_ms" => 5}} = RuntimeMetrics.status(server)
    assert {:ok, %{"boot" => %{"sql_queue_ms" => 10}}} = RuntimeMetrics.scoped_status(server)

    RuntimeMetrics.event(event, %{queue_time: 0}, %{}, counters)
    advance(clock, 30_000, %{cpu_usec: 2_000_000})
    send(server, :sample)
    assert {:ok, %{"boot" => %{"sql_queue_ms" => 0}}} = RuntimeMetrics.scoped_status(server)
  end

  defp sampler do
    clock = start_supervised!({Agent, &initial_clock/0}, id: make_ref(), restart: :temporary)
    boot = Ecto.UUID.generate()

    opts = [
      enabled: true,
      name: nil,
      cpu_budget_millis: 250,
      memory_budget_bytes: 1_073_741_824,
      profile_id: "250m-1GiB",
      interval_ms: 3_600_000,
      boot: fn -> boot end,
      wall: fn -> Agent.get(clock, & &1.at) end,
      monotonic: fn -> Agent.get(clock, & &1.tick) end,
      probe: fn ->
        Agent.get(clock, fn state ->
          if state.failed, do: {:error, :unavailable}, else: {:ok, state.metrics}
        end)
      end
    ]

    server = start_supervised!({RuntimeMetrics, opts}, id: make_ref(), restart: :temporary)

    # Tests feed the counters directly. Detach the global handler after the
    # initial sample so it cannot outlive the supervised sampler.
    :ok = :telemetry.detach(:sys.get_state(server).handler)

    {server, clock, boot}
  end

  defp initial_clock do
    %{
      at: 1_790_000_000_000,
      tick: 0,
      failed: false,
      metrics: %{
        cpu_usec: 0,
        memory_bytes: 0,
        streams: 0,
        run_queue: 0,
        observation_backlog: 0,
        job_backlog: 1
      }
    }
  end

  defp advance(clock, ms, metrics),
    do:
      Agent.update(clock, fn s ->
        %{s | at: s.at + ms, tick: s.tick + ms, metrics: Map.merge(s.metrics, metrics)}
      end)
end
