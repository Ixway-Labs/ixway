defmodule Ixway.Shape.CacheTest do
  @moduledoc """
  The verdict memo, against the application's own running table.

  Every key here is unique to the test that made it, and `size/0` is asserted
  as a delta rather than an absolute — but a delta over a shared table is
  still shared state, so this module and every other async one that can write
  a verdict or a classification into `:ixway_shape_cache` sit in the
  `:shape_memo` group and never run at the same time.
  """

  use ExUnit.Case, async: true, group: :shape_memo

  alias Ixway.Shape.Cache

  defp key, do: {__MODULE__, make_ref()}

  test "a key nobody wrote is a miss" do
    assert Cache.get(key()) == :miss
  end

  test "a put verdict comes back as the same term, unchanged or shaped alike" do
    unchanged = key()
    shaped = key()

    assert Cache.put(unchanged, :unchanged) == :ok
    assert Cache.put(shaped, {:shaped, :test_squeeze, ~s("a b")}) == :ok

    assert Cache.get(unchanged) == {:ok, :unchanged}
    assert Cache.get(shaped) == {:ok, {:shaped, :test_squeeze, ~s("a b")}}
  end

  test "a second put under the same key replaces the verdict rather than adding one" do
    k = key()
    before = Cache.size()

    Cache.put(k, :unchanged)
    Cache.put(k, {:shaped, :test_squeeze, ~s("x")})

    assert Cache.get(k) == {:ok, {:shaped, :test_squeeze, ~s("x")}}
    # One key, one row, however many times it is written.
    assert Cache.size() - before <= 1
  end

  test "size counts every held verdict" do
    keys = for _n <- 1..3, do: key()
    before = Cache.size()

    Enum.each(keys, &Cache.put(&1, :unchanged))

    assert Cache.size() - before >= 3
  end

  test "clear empties the memo, and the next read is a miss" do
    k = key()
    Cache.put(k, :unchanged)
    assert Cache.get(k) == {:ok, :unchanged}

    assert Cache.clear() == :ok

    assert Cache.get(k) == :miss
  end
end
