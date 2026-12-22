defmodule Ixway.RuntimeLifecycleTest do
  use ExUnit.Case, async: false
  alias Ixway.{Drain, RuntimeLifecycle}
  alias Ixway.Gateway.Admission
  alias Ixway.Operator.ConfiguredOban

  setup do
    Drain.reset()
    on_exit(&Drain.reset/0)
    :ok
  end

  test "pre-stop closes admission and waits for both requests and jobs before policy and flush" do
    parent = self()
    count = :atomics.new(2, [])
    :atomics.put(count, 1, 1)
    :atomics.put(count, 2, 1)

    server =
      server(
        in_flight: fn -> :atomics.get(count, 1) end,
        jobs: fn -> %{paused: true, running: :atomics.get(count, 2)} end,
        usage_policy: fn _ ->
          send(parent, :policy_drained)
          :ok
        end,
        flush: fn _ ->
          send(parent, :flushed)
          :ok
        end
      )

    command = command(server)

    assert {:ok, %{"phase" => "draining", "admission_closed" => true}} =
             RuntimeLifecycle.begin(command, server)

    assert Drain.draining?()
    assert {:shed, :gateway_draining} = Admission.enter()
    refute_receive :policy_drained, 20
    :atomics.put(count, 1, 0)
    refute_receive :policy_drained, 20
    :atomics.put(count, 2, 0)
    assert_receive :policy_drained
    assert_receive :flushed
    assert %{"phase" => "complete", "complete" => true} = finished(server)
    assert {:ok, %{"complete" => true}} = RuntimeLifecycle.begin(command, server)
    refute_receive :flushed, 20
  end

  test "a processing flush and a durability loss remain distinct from completion" do
    server = server(durability: fn _ -> {:error, %{"status" => "loss"}} end)
    assert {:ok, _} = RuntimeLifecycle.begin(command(server), server)

    assert %{
             "phase" => "unconfirmed",
             "observations_flushed" => true,
             "complete" => false,
             "active_requests" => nil,
             "running_jobs" => nil,
             "usage_policy_drained" => nil
           } =
             finished(server)

    assert %{"processing_complete" => true, "durability" => %{"status" => "loss"}} =
             RuntimeLifecycle.durability_status(server)
  end

  test "another boot, changed payload or second command never resets identity or deadline" do
    server = server(in_flight: fn -> 1 end)
    command = command(server)

    assert {:error, :wrong_node_instance} =
             RuntimeLifecycle.begin(%{command | "node_instance" => Ecto.UUID.generate()}, server)

    refute Drain.admission_closed?()
    assert {:ok, first} = RuntimeLifecycle.begin(command, server)
    assert {:ok, ^first} = RuntimeLifecycle.begin(command, server)

    assert {:error, :idempotency_conflict} =
             RuntimeLifecycle.begin(
               %{command | "deadline_ms" => command["deadline_ms"] + 1},
               server
             )

    assert {:error, :idempotency_conflict} =
             RuntimeLifecycle.begin(%{command | "operation_id" => Ecto.UUID.generate()}, server)

    assert %{"phase" => "unconfirmed", "complete" => false} = finished(server)
    assert RuntimeLifecycle.status(server)["deadline_ms"] == command["deadline_ms"]
    assert {:ok, %{"phase" => "unconfirmed"}} = RuntimeLifecycle.begin(command, server)
  end

  test "a long request is asked to end in-band before the fixed deadline and flush follows settlement" do
    parent = self()
    count = :atomics.new(1, [])
    :atomics.put(count, 1, 1)

    server =
      server(
        max_budget_ms: 2_000,
        in_flight: fn -> :atomics.get(count, 1) end,
        cut: fn ->
          send(parent, :cut)
          :atomics.put(count, 1, 0)
          :ok
        end,
        flush: fn _ ->
          send(parent, :flushed)
          :ok
        end
      )

    # This tests cutoff/settlement/flush ordering, not a 40-ms scheduler SLO.
    # Start with a longer immutable fixture deadline; never extend an accepted one.
    command = Map.put(command(server), "deadline_ms", System.system_time(:millisecond) + 1_000)
    assert {:ok, _} = RuntimeLifecycle.begin(command, server)
    assert_receive :cut, 1_500
    assert_receive :flushed
    assert %{"complete" => true, "deadline_ms" => deadline} = finished(server)
    assert deadline == command["deadline_ms"]
  end

  test "timeouts, flush failure, missing queues and custody failure never mean completion" do
    for options <- [
          [flush: fn _ -> :timeout end],
          [
            flush: fn _ ->
              Process.sleep(1000)
              :ok
            end
          ],
          [jobs: fn -> %{paused: false, running: 0} end],
          [usage_policy: fn _ -> {:error, :unknown} end],
          [pause_jobs: fn -> :unconfirmed end]
        ] do
      Drain.reset()
      server = server(options)
      assert {:ok, _} = RuntimeLifecycle.begin(command(server), server)
      assert %{"phase" => "unconfirmed", "complete" => false} = finished(server)
      assert Drain.admission_closed?()
      GenServer.stop(server)
    end
  end

  test "expired and unbounded deadlines refuse before closing admission" do
    server = server()
    command = command(server)

    assert {:error, :deadline_expired} =
             RuntimeLifecycle.begin(%{command | "deadline_ms" => 0}, server)

    assert {:error, :invalid_input} =
             RuntimeLifecycle.begin(
               %{command | "deadline_ms" => System.system_time(:millisecond) + 1000},
               server
             )

    assert {:error, :invalid_input} =
             RuntimeLifecycle.begin(Map.put(command, "resume", true), server)

    refute Drain.admission_closed?()
  end

  test "a lifecycle child restart cannot reopen an already closed boot" do
    Drain.close_admission()
    server = server()

    assert %{"phase" => "unconfirmed", "admission_closed" => true} =
             RuntimeLifecycle.status(server)

    assert {:error, :reconciliation_required} = RuntimeLifecycle.begin(command(server), server)
    # The shutdown drain's own restart cannot weaken the stronger fence either.
    drain = start_supervised!({Drain, name: nil, timeout_ms: 0})
    assert Drain.admission_closed?()
    assert [default: opts] = ConfiguredOban.queues(default: 1)
    assert opts[:paused]
    assert ConfiguredOban.queues(false) == false
    GenServer.stop(drain)
    assert Drain.admission_closed?()
  end

  defp server(options \\ []) do
    tasks = start_supervised!({Task.Supervisor, []}, id: make_ref())

    defaults = [
      name: nil,
      tasks: tasks,
      max_budget_ms: 500,
      poll_ms: 5,
      pause_jobs: fn -> :ok end,
      jobs: fn -> %{paused: true, running: 0} end,
      in_flight: fn -> 0 end,
      usage_policy: fn _ -> :ok end,
      flush: fn _ -> :ok end,
      durability: fn _ -> {:ok, %{"status" => "confirmed"}} end
    ]

    start_supervised!({RuntimeLifecycle, Keyword.merge(defaults, options)}, id: make_ref())
  end

  defp command(server),
    do: %{
      "operation_id" => Ecto.UUID.generate(),
      "node_instance" => RuntimeLifecycle.status(server)["node_instance"],
      "deadline_ms" => System.system_time(:millisecond) + 200
    }

  defp finished(server, remaining \\ 100)
  defp finished(server, 0), do: RuntimeLifecycle.status(server)

  defp finished(server, remaining) do
    case RuntimeLifecycle.status(server) do
      %{"phase" => "draining"} ->
        Process.sleep(5)
        finished(server, remaining - 1)

      status ->
        status
    end
  end
end
