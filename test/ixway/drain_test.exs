defmodule Ixway.DrainTest do
  # The draining flag is node-global (`/readyz` reads it), and one test drives
  # the app's own Admission counter, which must not move under it — cannot run
  # async.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Ixway.Drain
  alias Ixway.Gateway.Admission

  setup do
    on_exit(&Drain.reset/0)
    :ok
  end

  # A stand-in for the node's in-flight count that the test moves by hand.
  defp counter(value) do
    ref = :atomics.new(1, signed: true)
    :atomics.put(ref, 1, value)
    ref
  end

  defp start_drain(opts) do
    test = self()

    defaults = [
      name: nil,
      poll_ms: 5,
      on_drain: [fn -> send(test, :drain_started) end],
      flush: fn budget ->
        send(test, {:flushed, budget})
        :ok
      end
    ]

    start_supervised!(temporary(Keyword.merge(defaults, opts)))
  end

  # Temporary, so the test supervisor does not restart a drain the test has
  # just stopped — a restart would clear the flag the test is reading.
  defp temporary(opts), do: Supervisor.child_spec({Drain, opts}, restart: :temporary)

  # Stopping blocks for as long as the drain does, so it runs beside the test.
  defp stop_async(pid), do: Task.async(fn -> GenServer.stop(pid, :shutdown, :infinity) end)

  test "stopping blocks while a request is in flight, and returns once it finishes" do
    in_flight = counter(1)
    pid = start_drain(timeout_ms: 30_000, in_flight: fn -> :atomics.get(in_flight, 1) end)

    stopping = stop_async(pid)
    assert_receive :drain_started

    # Draining, and still waiting: nothing has been flushed and the stop has
    # not returned while the request is outstanding.
    assert Drain.draining?()
    refute Task.yield(stopping, 100)
    refute_received {:flushed, _budget}

    :atomics.put(in_flight, 1, 0)

    assert Task.await(stopping) == :ok
    # Flushed after the wait, with what was left of the 30s deadline.
    assert_received {:flushed, budget}
    assert budget > 25_000
  end

  test "the deadline bounds the wait, and observations are still flushed" do
    pid = start_drain(timeout_ms: 150, in_flight: fn -> 3 end)

    log =
      capture_log(fn ->
        stopping = stop_async(pid)
        assert_receive :drain_started
        assert Task.await(stopping, 5_000) == :ok
      end)

    assert log =~ "drain deadline (150ms) passed with 3 requests in flight"
    # The deadline is spent, so the flush gets the floor rather than nothing:
    # the floor is capped by the deadline itself.
    assert_received {:flushed, 150}
  end

  test "a zero deadline is drain disabled: no wait, no hooks, no flush" do
    pid = start_drain(timeout_ms: 0, in_flight: fn -> 5 end)

    assert GenServer.stop(pid, :shutdown, 1_000) == :ok
    refute_received :drain_started
    refute_received {:flushed, _budget}
    # A stopping node is still not ready, drain or no drain.
    assert Drain.draining?()
  end

  test "a raising drain hook does not stop the drain" do
    test = self()

    pid =
      start_drain(
        timeout_ms: 1_000,
        in_flight: fn -> 0 end,
        on_drain: [fn -> raise "oban is gone" end, fn -> send(test, :second_hook) end]
      )

    capture_log(fn -> assert GenServer.stop(pid, :shutdown, 5_000) == :ok end)
    assert_received :second_hook
    assert_received {:flushed, _budget}
  end

  test "by default the drain waits on the gateway's admitted requests" do
    assert Admission.in_flight() == 0
    test = self()

    request =
      spawn_link(fn ->
        :ok = Admission.enter()
        send(test, :admitted)

        receive do
          :finish -> Admission.leave()
        end

        # Held until the test is done with it, so its exit cannot be what
        # releases the slot — `leave/0` must be.
        receive do
          :exit -> :ok
        end
      end)

    assert_receive :admitted
    pid = start_supervised!(temporary(name: nil, poll_ms: 5, timeout_ms: 30_000, on_drain: []))

    stopping = stop_async(pid)
    refute Task.yield(stopping, 100)

    send(request, :finish)
    assert Task.await(stopping, 5_000) == :ok
    send(request, :exit)
  end

  test "near the deadline it asks the requests to end in-band, then waits for them" do
    in_flight = counter(2)
    test = self()

    cut = fn reason ->
      send(test, {:cut, reason, System.monotonic_time(:millisecond)})
      # The two requests end their turns and settle.
      :atomics.put(in_flight, 1, 0)
      2
    end

    pid =
      start_drain(timeout_ms: 1_000, in_flight: fn -> :atomics.get(in_flight, 1) end, cut: cut)

    log =
      capture_log(fn ->
        started = System.monotonic_time(:millisecond)
        stopping = stop_async(pid)
        assert Task.await(stopping, 5_000) == :ok

        # A fifth of a one-second deadline before it: at ~800ms, not at the
        # deadline, so the requests have the rest of it to settle — and once
        # they have, the drain is over without waiting the deadline out.
        assert_received {:cut, :drain_deadline, cut_at}
        assert (cut_at - started) in 700..950
        assert System.monotonic_time(:millisecond) - started < 1_000
      end)

    assert log =~ "asked 2 to end in-band"
    refute log =~ "without a ledger row"
    assert_received {:flushed, _budget}
  end

  test "by default the cut reaches every process holding an admission slot" do
    test = self()

    request =
      spawn_link(fn ->
        :ok = Admission.enter()
        send(test, :admitted)

        # What a pumped request does with the message: end, settle, leave.
        receive do
          {:ixway_pump_cut, reason} ->
            send(test, {:request_cut, reason})
            Admission.leave()
        end

        receive do
          :exit -> :ok
        end
      end)

    assert_receive :admitted

    pid =
      start_supervised!(temporary(name: nil, poll_ms: 5, timeout_ms: 500, on_drain: []))

    capture_log(fn -> assert GenServer.stop(pid, :shutdown, 5_000) == :ok end)
    assert_received {:request_cut, :drain_deadline}
    assert Admission.in_flight() == 0
    send(request, :exit)
  end

  test "the child spec's shutdown outlasts the deadline and the flush" do
    spec = Drain.child_spec(timeout_ms: 25_000)
    assert spec.shutdown > 25_000 + 2_000
    assert Drain.child_spec(timeout_ms: 0).shutdown > 0
  end

  test "the application starts the drain immediately after the endpoint" do
    ids = for {id, _pid, _type, _modules} <- Supervisor.which_children(Ixway.Supervisor), do: id
    # which_children lists in reverse start order: the drain must terminate
    # before the endpoint does, so it sits directly in front of it here.
    endpoint = Enum.find_index(ids, &(&1 == IxwayWeb.Endpoint))
    assert Enum.at(ids, endpoint - 1) == Drain
  end
end
