defmodule Ixway.Gateway.ClusterDeltasTest do
  @moduledoc """
  Peers learn a node's rate-limit and budget usage from coalesced deltas, not
  from one cluster-wide broadcast per request.

  The broadcast is observed by subscribing to the topics: every flush sends,
  whether this test or `KeyCache`'s own timer took the outbox, so the sum of
  what arrives is what the node admitted.
  """

  use ExUnit.Case, async: true

  alias Ixway.Gateway.{Budget, ClusterDeltas, Key, KeyCache, RateLimit}

  test "concurrent admissions reach peers as coalesced deltas, none lost to a racing flush" do
    :ok = Phoenix.PubSub.subscribe(Ixway.PubSub, ClusterDeltas.topic())
    :ok = Phoenix.PubSub.subscribe(Ixway.PubSub, RateLimit.topic())

    key = %Key{id: Ecto.UUID.generate(), rpm_limit: 100_000}
    now = DateTime.utc_now()
    window = RateLimit.window_key(now)

    # Flushing while admissions land is the race `:ets.take/2` exists for.
    flusher = Task.async(fn -> flush_until_stopped() end)

    1..2_000
    |> Task.async_stream(fn _ -> :ok = RateLimit.check_and_admit(key, now) end,
      max_concurrency: 50
    )
    |> Stream.run()

    send(flusher.pid, :stop)
    Task.await(flusher)
    ClusterDeltas.flush()

    assert rpm_announced(key.id, window, 0) == 2_000
    # The per-request broadcast this replaced.
    refute_received {RateLimit, _origin, {:rpm_delta, _key_id, _window, _count}}
  end

  test "settled tokens queue for the next flush instead of broadcasting per request" do
    :ok = Phoenix.PubSub.subscribe(Ixway.PubSub, ClusterDeltas.topic())
    :ok = Phoenix.PubSub.subscribe(Ixway.PubSub, RateLimit.topic())

    key = %Key{id: Ecto.UUID.generate(), tpm_limit: 1_000_000}
    now = DateTime.utc_now()

    RateLimit.record_usage(
      key,
      %{
        "input_tokens" => 150_070,
        "input_includes_cached" => true,
        "cache_read_tokens" => 150_000,
        "output_tokens" => 30
      },
      now
    )

    RateLimit.record_usage(key, %{"input_tokens" => 5, "output_tokens" => 5}, now)
    refute_received {RateLimit, _origin, {:tpm_delta, _key_id, _window, _tokens}}

    ClusterDeltas.flush()
    assert_receive {ClusterDeltas, _origin, {:deltas, deltas}}
    assert {:tpm, key.id, RateLimit.window_key(now), 110} in deltas
  end

  test "a peer's flushed deltas land in this node's counters" do
    key_id = Ecto.UUID.generate()
    window = RateLimit.window_key(DateTime.utc_now())
    budget_window = Budget.window_key("daily", DateTime.utc_now())

    send(
      Process.whereis(KeyCache),
      {ClusterDeltas, :peer@nowhere,
       {:deltas,
        [
          {:rpm, key_id, window, 3},
          {:tpm, key_id, window, 40},
          {:spend, key_id, budget_window, 500}
        ]}}
    )

    _ = :sys.get_state(KeyCache)

    assert RateLimit.counters(key_id, window) == %{rpm: 3, tpm: 40}
    assert Budget.spent_micro(key_id, budget_window) == 500
  end

  test "this node's own flush is not applied twice" do
    key_id = Ecto.UUID.generate()
    window = RateLimit.window_key(DateTime.utc_now())

    send(
      Process.whereis(KeyCache),
      {ClusterDeltas, node(), {:deltas, [{:rpm, key_id, window, 3}]}}
    )

    _ = :sys.get_state(KeyCache)

    assert RateLimit.counters(key_id, window) == %{rpm: 0, tpm: 0}
  end

  test "nothing queued sends nothing" do
    :ok = Phoenix.PubSub.subscribe(Ixway.PubSub, ClusterDeltas.topic())
    key_id = Ecto.UUID.generate()

    ClusterDeltas.add(:rpm, key_id, 1, 0)
    ClusterDeltas.flush()

    refute_received {ClusterDeltas, _origin, {:deltas, [{:rpm, ^key_id, _window, _count} | _]}}
  end

  defp flush_until_stopped do
    receive do
      :stop -> :ok
    after
      0 ->
        ClusterDeltas.flush()
        flush_until_stopped()
    end
  end

  # Sums this key's :rpm deltas across every flush that announced one. Other
  # async tests' keys ride the same broadcasts and are ignored.
  defp rpm_announced(key_id, window, total) do
    receive do
      {ClusterDeltas, _origin, {:deltas, deltas}} ->
        seen = for {:rpm, ^key_id, ^window, count} <- deltas, reduce: 0, do: (sum -> sum + count)
        rpm_announced(key_id, window, total + seen)
    after
      200 -> total
    end
  end
end
