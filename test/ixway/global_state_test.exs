defmodule Ixway.GlobalStateTest do
  # Resets the node-global singletons it is asserting about.
  use ExUnit.Case, async: false

  alias Ixway.Fleet.EnginePoller
  alias Ixway.Gateway.{Backend, EngineCapacity, InFlight, Registry}
  alias Ixway.GlobalState
  alias Ixway.Observe.TailDigest
  alias Ixway.Pricing.ResourceWindow
  alias Ixway.Shape.Breaker

  describe "drain/0" do
    test "publishes what the application's digest is holding" do
      # The leak this module exists for: an event broadcast during one test,
      # still buffered behind the coalescing timer, delivered into the next
      # module's LiveView. Draining sends it now, while this test is the only
      # subscriber.
      :ok = Phoenix.PubSub.subscribe(Ixway.PubSub, TailDigest.topic())

      Phoenix.PubSub.broadcast(
        Ixway.PubSub,
        Ixway.Observe.tail_topic(),
        {:gateway_request, %{id: "drain-probe", requested_model: "m", session_id: nil}}
      )

      GlobalState.drain()

      assert_receive {:tail_digest, %{rows: rows}}, 1_000
      assert Enum.any?(rows, &(&1.id == "drain-probe"))

      # And the buffer is now empty: a second drain publishes nothing.
      GlobalState.drain()
      refute_receive {:tail_digest, _digest}, 300
    end

    test "is safe when a singleton is not running" do
      # `on_exit` runs after the test, in its own process, and a plain
      # ExUnit.Case module may have booted none of the tree. An exit here
      # would fail a test that had already passed.
      stop_supervised(Ixway.Observe.TailDigest)
      assert GlobalState.drain() == :ok
    end
  end

  describe "reset/0" do
    test "clears the shaping breaker, which has no process to be skipped as not running" do
      # `call/2` skips a module that is not a running process; the breaker
      # uses ETS behind plain functions, so listing it as an
      # accumulator would have reset nothing without its own clause.
      Breaker.record_failure()
      assert Breaker.failures() == 1

      GlobalState.reset()

      assert Breaker.failures() == 0
    end

    test "empties the in-flight lease table" do
      InFlight.checkout("reset-probe", %{
        request_id: Ecto.UUID.generate(),
        session_id: "s",
        requested_model: "m",
        resolved_model: "m",
        backend_id: "reset-probe",
        stream: false,
        started_at: DateTime.utc_now()
      })

      assert InFlight.depth("reset-probe") == 1

      GlobalState.reset()

      assert InFlight.depth("reset-probe") == 0
      assert InFlight.list() == []
    end

    test "cancels fleet producers and clears engine and resource observations" do
      original = Registry.snapshot()

      on_exit(fn ->
        Registry.restore(original)
        GlobalState.drain()
        GlobalState.reset()
      end)

      GlobalState.drain()
      GlobalState.reset()

      backend = %Backend{
        id: "fleet-reset-probe",
        engine: :vllm,
        base_url: "http://127.0.0.1:9",
        resource_group: "fleet-reset-probe",
        telemetry: %{"enabled" => true, "stale_ms" => 5_000}
      }

      Registry.put_backend(backend)

      generation = {System.system_time(:microsecond), System.unique_integer([:positive])}
      envelope = EngineCapacity.envelope(backend, {:ok, %{running_requests: 2}}, generation, 1)
      EngineCapacity.ingest_batch([envelope])
      assert {:ok, %{running_requests: 2}} = EngineCapacity.lookup(backend)

      publish_resource_probe(backend)
      assert %{state: :incomplete, missing_intervals: 1} = ResourceWindow.snapshot(backend)

      # Restore configuration before cancelling work: the poller stays live
      # throughout this test, and must not schedule the test endpoint again.
      Registry.restore(original)
      {worker, monitor, token} = seed_polling_worker(backend, envelope)

      GlobalState.reset()

      assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, 1_000
      assert {:unknown, :missing} = EngineCapacity.lookup(backend)
      assert {:ok, %{}} = ResourceWindow.snapshots()
      state = :sys.get_state(EnginePoller)
      refute Map.has_key?(state.tasks, token)
      refute Map.has_key?(state.next, backend.id)
      refute Map.has_key?(state.pending, backend.id)

      # Reset retains the collector's subscription and clears its coverage
      # flags, so later valid settlements start a clean observation window.
      Registry.put_backend(%{backend | telemetry: nil})
      publish_resource_probe(backend, DateTime.utc_now())
      key = Backend.capacity_key(backend)

      assert {:ok, %{^key => %{complete?: true, missing_intervals: 0}}} =
               ResourceWindow.snapshots()
    end
  end

  describe "the inventory" do
    # The point of this module is that the leak recurs. It will recur through
    # a *new* singleton — someone adds a coalescer or an ETS accumulator, does
    # not know this helper exists, and the next reshuffle of module ordering
    # finds it. So the inventory is asserted rather than maintained by memory:
    # a new `flush/0` or `reset/0` on an application module fails this test
    # until it is either drained, reset, or explicitly excluded with a reason.
    @deliberately_excluded %{
      # Per-backend caches owned by the tests that seed them. Clearing these
      # globally would erase capability descriptors and latency history that
      # a module deliberately set up in `setup_all`.
      Ixway.Gateway.Capability => "seeded per test module; not residue",
      Ixway.Gateway.Utilization => "reset beside FleetDepth by the modules that use it",
      Ixway.Gateway.WaitEstimate => "reset by the modules that seed duration history",
      # Draining the ingest tail needs the Repo and can block on a sandbox
      # connection this process does not own. Modules that emit envelopes call
      # `Observe.sync/1` themselves, where the ownership is theirs.
      Ixway.Observe => "needs the Repo; callers sync explicitly",
      Ixway.Observe.Writer => "needs the Repo; callers sync explicitly",
      # Process-dictionary stubs: their reset/0 clears the *calling process*,
      # not node state, so there is no residue for a global drain to find.
      Ixway.IntelStubEmbedder => "process-local; each test resets its own dictionary",
      Ixway.IntelStubSidecar => "process-local; each test resets its own dictionary",
      Ixway.Gateway.Routing.External.Client.Stub =>
        "process-local; each test resets its own dictionary",
      # A test helper over the process environment and the operator settings
      # ETS; the shaping test modules call it in their own setup and on_exit.
      Ixway.ShapingSettings => "test helper; callers reset it themselves",
      # The helper itself.
      Ixway.GlobalState => "this module"
    }

    test "every application singleton is drained, reset, or excluded with a reason" do
      {:ok, modules} = :application.get_key(:ixway, :modules)

      candidates =
        for module <- modules,
            Code.ensure_loaded?(module),
            exports_singleton_api?(module),
            do: module

      covered = GlobalState.coalescers() ++ GlobalState.accumulators()
      unclassified = candidates -- (covered ++ Map.keys(@deliberately_excluded))

      assert unclassified == [],
             """
             These modules expose a flush/0, drain/0 or reset/0 and are not
             classified in Ixway.GlobalState:

               #{Enum.map_join(unclassified, "\n  ", &inspect/1)}

             Node-global state that nothing drains is how one module's residue
             becomes the next module's failure. Add each to @coalescers or
             @accumulators there, or to @deliberately_excluded here with the
             reason it does not belong.
             """
    end

    test "everything the helper claims to cover actually exports what it calls" do
      for module <- GlobalState.coalescers() do
        assert function_exported?(module, :flush, 0), "#{inspect(module)} has no flush/0"
      end

      # `function_exported?/3` does not load: the accumulators that are boot
      # processes are loaded already, but `Ixway.Shape.Breaker` is plain
      # functions over ETS.
      for module <- GlobalState.accumulators() do
        {:module, ^module} = Code.ensure_loaded(module)
        assert function_exported?(module, :reset, 0), "#{inspect(module)} has no reset/0"
      end
    end

    test "the polling producer is reset before its capacity cache" do
      modules = GlobalState.accumulators()
      producer = Enum.find_index(modules, &(&1 == EnginePoller))
      consumer = Enum.find_index(modules, &(&1 == EngineCapacity))

      assert is_integer(producer)
      assert is_integer(consumer)
      assert producer < consumer
    end
  end

  defp publish_resource_probe(backend, started_at \\ nil) do
    Phoenix.PubSub.broadcast(
      Ixway.PubSub,
      Ixway.Observe.tail_topic(),
      {:gateway_request,
       %{
         id: Ecto.UUID.generate(),
         backend_id: backend.id,
         upstream_started_at: started_at,
         completed_at: DateTime.utc_now(),
         local_resource_usage: %{
           version: 1,
           complete: true,
           intervals: [
             %{
               backend_id: backend.id,
               resource_key: Backend.capacity_key(backend),
               cost_model: backend.cost_model,
               upstream_started_at: started_at && DateTime.to_iso8601(started_at),
               completed_at: DateTime.to_iso8601(DateTime.utc_now())
             }
           ]
         },
         status: :interrupted
       }}
    )
  end

  defp seed_polling_worker(backend, envelope) do
    worker =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    monitor = Process.monitor(worker)
    token = make_ref()

    :sys.replace_state(EnginePoller, fn state ->
      task = %{
        pid: worker,
        monitor: Process.monitor(worker),
        timer: Process.send_after(self(), {:timeout, token}, 60_000),
        backend: backend
      }

      %{
        state
        | tasks: Map.put(state.tasks, token, task),
          next: Map.put(state.next, backend.id, {:probe, 60_000}),
          pending: Map.put(state.pending, backend.id, envelope)
      }
    end)

    {worker, monitor, token}
  end

  defp exports_singleton_api?(module) do
    Enum.any?([:flush, :drain, :reset], &function_exported?(module, &1, 0))
  end
end
