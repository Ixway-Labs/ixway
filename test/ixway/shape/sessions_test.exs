defmodule Ixway.Shape.SessionsTest do
  # The per-node session table is shared state.
  use ExUnit.Case, async: false

  alias Ixway.Shape.Sessions

  setup do
    Sessions.reset()
    on_exit(fn -> Sessions.reset() end)
    :ok
  end

  test "the first request decides and every later one reads the record" do
    id = "sess-#{System.unique_integer([:positive])}"

    assert Sessions.lookup(id) == :none
    assert Sessions.resolve(id, fn -> {:shape, [A]} end) == {:shape, [A]}

    # A different decision offered later is ignored: the session is sticky.
    assert Sessions.resolve(id, fn -> {:passthrough, []} end) == {:shape, [A]}
    assert Sessions.lookup(id) == {:ok, {:shape, [A]}}
  end

  test "forget/1 lets a session decide afresh; reset/0 forgets every session" do
    id = "sess-#{System.unique_integer([:positive])}"
    Sessions.resolve(id, fn -> {:shape, []} end)

    Sessions.forget(id)
    assert Sessions.resolve(id, fn -> {:passthrough, []} end) == {:passthrough, []}

    Sessions.resolve("other-#{id}", fn -> {:shape, []} end)
    assert Sessions.size() == 2
    Sessions.reset()
    assert Sessions.size() == 0
  end

  test "a sweep drops sessions idle past the TTL and keeps the ones still talking" do
    idle = "idle-#{System.unique_integer([:positive])}"
    busy = "busy-#{System.unique_integer([:positive])}"
    now = System.monotonic_time(:millisecond)

    Sessions.resolve_at(idle, fn -> {:shape, []} end, now - 40)
    Sessions.resolve_at(busy, fn -> {:shape, []} end, now - 40)

    # The TTL is measured on the monotonic clock. Touch the busy session at
    # the sweep instant while leaving the idle session forty milliseconds old.
    Sessions.resolve_at(busy, fn -> {:passthrough, []} end, now)

    assert Sessions.sweep_at(20, now) == 1
    assert Sessions.lookup(idle) == :none
    assert Sessions.lookup(busy) == {:ok, {:shape, []}}
  end
end
