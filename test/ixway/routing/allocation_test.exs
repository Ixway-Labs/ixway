defmodule Ixway.Routing.AllocationTest do
  use Ixway.DataCase, async: false
  alias Ixway.Gateway.Dispatch
  alias Ixway.Operator.{Setting, Settings, SettingsCache}
  alias Ixway.Routing.{Allocation, Config, Reclamation}

  setup do
    backend = "dynamic-#{System.unique_integer([:positive])}"
    config = %{"limit" => 2, "dynamic" => true}
    Settings.put("routing.dispatch", %{backend => config})
    on_exit(fn -> SettingsCache.delete("routing.dispatch") end)
    %{backend: backend, config: config}
  end

  test "release requires a permanent exact-incarnation fence and external proof", %{backend: b} do
    report = %{"revision" => nil, "active" => 0, "queued" => 0}
    assert {:ok, %{grant: %{"held" => 2}}} = Allocation.heartbeat(b, "old", report)
    assert {:error, :external_fence_required} = Reclamation.release(b, "old", 1, %{})
    assert {:ok, %{"held" => 2, "revision" => revision}} = Reclamation.fence(b, "old", "operator")
    assert {:error, :incarnation_fenced} = Allocation.heartbeat(b, "old", report)
    assert {:ok, %{grant: %{"held" => 0}}} = Allocation.heartbeat(b, "new", report)

    proof = %{
      "actor" => "operator",
      "upstream_stopped" => true,
      "evidence" => "VM terminated; provider work drained"
    }

    assert {:error, :stale_fence} = Reclamation.release(b, "old", revision - 1, proof)

    assert {:ok, %{"held" => 0, "fenced" => true}} =
             Reclamation.release(b, "old", revision, proof)

    assert {:error, :incarnation_fenced} = Allocation.heartbeat(b, "old", report)
    assert {:ok, %{grant: %{"held" => 2}}} = Allocation.heartbeat(b, "new", report)
    assert {:error, :stale_fence} = Reclamation.release(b, "old", revision, proof)
  end

  test "cold and expired grants fail closed; shrinking preserves active streams", %{
    backend: b,
    config: c
  } do
    assert {:error, :capacity} = Dispatch.acquire(b, :interactive, 0)
    assert :ok = Allocation.tick("test-owner")
    assert {:ok, first, 0} = Dispatch.acquire(b, :interactive, 0)
    assert {:ok, second, 0} = Dispatch.acquire(b, :batch, 0)
    assert {:error, :capacity} = Dispatch.acquire(b, :interactive, 0)
    Dispatch.install_grant(b, c, 2, 0, System.monotonic_time(:millisecond) + 1000)
    assert Dispatch.allocation_snapshot(b).active == 2
    Dispatch.release(first)
    Dispatch.release(second)
    assert {:error, :capacity} = Dispatch.acquire(b, :interactive, 0)
    # Delayed publication must not undo a newer zero fence.
    Dispatch.install_grant(b, c, 1, 2, System.monotonic_time(:millisecond) + 1000)
    assert {:error, :capacity} = Dispatch.acquire(b, :interactive, 0)
    Dispatch.install_grant(b, c, 3, 2, System.monotonic_time(:millisecond) - 1)
    assert {:error, :capacity} = Dispatch.acquire(b, :interactive, 0)
  end

  test "authoritative policy wins over a stale node's larger cached budget", %{
    backend: b,
    config: c
  } do
    SettingsCache.put(%Setting{
      key: "routing.dispatch",
      value: %{"value" => %{b => %{c | "limit" => 100}}}
    })

    assert {:ok, %{grant: %{"held" => 2}}} =
             Allocation.heartbeat(b, "a", %{"revision" => nil, "active" => 0, "queued" => 100})

    Allocation.tick("a")
    assert {:error, :capacity} = Dispatch.acquire(b, :interactive, 0)
  end

  test "dynamic and static allocations cannot be combined" do
    assert {:error, :invalid_value} =
             Config.validate(
               %{"x" => %{"limit" => 2, "dynamic" => true, "node_limits" => %{"a" => 2}}},
               :dispatch
             )
  end

  test "a small node grant does not silently erase the foreground reserve", %{
    backend: b,
    config: c
  } do
    c = Map.put(c, "foreground_reserved", 1)
    Settings.put("routing.dispatch", %{b => c})
    Dispatch.install_grant(b, c, 1, 1, System.monotonic_time(:millisecond) + 10_000)
    assert {:error, :capacity} = Dispatch.acquire(b, :batch, 0)
    assert {:ok, lease, 0} = Dispatch.acquire(b, :interactive, 0)
    Dispatch.release(lease)
    assert {:ok, aged, 0} = Dispatch.acquire(b, :aged_batch, 0)
    Dispatch.release(aged)
  end

  test "concurrent admission remains bounded while fences change", %{backend: b, config: c} do
    Dispatch.install_grant(b, c, 1, 2, System.monotonic_time(:millisecond) + 10_000)

    results =
      1..500
      |> Task.async_stream(
        fn n ->
          if rem(n, 20) == 0,
            do:
              Dispatch.install_grant(
                b,
                c,
                n,
                rem(n, 3),
                System.monotonic_time(:millisecond) + 10_000
              )

          case Dispatch.acquire(b, :interactive, 0) do
            {:ok, lease, 0} ->
              assert Dispatch.snapshot(b).active <= 2
              Dispatch.release(lease)
              :admitted

            {:error, :capacity} ->
              :bounded
          end
        end,
        max_concurrency: 20
      )
      |> Enum.to_list()

    assert length(results) == 500
    assert Dispatch.snapshot(b).active == 0
  end
end
