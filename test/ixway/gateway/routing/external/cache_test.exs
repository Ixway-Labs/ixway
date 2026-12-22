defmodule Ixway.Gateway.Routing.External.CacheTest do
  use ExUnit.Case, async: false

  alias Ixway.Gateway.Routing.External.Cache

  setup do
    Cache.reset()
    on_exit(&Cache.reset/0)
    :ok
  end

  test "a miss looks up as :none" do
    assert Cache.lookup("sess", "ixway/auto") == :none
  end

  test "put/lookup round-trips a target with its source and a fresh monotonic age" do
    target = %{backend: "ollama", model: "qwen3:4b"}
    before = System.monotonic_time(:millisecond)

    assert Cache.put("sess", "ixway/auto", target, :advisory) == :ok
    assert {:ok, ^target, written_at, :advisory} = Cache.lookup("sess", "ixway/auto")
    assert written_at >= before
  end

  test "a later put overwrites the previous verdict, including its source" do
    first = %{backend: "ollama", model: "m1"}
    second = %{backend: "ollama", model: "m2"}

    Cache.put("sess", "ixway/auto", first, :advisory)
    Cache.put("sess", "ixway/auto", second, :inline)

    assert {:ok, ^second, _written_at, :inline} = Cache.lookup("sess", "ixway/auto")
  end

  test "does not share a verdict between different intents on the same session" do
    one = %{backend: "ollama", model: "m1"}
    two = %{backend: "ollama", model: "m2"}

    Cache.put("sess", "ixway/one", one, :advisory)
    Cache.put("sess", "ixway/two", two, :advisory)

    assert {:ok, ^one, _written_at, :advisory} = Cache.lookup("sess", "ixway/one")
    assert {:ok, ^two, _written_at, :advisory} = Cache.lookup("sess", "ixway/two")
  end

  test "does not share a verdict between different sessions on the same intent" do
    one = %{backend: "ollama", model: "m1"}
    two = %{backend: "ollama", model: "m2"}

    Cache.put("sess-a", "ixway/auto", one, :advisory)
    Cache.put("sess-b", "ixway/auto", two, :advisory)

    assert {:ok, ^one, _written_at, :advisory} = Cache.lookup("sess-a", "ixway/auto")
    assert {:ok, ^two, _written_at, :advisory} = Cache.lookup("sess-b", "ixway/auto")
  end

  test "reset/0 forgets every entry" do
    Cache.put("sess", "ixway/auto", %{backend: "ollama", model: "m"}, :advisory)
    Cache.reset()
    assert Cache.lookup("sess", "ixway/auto") == :none
  end

  test "a sweep drops entries idle past the TTL and keeps the fresher ones" do
    now = System.monotonic_time(:millisecond)

    Cache.put("idle", "ixway/auto", %{backend: "ollama", model: "m"}, :advisory)
    Cache.put("busy", "ixway/auto", %{backend: "ollama", model: "m"}, :advisory)

    # Stamp the idle entry's write time forty milliseconds in the past on
    # the monotonic clock the sweep reads, without inventing a second write
    # path — the table is public, exactly like `Ixway.Shape.Sessions`'ss.
    :ets.update_element(
      :ixway_gateway_routing_external_cache,
      {"idle", "ixway/auto"},
      {3, now - 40}
    )

    assert Cache.sweep_at(20, now) == 1
    assert Cache.lookup("idle", "ixway/auto") == :none
    assert {:ok, _target, _written_at, :advisory} = Cache.lookup("busy", "ixway/auto")
  end

  test "a sweep with nothing idle deletes nothing" do
    Cache.put("busy", "ixway/auto", %{backend: "ollama", model: "m"}, :advisory)
    assert Cache.sweep(:timer.hours(24)) == 0
    assert {:ok, _target, _written_at, :advisory} = Cache.lookup("busy", "ixway/auto")
  end
end
