defmodule Ixway.Shape.OriginalsTest do
  @moduledoc """
  The originals store: what a marker redeems to, for whom, for how long,
  and what the caps do when they bind — refuse the put, never evict an
  original a marker upstream already points at.
  """

  # One named node-global table.
  use ExUnit.Case, async: false

  alias Ixway.Shape.{Marker, Originals}

  @no_limits %{ttl_ms: :timer.hours(1), max_entries: 1_000_000, max_bytes: 1_000_000_000}
  @owner "key-a"
  @other "key-b"

  setup do
    Originals.reset()
    on_exit(fn -> Originals.reset() end)
    :ok
  end

  test "a put is readable back by its owner and by nobody else" do
    bytes = "the original tool output\nline two"
    id = Marker.id(bytes)

    assert Originals.put(id, bytes, @owner) == :ok
    assert Originals.fetch(id, @owner) == {:ok, bytes}
    assert Originals.fetch(id, @other) == :error
    assert Originals.fetch(Marker.id("something else"), @owner) == :error
  end

  test "a second owner of the same bytes shares the entry; both may read it" do
    bytes = String.duplicate("x", 100)
    id = Marker.id(bytes)

    assert Originals.put(id, bytes, @owner) == :ok
    assert Originals.put(id, bytes, @other) == :ok
    assert Originals.fetch(id, @owner) == {:ok, bytes}
    assert Originals.fetch(id, @other) == {:ok, bytes}
    assert Originals.size() == 1
  end

  test "concurrent owners of the same bytes are all retained" do
    bytes = String.duplicate("shared output\n", 256)
    id = Marker.id(bytes)
    owners = Enum.map(1..200, &"concurrent-key-#{&1}")

    results =
      Task.async_stream(owners, &Originals.put(id, bytes, &1),
        max_concurrency: 200,
        ordered: false,
        timeout: 5_000
      )
      |> Enum.to_list()

    assert Enum.all?(results, &match?({:ok, :ok}, &1))
    assert Enum.all?(owners, &match?({:ok, ^bytes}, Originals.fetch_local(id, &1)))
    assert Originals.size() == 1
    assert Originals.bytes() == byte_size(bytes)
  end

  test "a put whose marker is not the hash of the bytes is refused" do
    assert Originals.put("ixr-" <> String.duplicate("0", 24), "bytes", @owner) ==
             {:error, :identity}

    assert Originals.size() == 0
  end

  test "the TTL sweep drops an aged entry and keeps a fresh one" do
    old = "old"
    fresh = "fresh"
    assert Originals.put(Marker.id(old), old, @owner) == :ok
    # A sweep with a negative TTL ages everything out.
    Originals.sweep(%{@no_limits | ttl_ms: -1})
    assert Originals.fetch(Marker.id(old), @owner) == :error

    assert Originals.put(Marker.id(fresh), fresh, @owner) == :ok
    Originals.sweep(@no_limits)
    assert Originals.fetch(Marker.id(fresh), @owner) == {:ok, fresh}
  end

  test "a re-put refreshes the entry's age — every turn the block is seen keeps its original alive" do
    bytes = "seen every turn"
    id = Marker.id(bytes)
    assert Originals.put(id, bytes, @owner) == :ok
    before = Originals.put_at(id) - 1

    # Age the stored entry directly; refreshing must advance it even when
    # both puts execute within the same clock tick.
    assert :ets.update_element(:ixway_shape_originals, id, {4, before})
    assert Originals.put_at(id) == before
    assert Originals.put(id, bytes, @owner) == :ok
    assert Originals.put_at(id) > before
  end

  test "past the entry cap a new put is refused and existing entries survive" do
    kept = "kept"
    assert Originals.put(Marker.id(kept), kept, @owner) == :ok
    Originals.limit(%{@no_limits | max_entries: 1})

    assert Originals.put(Marker.id("one more"), "one more", @owner) == {:error, :full}
    assert Originals.fetch(Marker.id(kept), @owner) == {:ok, kept}
    # A refresh of an entry already held is not a new entry and is not refused.
    assert Originals.put(Marker.id(kept), kept, @owner) == :ok
  after
    Originals.limit(@no_limits)
  end

  test "past the byte cap a new put is refused; the sweep never empties the table" do
    big = String.duplicate("b", 10_000)
    assert Originals.put(Marker.id(big), big, @owner) == :ok
    Originals.limit(%{@no_limits | max_bytes: 12_000})

    assert Originals.put(Marker.id("x" <> big), "x" <> big, @owner) == {:error, :full}
    Originals.sweep(%{@no_limits | max_bytes: 12_000})
    assert Originals.fetch(Marker.id(big), @owner) == {:ok, big}
    assert Originals.bytes() >= 10_000
  after
    Originals.limit(@no_limits)
  end

  test "with no peers, fetch is the local read: a hit is local and a miss is :error" do
    # `fetch/2` reads through to `Node.list()` on a local miss. Unclustered
    # that list is empty, so both answers come from this node's table; the
    # cross-node half is proved in `originals_cluster_test.exs`, under
    # `mix test.distributed`.
    assert Node.list() == []

    bytes = "local"
    assert Originals.put(Marker.id(bytes), bytes, @owner) == :ok
    assert Originals.fetch_local(Marker.id(bytes), @owner) == {:ok, bytes}
    assert Originals.fetch(Marker.id(bytes), @owner) == {:ok, bytes}

    assert Originals.fetch_local(Marker.id("never put"), @owner) == :error
    assert Originals.fetch(Marker.id("never put"), @owner) == :error
  end

  test "the store is a GlobalState accumulator, so every test leaves it empty" do
    assert Originals in Ixway.GlobalState.accumulators()
  end
end
