defmodule Ixway.Gateway.WaitEstimateTest do
  @moduledoc """
  The serialized-backend wait estimator: how long a request would wait
  before this backend starts on it, summed from the remaining time of what is
  already in flight.

  The behaviour that matters most is the refusal to guess. An estimate with no
  history behind it would appear in the routing trace as an authoritative
  number, and act on the router either by diverting traffic off a backend that
  was fine or holding it on one that was not.
  """

  use ExUnit.Case, async: false

  alias Ixway.Gateway.{InFlight, WaitEstimate}

  setup do
    Ixway.GlobalState.isolate()
    WaitEstimate.reset()
    on_exit(fn -> WaitEstimate.reset() end)
    :ok
  end

  test "a backend with no history reports unknown, not zero" do
    assert WaitEstimate.mean_duration_ms("cold") == :unknown
    assert WaitEstimate.predict_ms("cold") == :unknown
  end

  test "a couple of samples is still not enough to route on" do
    WaitEstimate.observe("warming", 1_000)
    WaitEstimate.observe("warming", 1_000)

    # Two samples on a 12B model could be one cache hit and one cold start.
    assert WaitEstimate.mean_duration_ms("warming") == :unknown
  end

  test "the mean tracks recent durations rather than averaging all history" do
    for _ <- 1..5, do: WaitEstimate.observe("b", 1_000)
    settled = WaitEstimate.mean_duration_ms("b")
    assert_in_delta settled, 1_000, 50

    # A model swap, or a cache going cold. A cumulative average would take
    # dozens of samples to catch up; the objection to cached constants is
    # that they are wrong by multiples under changing load.
    for _ <- 1..5, do: WaitEstimate.observe("b", 5_000)
    assert WaitEstimate.mean_duration_ms("b") > settled * 2
  end

  test "an idle backend predicts no wait" do
    for _ <- 1..5, do: WaitEstimate.observe("idle", 1_000)

    assert WaitEstimate.predict_ms("idle") == 0
  end

  test "predicted wait sums the remaining time of in-flight requests" do
    for _ <- 1..5, do: WaitEstimate.observe("busy", 1_000)

    InFlight.checkout("busy")
    InFlight.checkout("busy")

    # Two requests just started, each with roughly a full mean duration left.
    predicted = WaitEstimate.predict_ms("busy")
    assert predicted > 1_500
    assert predicted <= 2_000
  end

  describe "a backend deeper than the exact bound" do
    # Past `WaitEstimate.exact_depth/0` leases a per-request scan would make
    # every routing decision pay O(depth), so the estimate is read from the
    # summary the InFlight server keeps. These suspend that server so the
    # summary's timing is the test's to control, not the tick's.
    setup do
      for _ <- 1..5, do: WaitEstimate.observe("deep", 1_000)
      on_exit(fn -> resume_in_flight() end)
      :ok
    end

    test "is exact up to the bound and refuses to guess past it without a summary" do
      :sys.suspend(InFlight)

      for _ <- 1..WaitEstimate.exact_depth(), do: InFlight.checkout("deep")

      # Exact: needs no server, and each lease has about a full mean left.
      assert_about_full_means(WaitEstimate.predict_ms("deep"), WaitEstimate.exact_depth())

      # One more lease and the backend is deep. Its summary is computed by
      # the (suspended) server, so there is none yet — and `:unknown`, which
      # callers already treat as "fall back to the binary check", is the
      # honest answer rather than a scan on the request path.
      InFlight.checkout("deep")
      assert WaitEstimate.predict_ms("deep") == :unknown

      # Crossing the bound asked the server for a summary; once it has run,
      # the deep estimate is back, one full mean per young lease.
      resume_in_flight()
      _ = :sys.get_state(InFlight)
      assert_about_full_means(WaitEstimate.predict_ms("deep"), WaitEstimate.exact_depth() + 1)
    end

    test "counts arrivals since the last summary at once, so a burst cannot herd onto it" do
      for _ <- 1..(WaitEstimate.exact_depth() + 6), do: InFlight.checkout("deep")
      _ = :sys.get_state(InFlight)
      before = WaitEstimate.predict_ms("deep")
      assert is_integer(before)

      # Between ticks: ten more requests land before the server can
      # re-summarize. Each must raise the estimate by about a full mean
      # immediately, or every router reading the stale figure would pick
      # this backend for the whole interval.
      :sys.suspend(InFlight)
      for _ <- 1..10, do: InFlight.checkout("deep")

      # Half the arrivals' worth is the floor, not the expectation: the
      # summary also ages by however long this test took to get here.
      assert WaitEstimate.predict_ms("deep") >= before + 5_000
    end

    test "a stale summary reads unknown rather than a figure nobody maintains" do
      for _ <- 1..(WaitEstimate.exact_depth() + 1), do: InFlight.checkout("deep")
      _ = :sys.get_state(InFlight)
      assert is_integer(WaitEstimate.predict_ms("deep"))

      # A server that stopped summarizing — overloaded, or wedged — leaves its
      # last figure behind. Past the freshness bound that figure describes a
      # queue that no longer exists, so it must not be routed on.
      :sys.suspend(InFlight)
      too_old = System.monotonic_time(:millisecond) - WaitEstimate.summary_max_age_ms() - 1
      [summary] = :ets.lookup(WaitEstimate.summary_table(), "deep")

      :ets.insert(
        WaitEstimate.summary_table(),
        put_elem(summary, tuple_size(summary) - 1, too_old)
      )

      assert WaitEstimate.predict_ms("deep") == :unknown
    end
  end

  # Just-started leases each have about a full 1,000ms mean left. The lower
  # bound tolerates a loaded box, not a wrong formula: an estimate missing even
  # one lease's worth, or counting one twice, falls outside it.
  defp assert_about_full_means(predicted, leases) do
    assert is_integer(predicted)
    assert predicted > (leases - 1) * 1_000
    assert predicted <= leases * 1_000
  end

  # Resuming a running process is a no-op, so this is safe from `on_exit`
  # whether or not the test got as far as suspending it.
  defp resume_in_flight do
    if pid = Process.whereis(InFlight), do: :sys.resume(pid)
    :ok
  end

  test "a request already running longer than the mean predicts no remaining time" do
    for _ <- 1..5, do: WaitEstimate.observe("slow", 5)

    # Clamped at zero: one unusually long generation must not predict an
    # unbounded wait for everyone behind it.
    assert WaitEstimate.predict_ms("slow", fn "slow" -> [15] end) == 0
  end
end
