defmodule Ixway.Observe.TailDigestTest do
  @moduledoc """
  The firehose coalescer's contract: many raw events in, one digest out.

  Each test starts its **own unnamed server** publishing to a topic only that
  test subscribes to. The instances still subscribe to the real raw topics —
  that wiring is half the contract — so broadcasts here also reach the
  application's global TailDigest. That is harmless (its digests go to the
  real digest topic, which nothing in this module subscribes to) but is why
  this module cannot be async: a concurrently running LiveView test subscribed
  to the global digest topic would receive this module's traffic.

  `async: false` turned out to be necessary and **not sufficient**, which is
  what the `on_exit` drain in `setup` is for. The leak is not concurrency, it
  is latency: the global server buffers this module's raw events and flushes
  them on its own 250ms timer, so a LiveView mounted by the *next* sync module
  inside that window receives them. It crashed rather than merely miscounting,
  because the fixtures below are minimal by design and the pages read fields
  they do not carry — first `:session_id`, then `:requested_at`, depending on
  which fixture landed. Draining while nothing is subscribed sends the residue
  nowhere.
  """

  use ExUnit.Case, async: false

  alias Ixway.Gateway.InFlight
  alias Ixway.Observe
  alias Ixway.Observe.TailDigest

  # Short enough that timer-driven tests stay fast, long enough that a burst
  # of broadcasts lands inside one interval.
  @flush_ms 40

  # Drains the *application's* digest after every test, so this module's raw
  # broadcasts cannot still be buffered when the next module mounts a
  # LiveView. Ordering is safe: the broadcasts are sends from this process
  # into that server's mailbox, so the shim's `call` serializes behind them.
  setup do
    Ixway.GlobalState.drain_on_exit()
  end

  defp start_digest(context, opts \\ []) do
    topic = "tail-digest-test:#{context.test}"
    :ok = Phoenix.PubSub.subscribe(Ixway.PubSub, topic)

    pid =
      start_supervised!({TailDigest, [name: nil, flush_ms: @flush_ms, publish_to: topic] ++ opts})

    pid
  end

  # Payloads are opaque to the digest server — it batches and republishes
  # without reading past the tuple tag — so minimal shapes are enough here,
  # and deterministic ones let digests be compared whole.
  defp row(id), do: %{id: id, requested_model: "m", session_id: nil}
  defp entry(id), do: %{request_id: id, backend_id: "b"}

  # The raw broadcasts are dispatched to the digest server's mailbox from this
  # process, so once these return the events are queued; the flush call then
  # serializes behind them.
  defp broadcast_row(id),
    do: Phoenix.PubSub.broadcast(Ixway.PubSub, Observe.tail_topic(), {:gateway_request, row(id)})

  defp broadcast_started(id),
    do: Phoenix.PubSub.broadcast(Ixway.PubSub, InFlight.topic(), {:request_started, entry(id)})

  defp broadcast_closed(id),
    do: Phoenix.PubSub.broadcast(Ixway.PubSub, InFlight.topic(), {:request_closed, entry(id)})

  test "coalesces a burst from both raw topics into one digest, in arrival order", context do
    pid = start_digest(context)

    broadcast_started("a")
    broadcast_row("b")
    broadcast_row("c")
    broadcast_closed("a")

    :ok = TailDigest.flush(pid)

    assert_receive {:tail_digest, digest}
    assert [%{id: "b"}, %{id: "c"}] = digest.rows
    assert [%{request_id: "a"}] = digest.started
    assert [%{request_id: "a"}] = digest.closed
    assert digest.dropped == 0

    # One digest for the whole burst, not one per event.
    refute_receive {:tail_digest, _digest}, @flush_ms * 2
  end

  test "the first event after idle arms a timer that publishes on its own", context do
    start_digest(context)

    broadcast_row("timed")

    # No flush call: the one-shot timer is the publisher.
    assert_receive {:tail_digest, %{rows: [%{id: "timed"}]}}, @flush_ms * 25
  end

  test "idle means silent: no timer ticks and no empty digests", context do
    pid = start_digest(context)

    # Nothing buffered, so even an explicit flush publishes nothing.
    :ok = TailDigest.flush(pid)

    refute_receive {:tail_digest, _digest}, @flush_ms * 3
  end

  test "each interval is its own digest", context do
    pid = start_digest(context)

    broadcast_row("first")
    :ok = TailDigest.flush(pid)
    assert_receive {:tail_digest, %{rows: [%{id: "first"}]}}

    broadcast_row("second")
    :ok = TailDigest.flush(pid)

    # The second digest carries only the second interval's events — a buffer
    # that failed to clear would re-deliver "first" here.
    assert_receive {:tail_digest, %{rows: rows}}
    assert [%{id: "second"}] = rows
  end

  test "over the cap, events are dropped and the digest says how many", context do
    pid = start_digest(context, max_events: 2)

    broadcast_row("kept-1")
    broadcast_started("kept-2")
    broadcast_row("elided-1")
    broadcast_closed("elided-2")

    :ok = TailDigest.flush(pid)

    assert_receive {:tail_digest, digest}
    assert [%{id: "kept-1"}] = digest.rows
    assert [%{request_id: "kept-2"}] = digest.started
    assert digest.closed == []
    assert digest.dropped == 2

    # The next interval starts with a clean buffer and a zeroed counter.
    broadcast_row("after")
    :ok = TailDigest.flush(pid)

    assert_receive {:tail_digest, %{rows: [%{id: "after"}], dropped: 0}}
  end

  test "digest/2 splits tagged events per kind, preserving arrival order" do
    events = [
      {:started, entry("a")},
      {:row, row("b")},
      {:closed, "a"},
      {:row, row("c")}
    ]

    assert TailDigest.digest(events, 3) == %{
             rows: [row("b"), row("c")],
             started: [entry("a")],
             closed: ["a"],
             dropped: 3
           }
  end
end
