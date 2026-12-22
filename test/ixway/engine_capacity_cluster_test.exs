defmodule Ixway.EngineCapacityClusterTest do
  use ExUnit.Case, async: false
  @moduletag :distributed
  @moduletag timeout: 120_000

  alias Ixway.Gateway.{Backend, EngineCapacity, Registry}

  test "only the connected owner publishes and replicas reject late sources after ownership changes" do
    # The manager is the replica. Two nodes exercise the real PubSub wire and
    # owner loss without creating an overlapping three-node partition: OTP's
    # global mesh protection can otherwise disconnect the observer itself.
    cluster = start_supervised!({LocalCluster, {1, applications: [:mix, :logger]}})
    {:ok, [first]} = LocalCluster.nodes(cluster)
    second = node()
    boot!(first)
    peers = [first, second]

    id =
      Enum.find_value(1..100, fn index ->
        candidate = "engine-cluster-#{index}"
        if EngineCapacity.owner(candidate, peers) == first, do: candidate
      end)

    backend = %Backend{
      id: id,
      engine: :vllm,
      dialect: :openai_chat,
      base_url: "http://127.0.0.1:9",
      models: ["m"],
      deployment_revision: "r1",
      telemetry: %{"enabled" => true, "stale_ms" => 20_000}
    }

    original = Registry.snapshot()
    on_exit(fn -> Registry.restore(original) end)

    # Suspend passive workers; this test exercises replication and membership,
    # not an unavailable socket's timing. Cache reads never make an RPC.
    :ok = :sys.suspend(Ixway.Fleet.EnginePoller)
    on_exit(fn -> :sys.resume(Ixway.Fleet.EnginePoller) end)

    :ok = :erpc.call(first, :sys, :suspend, [Ixway.Fleet.EnginePoller])
    :ok = :erpc.call(first, Registry, :put_backend, [backend])

    Registry.put_backend(backend)

    envelope =
      :erpc.call(first, EngineCapacity, :envelope, [
        backend,
        {:ok, %{running_requests: 7, kv_usage: 0.9}},
        {1, 1},
        1
      ])

    :ok = :erpc.call(first, EngineCapacity, :ingest_batch, [[envelope]])
    :ok = :erpc.call(first, EngineCapacity, :broadcast, [[envelope]])

    assert eventually(fn ->
             match?(
               {:ok, %{running_requests: 7}},
               :erpc.call(second, EngineCapacity, :lookup, [backend])
             )
           end)

    # A restarted owner begins a new generation at sequence one. A delayed
    # response from its previous process cannot overwrite that generation.
    restarted =
      :erpc.call(first, EngineCapacity, :envelope, [
        backend,
        {:ok, %{running_requests: 8}},
        {3, 1},
        1
      ])

    :ok = :erpc.call(first, EngineCapacity, :ingest_batch, [[restarted]])
    :ok = :erpc.call(first, EngineCapacity, :broadcast, [[restarted]])
    late = %{envelope | snapshot: %{envelope.snapshot | sequence: 1_000}}
    :ok = :erpc.call(first, EngineCapacity, :broadcast, [[late]])

    assert eventually(fn ->
             match?(
               {:ok, %{running_requests: 8}},
               :erpc.call(second, EngineCapacity, :lookup, [backend])
             )
           end)

    wrong =
      :erpc.call(second, EngineCapacity, :envelope, [
        backend,
        {:ok, %{running_requests: 0}},
        {2, 1},
        2
      ])

    :ok = :erpc.call(second, EngineCapacity, :broadcast, [[wrong]])

    assert eventually(fn ->
             match?(
               {:ok, %{running_requests: 8}},
               :erpc.call(first, EngineCapacity, :lookup, [backend])
             )
           end)

    # Changing the endpoint identity invalidates the old observation everywhere,
    # even if the old owner republishes a newer sequence afterwards.
    revised = %{backend | deployment_revision: "r2"}
    :ok = :erpc.call(second, Registry, :put_backend, [revised])

    :ok =
      :erpc.call(first, EngineCapacity, :broadcast, [
        [%{envelope | snapshot: %{envelope.snapshot | sequence: 100}}]
      ])

    assert {:unknown, reason} = :erpc.call(second, EngineCapacity, :lookup, [revised])
    assert reason in [:revision_mismatch, :missing]

    # Restore the original deployment before disconnecting its owner. No
    # control RPC crosses the severed edge; reads stay on the surviving replica.
    :ok = :erpc.call(second, Registry, :put_backend, [backend])
    :ok = :erpc.call(second, EngineCapacity, :ingest_batch, [[restarted]])
    assert Node.disconnect(first)
    assert Node.list() == []
    assert EngineCapacity.owner(id) == second

    assert {:unknown, :revision_mismatch} =
             :erpc.call(second, EngineCapacity, :lookup, [backend])

    :ok = EngineCapacity.ingest_batch([late])

    assert {:unknown, :revision_mismatch} =
             :erpc.call(second, EngineCapacity, :lookup, [backend])

    # The new owner can publish, and an old source cannot replace it even with
    # a newer generation/sequence. Ingest synchronously so a read cannot beat
    # the delayed envelope in a PubSub mailbox and pass by accident.
    takeover = EngineCapacity.envelope(backend, {:ok, %{running_requests: 9}}, {4, 1}, 1)
    :ok = EngineCapacity.ingest_batch([takeover])
    assert {:ok, %{running_requests: 9, source: ^second}} = EngineCapacity.lookup(backend)

    late_source = %{late | snapshot: %{late.snapshot | generation: {5, 1}}}
    :ok = EngineCapacity.ingest_batch([late_source])
    assert {:ok, %{running_requests: 9, source: ^second}} = EngineCapacity.lookup(backend)
  end

  defp boot!(peer) do
    _ = :erpc.call(peer, Application, :load, [:swoosh])
    :ok = :erpc.call(peer, Application, :put_env, [:swoosh, :api_client, false])
    :erpc.call(peer, :logger, :remove_handler, [Phoenix.LiveDashboard.LoggerPubSubBackend])
    {:ok, _apps} = :erpc.call(peer, Application, :ensure_all_started, [:ixway])
  end

  defp eventually(check, attempts \\ 100)
  defp eventually(check, 0), do: check.()

  defp eventually(check, attempts) do
    if check.() do
      true
    else
      receive do
      after
        25 -> eventually(check, attempts - 1)
      end
    end
  end
end
