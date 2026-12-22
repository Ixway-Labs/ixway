defmodule Ixway.Gateway.Routing.Escalation.CacheTest do
  use ExUnit.Case, async: false

  alias Ixway.Gateway.Routing.Escalation.Cache

  setup do
    :ok = Supervisor.terminate_child(Ixway.Supervisor, Cache)
    start_supervised!({Cache, max_entries: 2})

    on_exit(fn ->
      if Process.whereis(Cache), do: GenServer.stop(Cache)
      {:ok, _pid} = Supervisor.restart_child(Ixway.Supervisor, Cache)
    end)

    :ok
  end

  test "capacity preserves stored latches and fails open for unseen keys" do
    Cache.ready()
    assert :ok = Cache.put("one", "intent", "generation", %{judgment_id: "first"})
    assert :ok = Cache.put("two", "intent", "generation", %{judgment_id: "second"})
    assert :unavailable = Cache.lookup("unseen", "intent", "generation")
    assert :ok = Cache.put("three", "intent", "generation", %{judgment_id: "overflow"})

    assert {:ok, %{judgment_id: "first"}} = Cache.lookup("one", "intent", "generation")
    assert {:ok, %{judgment_id: "second"}} = Cache.lookup("two", "intent", "generation")
    assert :unavailable = Cache.lookup("three", "intent", "generation")
  end

  test "duplicate keys do not consume capacity or replace evidence" do
    Cache.ready()
    assert :ok = Cache.put("one", "intent", "generation", %{judgment_id: "first"})
    assert :ok = Cache.put("one", "intent", "generation", %{judgment_id: "late"})
    assert :ok = Cache.put("two", "intent", "generation", %{judgment_id: "second"})

    assert {:ok, %{judgment_id: "first"}} = Cache.lookup("one", "intent", "generation")
    assert {:ok, %{judgment_id: "second"}} = Cache.lookup("two", "intent", "generation")
  end

  test "reset clears capacity state and readiness independently" do
    Cache.ready()
    Cache.put("one", "intent", "generation", %{})
    Cache.put("two", "intent", "generation", %{})
    Cache.put("overflow", "intent", "generation", %{})
    assert :unavailable = Cache.lookup("unseen", "intent", "generation")

    assert :ok = Cache.reset()
    assert :unavailable = Cache.lookup("unseen", "intent", "generation")

    Cache.ready()
    assert :none = Cache.lookup("unseen", "intent", "generation")
    assert :ok = Cache.put("new", "intent", "generation", %{judgment_id: "new"})
    assert {:ok, %{judgment_id: "new"}} = Cache.lookup("new", "intent", "generation")
  end
end
