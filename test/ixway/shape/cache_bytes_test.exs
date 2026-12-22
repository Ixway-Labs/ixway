defmodule Ixway.Shape.CacheBytesTest do
  @moduledoc """
  The memo's byte cap and its sweep.

  `async: false` and it empties the shared table: unlike `Ixway.Shape.CacheTest`,
  which asserts only on keys it wrote, everything here is about the table's
  *totals*, which cannot be measured a key at a time.

  The cap exists because an entry count is not a size. A shaped verdict
  carries the replacement binary, so 50,000 entries is anywhere between a few
  megabytes and a few gigabytes, and the obvious instrument for the
  difference does not work: `:ets.info(table, :memory)` excludes refc binary
  payloads, so a table holding megabytes of them reports less than one
  holding kilobytes of short ones.
  """

  use ExUnit.Case, async: false

  alias Ixway.Shape.Cache

  @no_limits %{ttl_ms: :timer.minutes(30), max_entries: 50_000, max_bytes: 1_000_000_000}

  setup do
    Cache.clear()
    on_exit(&Cache.clear/0)
    :ok
  end

  test "bytes/0 counts the payload a shaped verdict holds" do
    assert Cache.bytes() == 0

    Cache.put({:verdict, <<1>>, 0}, {:shaped, :json_array, :binary.copy("x", 100_000)})

    assert Cache.bytes() >= 100_000
    assert Cache.size() == 1
  end

  test "an atom verdict costs the entry overhead and nothing more" do
    Cache.put({:detect, <<2>>}, :log)

    assert Cache.bytes() > 0
    assert Cache.bytes() < 1_000
  end

  test "ETS's own memory figure is not the instrument — this is why bytes/0 exists" do
    Cache.put({:verdict, <<3>>, 0}, {:shaped, :json_array, :binary.copy("x", 1_000_000)})

    ets_bytes = :ets.info(:ixway_shape_cache, :memory) * :erlang.system_info(:wordsize)

    assert Cache.bytes() > 1_000_000
    assert ets_bytes < 1_000_000, "if ETS started counting refc binaries, simplify bytes/0"
  end

  test "a table over the byte cap is emptied, whatever its entry count" do
    payload = :binary.copy("x", 50_000)
    for i <- 1..4, do: Cache.put({:verdict, <<i>>, 0}, {:shaped, :json_array, payload})

    assert Cache.size() == 4
    assert Cache.bytes() > 150_000

    Cache.sweep(%{@no_limits | max_bytes: 150_000})

    assert Cache.size() == 0
    assert Cache.bytes() == 0
  end

  test "a table under both caps keeps its entries" do
    Cache.put({:detect, <<5>>}, :text)

    Cache.sweep(@no_limits)

    assert Cache.size() == 1
  end

  test "the TTL sweep still expires an aged row" do
    # The row grew a fourth element for the byte accounting. A match spec
    # left at three elements does not raise — it matches nothing, so the TTL
    # silently stops working and the memo only ever grows. A negative TTL
    # puts the cutoff in the future without sleeping.
    Cache.put({:detect, <<6>>}, :text)
    assert Cache.size() == 1

    Cache.sweep(%{@no_limits | ttl_ms: -1_000})

    assert Cache.size() == 0
  end

  test "the sweep recounts, so a key written twice stops over-stating the total" do
    # put/2 only ever adds to the counter, which makes the cap fire early
    # rather than late between passes; the pass corrects it exactly.
    payload = :binary.copy("x", 40_000)
    Cache.put({:verdict, <<7>>, 0}, {:shaped, :json_array, payload})
    Cache.put({:verdict, <<7>>, 0}, {:shaped, :json_array, payload})

    assert Cache.size() == 1
    assert Cache.bytes() > 80_000

    Cache.sweep(@no_limits)

    assert Cache.size() == 1
    assert Cache.bytes() < 50_000
  end

  test "reset/0 empties it, which is how Ixway.GlobalState reaches it" do
    Cache.put({:detect, <<8>>}, :text)

    assert Cache.reset() == :ok

    assert Cache.size() == 0
    assert Cache.bytes() == 0
  end
end
