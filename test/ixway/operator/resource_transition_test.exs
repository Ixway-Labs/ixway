defmodule Ixway.Operator.ResourceTransitionTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.Fleet.Snapshot
  alias Ixway.Gateway.{Backend, Dispatch, FleetConfig, FleetDepth, InFlight, Registry}
  alias Ixway.Operator.{GatewayConfig, Setting, SettingsCache}

  setup do
    original = Registry.snapshot()
    gateway = Application.get_env(:ixway, Ixway.Gateway)
    dispatch = :ets.lookup(SettingsCache.table(), "routing.dispatch")

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, gateway)
      SettingsCache.delete("routing.dispatch")
      for {key, value} <- dispatch, do: SettingsCache.put(%Setting{key: key, value: value})
      Registry.restore(original)
    end)

    backend = %Backend{
      id: "resource-transition-test",
      engine: :ollama,
      dialect: :openai_chat,
      base_url: "http://127.0.0.1:9",
      models: ["m"]
    }

    Registry.put_backend(backend)
    %{backend: backend}
  end

  test "changing only the API prefix requires retiring qualified authority", %{backend: backend} do
    :ok = Sandbox.checkout(Ixway.Repo)
    qualified = %{backend | resource_authority: :qualified_v1, resource_group: "prefix-custody"}
    Registry.put_backend(qualified)

    assert_raise ArgumentError, ~r/retire qualified resource authority/, fn ->
      GatewayConfig.validate_resource_transitions!([%{qualified | api_prefix: "/other"}])
    end
  end

  test "resource identity cannot change while ready, or while drained work remains", %{
    backend: backend
  } do
    changed = %{backend | resource_group: "new-gpu", lifecycle: :draining}

    assert_raise ArgumentError, ~r/drain the resource/, fn ->
      GatewayConfig.validate_resource_transitions!([changed])
    end

    Registry.put_backend(%{backend | lifecycle: :draining})
    lease = InFlight.checkout(backend.id)

    try do
      assert_raise ArgumentError, ~r/outstanding work/, fn ->
        GatewayConfig.validate_resource_transitions!([changed])
      end
    after
      InFlight.checkin(lease)
    end

    assert GatewayConfig.validate_resource_transitions!([changed]) == :ok

    assert_raise ArgumentError, ~r/resume after publication/, fn ->
      GatewayConfig.validate_resource_transitions!([%{changed | lifecycle: :ready}])
    end
  end

  test "resource membership is derived on publication and updates with a move", %{
    backend: backend
  } do
    assert Registry.resource_members(backend.id) == [backend.id]
    grouped = %{backend | resource_group: "gpu"}
    Registry.put_backend(grouped)
    sibling = %{grouped | id: "resource-transition-sibling"}
    Registry.put_backend(sibling)

    assert Enum.sort(Registry.resource_members("resource:gpu")) ==
             Enum.sort([backend.id, sibling.id])

    assert Registry.resource_members(backend.id) == :unknown
    Registry.delete_backend(sibling.id)
    assert Registry.resource_members("resource:gpu") == [backend.id]
    assert Registry.resource_members("resource:missing") == :unknown
  end

  test "a peer adopts the latest moved and resumed topology after missing intermediate drain edits",
       %{
         backend: backend
       } do
    publish_latest(%{backend | resource_group: "new-gpu"})
    pid = Process.whereis(Registry)
    assert Registry.reload() == :ok
    assert Process.whereis(Registry) == pid
    assert {:ok, current} = Registry.backend(backend.id)
    assert current.lifecycle == :ready
    assert Backend.capacity_key(current) == "resource:new-gpu"
    assert Registry.pending_resource_transitions() == []
  end

  test "direct deletion retains only old resource occupancy until its local lease finishes", %{
    backend: backend
  } do
    backend = %{backend | resource_group: "retirement-gpu"}
    sibling = %{backend | id: "retirement-survivor"}
    Registry.put_backend(backend)
    Registry.put_backend(sibling)
    held = InFlight.checkout(backend.id)

    try do
      Registry.delete_backend(backend.id)
      assert Registry.backend(backend.id) == :error
      refute Enum.any?(Registry.backends(), &(&1.id == backend.id))
      refute Enum.any?(Registry.backends_serving("m"), &(&1.id == backend.id))

      assert Registry.resource_members("resource:retirement-gpu") ==
               Enum.sort([backend.id, sibling.id])

      runtime = Enum.find(Snapshot.runtime(), &(&1.id == sibling.id))
      assert runtime.resource_in_flight == 1
      snapshot = Registry.snapshot()
      Process.sleep(150)
      assert Registry.snapshot() == snapshot
      assert Registry.backend(backend.id) == :error
      InFlight.checkin(held)

      eventually(fn ->
        Registry.resource_members("resource:retirement-gpu") == [sibling.id]
      end)

      assert Registry.backend(backend.id) == :error
      assert Enum.find(Snapshot.runtime(), &(&1.id == sibling.id)).resource_in_flight == 0
    after
      InFlight.checkin(held)
    end
  end

  test "trusted deletion retains fresh peer occupancy and cleans it after source expiry", %{
    backend: backend
  } do
    backend = %{backend | resource_group: "peer-retirement-gpu"}
    sibling = %{backend | id: "peer-retirement-survivor"}
    Registry.put_backend(backend)
    Registry.put_backend(sibling)
    fresh = System.monotonic_time(:millisecond) + 10_000
    :ets.insert(FleetDepth.table(), {backend.id, 1, fresh})

    try do
      publish_latest(sibling)
      Registry.reload()
      assert Registry.backend(backend.id) == :error

      assert Registry.resource_members("resource:peer-retirement-gpu") ==
               Enum.sort([backend.id, sibling.id])

      assert Enum.find(Snapshot.runtime(), &(&1.id == sibling.id)).resource_in_flight == 1
      expired = System.monotonic_time(:millisecond) - 1
      :ets.insert(FleetDepth.table(), {backend.id, 1, expired})

      eventually(fn ->
        Registry.resource_members("resource:peer-retirement-gpu") == [sibling.id]
      end)

      assert Registry.backend(backend.id) == :error
      assert Enum.find(Snapshot.runtime(), &(&1.id == sibling.id)).resource_in_flight == 0
    after
      :ets.delete(FleetDepth.table(), backend.id)
    end
  end

  test "a trusted grouped topology survives a missed Dispatch policy publication", %{
    backend: backend
  } do
    pid = Process.whereis(Registry)
    cache = Process.whereis(SettingsCache)

    SettingsCache.put(%Setting{
      key: "routing.dispatch",
      value: %{"value" => %{backend.id => %{"limit" => 1, "wait_ms" => 0}}}
    })

    latest = %{backend | resource_group: "delayed-policy-gpu"}

    assert_raise ArgumentError, ~r/move routing.dispatch limits/, fn ->
      FleetConfig.validate_groups!([latest], %{backend.id => %{"limit" => 1}})
    end

    publish_latest(latest)
    assert Registry.reload() == :ok
    assert Process.whereis(Registry) == pid
    assert Process.whereis(SettingsCache) == cache
    assert {:ok, %{resource_group: "delayed-policy-gpu"}} = Registry.backend(backend.id)

    assert {:error, :resource_policy_missing} =
             Dispatch.acquire("resource:delayed-policy-gpu", :interactive, 0)

    SettingsCache.put(%Setting{
      key: "routing.dispatch",
      value: %{"value" => %{"resource:delayed-policy-gpu" => %{"limit" => 1, "wait_ms" => 0}}}
    })

    assert {:ok, permit, 0} = Dispatch.acquire("resource:delayed-policy-gpu", :interactive, 0)

    try do
      assert {:error, :capacity} =
               Dispatch.acquire("resource:delayed-policy-gpu", :interactive, 0)

      assert Process.whereis(Registry) == pid
      assert Process.whereis(SettingsCache) == cache
    after
      Dispatch.release(permit)
    end
  end

  test "resource budgets come from current declarations rather than retired member count", %{
    backend: backend
  } do
    cost = %{idle_watts: 1, peak_watts: 2, usd_per_kwh: 0.2, capital_usd: 0}
    backend = %{backend | resource_group: "budget-retirement-gpu", cost_model: cost}
    sibling = %{backend | id: "budget-retirement-owner"}
    Registry.put_backend(backend)
    Registry.put_backend(sibling)
    held = InFlight.checkout(backend.id)

    try do
      Registry.delete_backend(backend.id)
      assert Registry.resource_cost_model("resource:budget-retirement-gpu") == cost
      assert Registry.backend(backend.id) == :error
      Registry.put_backend(%{sibling | cost_model: nil})
      assert Registry.resource_cost_model("resource:budget-retirement-gpu") == nil

      assert Registry.resource_members("resource:budget-retirement-gpu") ==
               Enum.sort([backend.id, sibling.id])

      assert Registry.resource_cost_model("resource:unknown-budget") == nil
    after
      InFlight.checkin(held)
    end
  end

  test "missed maintenance publications quarantine both domains until the old lease finishes", %{
    backend: backend
  } do
    backend = %{backend | resource_group: "old-gpu"}
    Registry.put_backend(backend)
    old_peer = %{backend | id: "resource-old-peer"}
    new_peer = %{backend | id: "resource-new-peer", resource_group: "new-gpu"}
    Registry.put_backend(old_peer)
    Registry.put_backend(new_peer)

    SettingsCache.put(%Setting{
      key: "routing.dispatch",
      value: %{
        "value" => %{
          "resource:old-gpu" => %{"limit" => 1, "wait_ms" => 0},
          "resource:new-gpu" => %{"limit" => 1, "wait_ms" => 0}
        }
      }
    })

    {:ok, permit, 0} = Dispatch.acquire("resource:old-gpu", :interactive, 0)
    held = InFlight.checkout(backend.id)
    publish_latest(%{backend | resource_group: "new-gpu"}, [old_peer, new_peer])
    pid = Process.whereis(Registry)

    try do
      assert Registry.reload() == :ok
      assert Process.whereis(Registry) == pid
      assert {:ok, current} = Registry.backend(backend.id)
      assert current.lifecycle == :draining
      assert Backend.capacity_key(current) == "resource:old-gpu"
      assert {:ok, %{lifecycle: :draining}} = Registry.backend(old_peer.id)
      assert {:ok, %{lifecycle: :draining}} = Registry.backend(new_peer.id)

      assert Registry.pending_resource_transitions() == [
               %{
                 backend: backend.id,
                 from: "resource:old-gpu",
                 to: "resource:new-gpu",
                 reason: :local_work_outstanding
               }
             ]

      # Repeated retry reads preserve the exact persistent topology while busy.
      snapshot = Registry.snapshot()
      Process.sleep(150)
      assert Registry.snapshot() == snapshot
      InFlight.checkin(held)
      assert Registry.pending_resource_transitions() != []
      Dispatch.release(permit)
      eventually(fn -> Registry.pending_resource_transitions() == [] end)

      assert {:ok, %{lifecycle: :ready} = current} = Registry.backend(backend.id)
      assert Backend.capacity_key(current) == "resource:new-gpu"
      assert {:ok, %{lifecycle: :ready}} = Registry.backend(old_peer.id)
      assert {:ok, %{lifecycle: :ready}} = Registry.backend(new_peer.id)
      assert Process.whereis(Registry) == pid
    after
      InFlight.checkin(held)
      Dispatch.release(permit)
    end
  end

  defp publish_latest(backend, peers \\ []) do
    backends = Enum.map([backend | peers], &Map.from_struct/1)
    backends = Enum.map(backends, &Map.delete(&1, :served_models))

    Application.put_env(:ixway, Ixway.Gateway,
      backends: backends,
      aliases: [],
      intents: [],
      declared_capabilities: [],
      baseline: nil
    )
  end

  defp eventually(check, remaining \\ 100)
  defp eventually(check, 0), do: assert(check.())

  defp eventually(check, remaining) do
    if check.() do
      :ok
    else
      Process.sleep(10)
      eventually(check, remaining - 1)
    end
  end
end
