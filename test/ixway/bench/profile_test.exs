defmodule Ixway.Bench.ProfileTest do
  # Pure sampling plus one loopback stub on an ephemeral port — safe async.
  use ExUnit.Case, async: true

  alias Ixway.Bench.{Profile, StubProvider}

  @quantiles %{p50: 20, p90: 120, p99: 900}

  describe "the quantile function" do
    test "returns the configured percentiles exactly at their own probabilities" do
      # The whole point of declaring a distribution by p50/p90/p99 is that
      # those numbers come back out. A sampler whose quantile function
      # disagrees with its own configuration advertises a distribution it
      # does not produce.
      assert Profile.quantile(@quantiles, 0.5) == 20.0
      assert Profile.quantile(@quantiles, 0.9) == 120.0
      assert Profile.quantile(@quantiles, 0.99) == 900.0
    end

    test "interpolates between anchors and is monotonic" do
      between = Profile.quantile(@quantiles, 0.7)
      assert between > 20.0 and between < 120.0

      samples = for u <- Enum.map(0..100, &(&1 / 100)), do: Profile.quantile(@quantiles, u)
      assert samples == Enum.sort(samples)
    end

    test "is flat below the median unless a floor is declared" do
      assert Profile.quantile(@quantiles, 0.1) == 20.0
      assert Profile.quantile(Map.put(@quantiles, :min, 0), 0.25) == 10.0
    end

    test "a flat configuration is a constant, not a spread" do
      flat = %{p50: 10, p90: 10, p99: 10}
      for u <- [0.0, 0.2, 0.5, 0.75, 0.95, 0.999], do: assert(Profile.quantile(flat, u) == 10.0)
    end
  end

  describe "sampling" do
    test "reproduces the configured percentiles across many draws" do
      profile = Profile.new(latency: @quantiles, seed: 1234)
      draws = for _ <- 1..20_000, do: Profile.plan(profile).delay_ms
      sorted = Enum.sort(draws)

      # Tolerances are wide enough for sampling noise and narrow enough that
      # a sampler drawing from the wrong distribution fails: uniform[0,900]
      # would put p50 near 450, and a flat p50 would put p90 at 20.
      assert_in_delta percentile(sorted, 0.5), 20, 2
      assert_in_delta percentile(sorted, 0.9), 120, 12
      assert_in_delta percentile(sorted, 0.99), 900, 120
    end

    test "is deterministic in the seed and advances per draw" do
      first = Profile.new(latency: @quantiles, seed: 99)
      second = Profile.new(latency: @quantiles, seed: 99)
      other = Profile.new(latency: @quantiles, seed: 100)

      series = fn profile -> for _ <- 1..25, do: Profile.plan(profile).delay_ms end

      a = series.(first)
      assert a == series.(second)
      refute a == series.(other)
      # Not one value repeated 25 times — the ordinal really advances.
      assert length(Enum.uniq(a)) > 1
    end

    test "counts its draws" do
      profile = Profile.new(seed: 7)
      assert Profile.draws(profile) == 0
      for _ <- 1..3, do: Profile.plan(profile)
      assert Profile.draws(profile) == 3
    end

    test "injects failures at the configured rate" do
      profile = Profile.new(failure_rate: 0.05, seed: 42)
      failures = Enum.count(1..20_000, fn _ -> Profile.plan(profile).failure != nil end)
      assert_in_delta failures / 20_000, 0.05, 0.01
    end

    test "a zero failure rate never fails and a rate of one always does" do
      never = Profile.new(failure_rate: 0.0, seed: 3)
      always = Profile.new(failure_rate: 1.0, failure_scenario: "error-400", seed: 3)

      assert Enum.all?(1..500, fn _ -> Profile.plan(never).failure == nil end)
      assert Enum.all?(1..500, fn _ -> Profile.plan(always).failure == "error-400" end)
    end

    test "no profile is a plan that does nothing" do
      assert Profile.plan(nil) == %{delay_ms: 0, chunk_delay_ms: 0, failure: nil}
    end
  end

  describe "modulation" do
    setup do
      # An injectable clock is why a 60s ramp is testable in microseconds.
      clock = :counters.new(1, [])
      {:ok, clock: clock, read: fn -> :counters.get(clock, 1) end}
    end

    test "a ramp interpolates from 1x to the target and holds", %{clock: clock, read: read} do
      profile =
        Profile.new(
          latency: %{p50: 10, p90: 10, p99: 10},
          modulation: {:ramp, %{over_ms: 1_000, to: 11.0}},
          clock: read
        )

      assert Profile.modulation_factor(profile) == 1.0
      :counters.add(clock, 1, 500)
      assert_in_delta Profile.modulation_factor(profile), 6.0, 0.001
      :counters.add(clock, 1, 500)
      assert Profile.modulation_factor(profile) == 11.0
      :counters.add(clock, 1, 5_000)
      assert Profile.modulation_factor(profile) == 11.0

      assert Profile.plan(profile).delay_ms == 110
    end

    test "a step is 1x until its moment", %{clock: clock, read: read} do
      profile =
        Profile.new(modulation: {:step, %{at_ms: 100, to: 4.0}}, clock: read)

      assert Profile.modulation_factor(profile) == 1.0
      :counters.add(clock, 1, 99)
      assert Profile.modulation_factor(profile) == 1.0
      :counters.add(clock, 1, 1)
      assert Profile.modulation_factor(profile) == 4.0
    end

    test "a spike is periodic", %{clock: clock, read: read} do
      profile =
        Profile.new(modulation: {:spike, %{every_ms: 100, for_ms: 20, to: 9.0}}, clock: read)

      assert Profile.modulation_factor(profile) == 9.0
      :counters.add(clock, 1, 20)
      assert Profile.modulation_factor(profile) == 1.0
      :counters.add(clock, 1, 80)
      assert Profile.modulation_factor(profile) == 9.0
      :counters.add(clock, 1, 50)
      assert Profile.modulation_factor(profile) == 1.0
    end
  end

  describe "presets" do
    test "every named preset builds" do
      for name <- Profile.preset_names(), do: assert(%Profile{} = Profile.preset(name))
    end

    test "an unknown preset raises rather than silently behaving perfectly" do
      assert_raise ArgumentError, ~r/unknown bench profile/, fn -> Profile.preset(:nope) end
    end

    test "overrides win over the preset's own settings" do
      profile = Profile.preset(:flaky, failure_rate: 0.0)
      assert profile.failure_rate == 0.0
      assert profile.latency != nil
    end

    test "describe/1 renders a manifest-shaped summary" do
      described = Profile.describe(Profile.preset(:degrading, seed: 5))

      assert described["kind"] == "profile"
      assert described["latency_ms"]["p50"] == 20
      assert described["modulation"]["kind"] == "ramp"
      assert described["seed"] == 5
      assert Profile.describe(nil) == %{"kind" => "none"}
    end
  end

  describe "the stub provider under a profile" do
    test "waits the sampled latency before answering" do
      url = StubProvider.start(profile: Profile.new(latency: %{p50: 60, p90: 60, p99: 60}))

      {elapsed_us, status} = :timer.tc(fn -> post(url).status end)

      assert status == 200
      assert elapsed_us >= 60_000
    end

    test "answers the injected failure scenario instead of the happy path" do
      url =
        StubProvider.start(
          always: "happy-json",
          profile: Profile.new(failure_rate: 1.0, failure_scenario: "error-529")
        )

      assert post(url).status == 529
    end

    test "puts chunk n on the wire at n × delay, however long the writes take" do
      # Deadline scheduling's guarantee, asserted on a simulated clock rather
      # than a stopwatch. It cannot be read off the wall clock: the two
      # strategies differ by the per-chunk write cost, tens of microseconds
      # against a millisecond interval, which is well inside the noise of a
      # loaded box — a ceiling on total elapsed time looked discriminating
      # and was really just "didn't blow up", and it flaked twice in the
      # async phase of a full-suite run. Driving `pacing_wait_ms/4` with a
      # virtual clock puts the write cost anywhere we like instead.
      #
      # 100 chunks at a 5ms interval, each write costing 3ms: every chunk
      # leaves exactly on its own deadline, because the write comes out of
      # the next chunk's slack. Sleeping 5ms *after* each write would put
      # chunk n at n × 8ms, drifting 300ms clear of the schedule by the end.
      assert send_times(chunks: 100, delay_ms: 5, write_cost_ms: 3) ==
               Enum.map(1..100, &(&1 * 5))

      # And when a write costs more than the interval the schedule is
      # unmeetable, so the pacer stops sleeping altogether rather than
      # adding delay on top of the overrun: the stream degrades to "as fast
      # as the writes allow", not to 4 × (5 + 7).
      assert send_times(chunks: 4, delay_ms: 5, write_cost_ms: 7) == [5, 12, 19, 26]
    end

    test "paces a live stream to the sampled chunk latency" do
      chunks = length(StubProvider.bench_stream_chunks())

      url =
        StubProvider.start(
          always: "bench-stream",
          profile: Profile.new(chunk_latency: %{p50: 2, p90: 2, p99: 2})
        )

      {elapsed_us, response} = :timer.tc(fn -> post(url) end)
      scheduled_ms = chunks * 2

      assert response.status == 200

      # Pacing reached the wire, not just the arithmetic above. A floor and
      # only a floor: without pacing this stream returns in single-digit
      # milliseconds, and contention can only push the measurement up, never
      # under the schedule the stub slept out. `post/1`'s receive timeout is
      # the runaway guard, so there is no ceiling here to flake.
      assert elapsed_us / 1000 >= scheduled_ms * 0.9
    end

    test "leaves the stub instant when no profile is configured" do
      # "Instant" is a property of the draw, not of the machine: with no
      # profile the stub plans no latency, no chunk pacing and no failure,
      # which makes both of its sleep paths unreachable. The wall clock this
      # used to assert on measured contention instead — 1.0s against a 0.4s
      # budget during the async phase of a full run — and would go on failing
      # for a stub that is behaving perfectly.
      url = StubProvider.start(always: "bench-stream", notify: self())

      response = post(url)

      assert response.status == 200
      assert_receive {:stub_hit, "bench-stream", %{plan: plan}}
      assert plan == %{delay_ms: 0, chunk_delay_ms: 0, failure: nil}
    end

    test "the explicit judge model overrides forced bench-stream and nothing else does" do
      counter = :counters.new(1, [])

      url =
        StubProvider.start(
          always: "bench-stream",
          judge_model: "claude-bench-judge",
          judge_delay_ms: 0,
          judge_counter: counter
        )

      judge =
        Req.post!(url <> "/v1/messages",
          json: %{"model" => "claude-bench-judge", "stream" => false, "messages" => []},
          retry: false
        )

      assert judge.status == 200
      assert %{"content" => [%{"text" => forecast}]} = judge.body
      assert %{"p_solve" => 0.9} = Jason.decode!(forecast)
      assert :counters.get(counter, 1) == 1

      ordinary = post(url)
      assert ordinary.status == 200
      assert Req.Response.get_header(ordinary, "content-type") == ["text/event-stream"]
      assert :counters.get(counter, 1) == 1
    end
  end

  # Replays the pacing loop of `write_chunks_paced/3` on a virtual clock that
  # starts at 0 and advances by `write_cost_ms` per chunk, returning the
  # moment each chunk goes out.
  defp send_times(opts) do
    chunks = Keyword.fetch!(opts, :chunks)
    delay_ms = Keyword.fetch!(opts, :delay_ms)
    write_cost_ms = Keyword.fetch!(opts, :write_cost_ms)

    {times, _now} =
      Enum.map_reduce(1..chunks, 0, fn nth, now ->
        sent_at = now + StubProvider.pacing_wait_ms(0, now, nth, delay_ms)
        {sent_at, sent_at + write_cost_ms}
      end)

    times
  end

  defp post(url) do
    Req.post!(url <> "/v1/messages",
      json: %{"model" => "claude-bench", "stream" => true, "messages" => []},
      retry: false,
      receive_timeout: 30_000
    )
  end

  defp percentile(sorted, q) do
    Enum.at(sorted, min(round(length(sorted) * q), length(sorted) - 1))
  end
end
