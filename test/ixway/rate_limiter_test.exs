defmodule Ixway.RateLimiterTest do
  use ExUnit.Case, async: false

  alias Ixway.RateLimiter

  test "Hammer attempts, accepted reservations and namespaces have independent counters" do
    key = {:test, make_ref()}
    now = System.system_time(:millisecond)
    window = div(now, 60_000)
    expiry = (window + 1) * 60_000

    assert {:allow, 1} = RateLimiter.hit(key, 60_000, 1)
    assert {:deny, retry} = RateLimiter.hit(key, 60_000, 1)
    assert retry in 0..60_000

    assert RateLimiter.reserve({key, :accepted}, window, expiry, 3, 2)
    refute RateLimiter.reserve({key, :accepted}, window, expiry, 3, 2)
    assert RateLimiter.count({key, :accepted}, window) == 2
    assert RateLimiter.reserve({key, :accepted}, window, expiry, 3)
    assert RateLimiter.count({key, :accepted}, window) == 3
    assert RateLimiter.count(key, window) == 2
  end

  test "concurrent first-touch reservations never lose increments or consume refused work" do
    key = {:cold, make_ref()}
    expiry = System.system_time(:millisecond) + 60_000

    results =
      1..256
      |> Task.async_stream(fn _ -> RateLimiter.reserve(key, 1, expiry, 64) end,
        max_concurrency: 64,
        ordered: false
      )
      |> Enum.map(fn {:ok, allowed} -> allowed end)

    assert Enum.count(results, & &1) == 64
    assert RateLimiter.count(key, 1) == 64
  end

  test "upward reconciliation preserves concurrent increments and is idempotent" do
    key = {:floor, make_ref()}
    expiry = System.system_time(:millisecond) + 60_000
    RateLimiter.add(key, 1, expiry, 1_000)

    1..128
    |> Task.async_stream(
      fn _ ->
        RateLimiter.raise_floor(key, 1, expiry, 1_000)
        RateLimiter.add(key, 1, expiry, 1)
      end,
      max_concurrency: 32
    )
    |> Stream.run()

    assert RateLimiter.count(key, 1) == 1_128
    assert :ok = RateLimiter.raise_floor(key, 1, expiry, 2_000)
    assert :ok = RateLimiter.raise_floor(key, 1, expiry, 2_000)
    assert RateLimiter.count(key, 1) == 2_000
  end

  test "expiry and cached denials never delete an active or future window" do
    key = {:expiry, make_ref()}
    now = System.system_time(:millisecond)
    RateLimiter.add(key, 1, now - 1, 1)
    RateLimiter.add(key, 2, now + 60_000, 2)
    RateLimiter.block_until(key, now + 60_000)
    assert RateLimiter.blocked?(key, now)
    refute RateLimiter.blocked?(key, now + 60_000)
    owner = :ets.info(RateLimiter.table(), :owner)
    RateLimiter.clean(:sys.get_state(owner))
    assert RateLimiter.count(key, 1) == 0
    assert RateLimiter.count(key, 2) == 2
  end
end
