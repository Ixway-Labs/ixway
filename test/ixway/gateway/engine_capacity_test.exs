defmodule Ixway.Gateway.EngineCapacityTest do
  use ExUnit.Case, async: false

  alias Ixway.Fleet.EnginePoller
  alias Ixway.Gateway.{Backend, EngineCapacity, Registry}

  setup do
    original = Registry.snapshot()
    :sys.suspend(EnginePoller)
    EngineCapacity.reset()

    on_exit(fn ->
      Registry.restore(original)
      EngineCapacity.reset()
      :sys.resume(EnginePoller)
      EnginePoller.reset()
    end)

    :ok
  end

  test "disabled, missing, failed and stale observations remain distinct from idle" do
    backend = backend()
    assert {:unknown, :disabled} = EngineCapacity.lookup(%{backend | telemetry: nil})
    assert {:unknown, :disabled} = EngineCapacity.lookup(%{backend | lifecycle: :disabled})
    Registry.put_backend(backend)
    assert {:unknown, :missing} = EngineCapacity.lookup(backend)

    put(backend, {:ok, %{queued_requests: 0, running_requests: 0}}, 1)

    assert {:ok, %{queued_requests: 0, running_requests: 0, kv_usage: nil, provenance: :engine}} =
             EngineCapacity.lookup(backend)

    put(backend, {:error, :transport_error}, 2)
    assert {:unknown, :poll_failed} = EngineCapacity.lookup(backend)

    assert %{state: :poll_failed, snapshot: %{queued_requests: nil, error: :transport_error}} =
             EngineCapacity.status(backend)

    assert %{snapshot: %{adapter: :vllm}} = EngineCapacity.status(backend)

    envelope = EngineCapacity.envelope(backend, {:ok, %{running_requests: 0}}, {1, 1}, 3)

    envelope =
      put_in(envelope, [:snapshot, :observed_at], DateTime.add(DateTime.utc_now(), -10, :second))

    EngineCapacity.ingest_batch([envelope])
    assert {:unknown, :stale} = EngineCapacity.lookup(backend)
    assert %{snapshot: %{running_requests: 0}, age_ms: age} = EngineCapacity.status(backend)
    assert age >= 10_000
  end

  test "mailbox delay does not renew freshness, and an expired generation cannot block recovery" do
    backend = backend()
    Registry.put_backend(backend)
    at = DateTime.add(DateTime.utc_now(), -10, :second)

    delayed =
      EngineCapacity.envelope(backend, {:ok, %{running_requests: 0, observed_at: at}}, {10, 1}, 1)

    assert delayed.snapshot.observed_at == at
    EngineCapacity.ingest_batch([delayed])
    assert {:unknown, :stale} = EngineCapacity.lookup(backend)

    recovered = EngineCapacity.envelope(backend, {:ok, %{running_requests: 2}}, {1, 1}, 1)
    EngineCapacity.ingest_batch([recovered])
    assert {:ok, %{running_requests: 2}} = EngineCapacity.lookup(backend)
  end

  test "endpoint identity, deployment changes, wrong owners and late generations are fenced" do
    backend = backend()
    Registry.put_backend(backend)
    put(backend, {:ok, %{running_requests: 7}}, 5)
    put(backend, {:ok, %{running_requests: 0}}, 4)
    assert {:ok, %{running_requests: 7}} = EngineCapacity.lookup(backend)

    old = EngineCapacity.envelope(backend, {:ok, %{running_requests: 0}}, {0, 1}, 100)
    wrong_owner = put_in(old, [:snapshot, :source], :"not-connected@engine")
    EngineCapacity.ingest_batch([old, wrong_owner])
    assert {:ok, %{running_requests: 7}} = EngineCapacity.lookup(backend)

    replaced = %{backend | deployment_revision: "weights-2"}
    Registry.put_backend(replaced)
    assert {:unknown, :revision_mismatch} = EngineCapacity.lookup(replaced)
    put(backend, {:ok, %{running_requests: 0}}, 6)
    assert {:unknown, :revision_mismatch} = EngineCapacity.lookup(replaced)
    put(replaced, {:ok, %{running_requests: 2}}, 1)

    assert {:ok, %{running_requests: 2, deployment_revision: "weights-2"}} =
             EngineCapacity.lookup(replaced)
  end

  test "future timestamps and malformed broadcasts cannot manufacture freshness" do
    backend = backend()
    Registry.put_backend(backend)
    envelope = EngineCapacity.envelope(backend, {:ok, %{running_requests: 0}}, {1, 1}, 1)

    future =
      put_in(envelope, [:snapshot, :observed_at], DateTime.add(DateTime.utc_now(), 60, :second))

    EngineCapacity.ingest_batch([future, %{id: backend.id}, nil])
    assert {:unknown, :missing} = EngineCapacity.lookup(backend)
    send(EngineCapacity, {:engine_capacity, :malformed})
    :sys.get_state(EngineCapacity)
    assert Process.alive?(Process.whereis(EngineCapacity))
  end

  test "invalid optional quantities, schema versions and malformed dates cannot poison or crash the cache" do
    backend = backend()
    Registry.put_backend(backend)
    envelope = EngineCapacity.envelope(backend, {:ok, %{running_requests: 0}}, {1, 1}, 1)

    invalid = [
      put_in(envelope, [:snapshot, :queued_requests], -1),
      put_in(envelope, [:snapshot, :running_requests], "many"),
      put_in(envelope, [:snapshot, :kv_usage], 2),
      put_in(envelope, [:snapshot, :warm_models], [nil]),
      put_in(envelope, [:snapshot, :schema_version], 99),
      put_in(envelope, [:snapshot, :observed_at], %{DateTime.utc_now() | year: nil})
    ]

    EngineCapacity.ingest_batch(invalid)
    assert Process.alive?(Process.whereis(EngineCapacity))
    assert {:unknown, :missing} = EngineCapacity.lookup(backend)
    EngineCapacity.ingest_batch([envelope])
    assert {:ok, %{running_requests: 0}} = EngineCapacity.lookup(backend)
  end

  test "a publisher cannot extend the operator's configured freshness lease" do
    backend = backend()
    Registry.put_backend(backend)
    envelope = EngineCapacity.envelope(backend, {:ok, %{queued_requests: 0}}, {1, 1}, 1)

    delayed =
      envelope
      |> put_in([:snapshot, :observed_at], DateTime.add(DateTime.utc_now(), -10, :second))
      |> put_in([:snapshot, :stale_ms], 300_000)

    EngineCapacity.ingest_batch([delayed])
    assert {:unknown, :stale} = EngineCapacity.lookup(backend)
    assert %{snapshot: %{stale_ms: 5_000}} = EngineCapacity.status(backend)
  end

  test "hash ownership is stable under membership ordering and spreads endpoints" do
    peers = [:a@engine, :b@engine, :c@engine]

    assert EngineCapacity.owner("shared", peers) ==
             EngineCapacity.owner("shared", Enum.reverse(peers))

    owners = for index <- 1..100, do: EngineCapacity.owner("backend-#{index}", peers)
    assert MapSet.new(owners) == MapSet.new(peers)
  end

  defp backend do
    %Backend{
      id: "engine-cache-test",
      engine: :vllm,
      dialect: :openai_chat,
      base_url: "http://127.0.0.1:9",
      models: ["m"],
      deployment_revision: "weights-1",
      telemetry: %{"enabled" => true, "stale_ms" => 5_000}
    }
  end

  defp put(backend, result, sequence) do
    EngineCapacity.ingest_batch([EngineCapacity.envelope(backend, result, {1, 1}, sequence)])
  end
end
