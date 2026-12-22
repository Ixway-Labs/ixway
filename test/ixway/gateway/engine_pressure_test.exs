defmodule Ixway.Gateway.EnginePressureTest do
  use ExUnit.Case, async: false

  alias Ixway.Fleet.EnginePoller
  alias Ixway.Gateway.{Backend, EngineCapacity, EnginePressure, InFlight, Registry}

  setup do
    original = Registry.snapshot()
    :sys.suspend(EnginePoller)
    EngineCapacity.reset()
    InFlight.reset()

    backend = %Backend{
      id: "engine-pressure-test",
      engine: :vllm,
      dialect: :openai_chat,
      base_url: "http://127.0.0.1:9",
      models: ["m"],
      deployment_revision: "weights-1",
      max_parallel: 2,
      telemetry: %{"enabled" => true, "stale_ms" => 5_000}
    }

    Registry.put_backend(backend)

    on_exit(fn ->
      Registry.restore(original)
      EngineCapacity.reset()
      InFlight.reset()
      :sys.resume(EnginePoller)
      EnginePoller.reset()
    end)

    %{backend: backend}
  end

  test "external queue pressure has minimum dwell and releases only at observed low water", %{
    backend: backend
  } do
    put(backend, %{queued_requests: 1}, 1)
    assert InFlight.depth(backend.id) == 0

    assert {:engine_pressure, %{"triggers" => ["queue"], "dwell_remaining_ms" => 500}} =
             EnginePressure.check(backend, 1_000)

    put(backend, %{queued_requests: 0}, 2)
    assert {:engine_pressure, _} = EnginePressure.check(backend, 1_499)
    assert {:available, %{"triggers" => []}} = EnginePressure.check(backend, 1_500)
  end

  test "KV pressure has hysteresis and running pressure honors known capacity", %{
    backend: backend
  } do
    put(backend, %{kv_usage: 0.96}, 1)
    assert {:engine_pressure, _} = EnginePressure.check(backend, 1_000)
    put(backend, %{kv_usage: 0.9}, 2)
    assert {:engine_pressure, _} = EnginePressure.check(backend, 1_600)
    put(backend, %{kv_usage: 0.85}, 3)
    assert {:available, _} = EnginePressure.check(backend, 1_600)

    put(backend, %{running_requests: 2}, 4)

    assert {:engine_pressure, %{"max_running_requests" => 2}} =
             EnginePressure.check(backend, 2_000)

    put(backend, %{running_requests: 1}, 5)
    assert {:available, _} = EnginePressure.check(backend, 2_500)
  end

  test "missing, stale and partial observations never cause paid-cloud preference", %{
    backend: backend
  } do
    assert {:available, %{"status" => "missing"}} = EnginePressure.check(backend)
    put(backend, %{queued_requests: 1}, 1)
    assert {:engine_pressure, _} = EnginePressure.check(backend, 1_000)
    put(backend, %{warm_models: ["m"]}, 2)
    assert {:available, _} = EnginePressure.check(backend, 1_100)

    stale =
      EngineCapacity.envelope(backend, {:ok, %{queued_requests: 1}}, {1, 1}, 3)
      |> put_in([:snapshot, :observed_at], DateTime.add(DateTime.utc_now(), -10, :second))

    EngineCapacity.ingest_batch([stale])
    assert {:available, %{"status" => "stale"}} = EnginePressure.check(backend)
    EngineCapacity.reset()
    assert {:available, %{"status" => "missing"}} = EnginePressure.check(backend)
  end

  test "a replaced deployment cannot inherit a previous deployment's pressure latch", %{
    backend: backend
  } do
    put(backend, %{kv_usage: 0.96}, 1)
    assert {:engine_pressure, _} = EnginePressure.check(backend, 1_000)
    replaced = %{backend | deployment_revision: "weights-2"}
    Registry.put_backend(replaced)
    put(replaced, %{kv_usage: 0.9}, 1)
    assert {:available, _} = EnginePressure.check(replaced, 1_100)
  end

  defp put(backend, fields, sequence) do
    EngineCapacity.ingest_batch([
      EngineCapacity.envelope(backend, {:ok, fields}, {1, 1}, sequence)
    ])
  end
end
