defmodule Ixway.Bench.SustainedTest do
  # Measures the OS process's RSS, so it must not run beside anything else
  # allocating hard.
  use ExUnit.Case, async: false

  alias Ixway.Bench.{Budget, Profile, RssFixture, StubProvider, Sustained}

  @body Jason.encode!(%{
          "model" => "claude-bench",
          "stream" => true,
          "messages" => [%{"role" => "user", "content" => "bench"}]
        })

  defp lane(url, opts) do
    Sustained.run(
      Keyword.merge(
        [
          url: url <> "/v1/messages",
          headers: [{"content-type", "application/json"}],
          body: @body,
          rps: 50,
          duration_ms: 1_000
        ],
        opts
      )
    )
  end

  test "the dedicated generator sleeps before its final window and yields until the original deadline" do
    deadline = 100_000

    for {remaining_us, expected_sleep} <- [{10_000, 8}, {3_000, 1}, {2_999, nil}, {0, nil}] do
      ticks = make_ref()
      send(self(), {ticks, deadline - remaining_us})
      if remaining_us > 0, do: send(self(), {ticks, deadline - 1})
      send(self(), {ticks, deadline})

      now = fn ->
        assert_received {^ticks, value}
        value
      end

      :ok = Sustained.wait_on_dedicated_cpu(deadline, now, &send(self(), {:sleep, &1}))
      if expected_sleep, do: assert_received({:sleep, ^expected_sleep})
      refute_received {:sleep, _}
      refute_received {^ticks, _}
    end
  end

  # Share the real 50-request HTTP lane across the clean-report checks and
  # the opt-in host timing qualification. The controlled clock uses this stub too.
  setup_all do
    url = StubProvider.start(always: "bench-stream")
    {:ok, url: url, report: RssFixture.isolated_clean()}
  end

  @tag :regression
  @tag skip: :os.type() != {:unix, :linux} or is_nil(System.find_executable("taskset"))
  test "Mix test boot preserves and applies the benchmark launcher CPU", %{url: url} do
    {allowed, _schedulers} = Sustained.generator_affinity()
    [cpu | _] = String.split(allowed, ~r/[,-]/, parts: 2)

    script = """
    [url, body, cpu] = System.argv()
    ^cpu = System.fetch_env!("MIX_BENCH_GENERATOR_CPU")
    nil = System.get_env("IXWAY_BENCH_GENERATOR_CPU")

    %{"succeeded" => 1} =
      Ixway.Bench.Sustained.run_isolated(
        url: url,
        headers: [{"content-type", "application/json"}],
        body: body,
        rps: 1,
        duration_ms: 1
      )
    """

    args =
      ["--erl", "+S 2:2" | ~w(-S mix run --no-start --no-compile --no-deps-check -e)] ++
        [script, "--", url <> "/v1/messages", @body, cpu]

    {output, status} =
      System.cmd("elixir", args,
        env: [{"MIX_BENCH_GENERATOR_CPU", cpu}, {"IXWAY_BENCH_GENERATOR_CPU", cpu}],
        stderr_to_stdout: true
      )

    assert status == 0, output
    assert output =~ "Benchmark launcher verified: CPU #{cpu}, 1 online scheduler"
  end

  describe "a clean run" do
    test "offers the configured rate and reports what it achieved", %{report: report} do
      assert report["offered_rps"] == 50
      assert report["requests"] == 50
      assert report["succeeded"] == 50
      assert report["success_rate"] == 1.0
      assert report["failure_rate"] == 0.0
      assert report["failures"] == %{}
      assert report["achieved_rps"] > 25
    end

    @tag :benchmark
    test "audits its own arrival schedule", %{report: report} do
      # If the launcher cannot keep to its own schedule the offered rate was
      # not the rate, and every rate-derived number is fiction. 20ms is the
      # inter-arrival interval at 50rps; slipping a whole interval would mean
      # the harness, not the gateway, set the pace.
      assert report["schedule_slip_ms"]["max"] < 20
    end

    @tag :regression
    test "reports a late final wakeup against its original open-loop deadline", %{url: url} do
      assert schedule_slip(url, [3_500, -750, 10_000, 7_125, 65_375]) == %{
               "p50" => 7.125,
               "max" => 65.375,
               "max_launcher_slip_ms" => 65.375,
               "missed_intervals" => 3,
               "late_requests" => 1,
               "worst_arrival" => 5,
               "worst_arrival_launcher_ms" => 65.375,
               "worst_arrival_dispatch_ms" => 0.0
             }

      # The first launch is on time and later waits return slightly early.
      on_time = schedule_slip(url, [0, -750, -500])
      assert on_time["p50"] == 0.0
      assert on_time["max"] == 0.0
      assert on_time["late_requests"] == 0
    end

    test "measures RSS from the operating system, not from the BEAM's own books", %{
      report: report
    } do
      # nil here is a gate failure by design (`Budget.exceeded?/2`), so a box
      # where this cannot be read must fail loudly rather than pass quietly.
      assert is_float(report["peak_rss_mb"])
      assert report["peak_rss_mb"] > 0
      assert report["baseline_rss_mb"] > 0

      # Deliberately *not* `peak >= baseline`. That looks like an invariant and
      # is not one: the baseline is a single read taken before the sampler
      # starts, and RSS can fall between the two — the OS reclaims pages and
      # the allocator returns memory whether or not this lane is running. It
      # failed at 389.4 against 392.4. `rss_growth_mb` clamps at zero for the
      # same reason, and that clamp is what is worth asserting.
      assert report["rss_growth_mb"] >= 0.0
      # Reported beside RSS, never instead of it: the BEAM's number cannot
      # see allocator fragmentation or driver memory.
      assert report["peak_beam_mb"] > 0
    end

    test "reports latency percentiles and the stream shape it measured", %{report: report} do
      assert report["ttft_ms"]["p50"] > 0
      assert report["ttft_ms"]["p99"] >= report["ttft_ms"]["p50"]
      assert report["chunks_per_stream"] == length(StubProvider.bench_stream_chunks())
    end

    test "passes the committed sustained gates", %{report: report} do
      report = %{"sustained" => report}
      {:ok, ceilings} = Budget.ceilings("local")

      sustained = Map.take(ceilings, ~w(sustained_failure_rate sustained_rss_growth_mb))
      assert {:ok, _results} = Budget.check(report, sustained)
    end
  end

  defp schedule_slip(url, wake_offsets_us) do
    clock = make_ref()
    now_us = fn -> Process.get(clock, 0) end

    for {offset_us, index} <- Enum.with_index(wake_offsets_us) do
      send(self(), {:arrival, index * 20_000, offset_us})
    end

    wait_until = fn deadline_us ->
      assert_received {:arrival, expected_deadline_us, wake_offset_us}
      assert deadline_us == expected_deadline_us
      Process.put(clock, deadline_us + wake_offset_us)
      :ok
    end

    report =
      lane(url, duration_ms: 20 * length(wake_offsets_us), pacing_clock: {now_us, wait_until})

    refute_received {:arrival, _, _}
    assert report["succeeded"] == length(wake_offsets_us)
    report["schedule_slip_ms"]
  end

  describe "a misbehaving backend" do
    test "counts injected upstream failures against the success rate" do
      profile = Profile.new(failure_rate: 1.0, failure_scenario: "error-529")
      url = StubProvider.start(always: "bench-stream", profile: profile)

      report = lane(url, rps: 20, duration_ms: 500, profile: profile)

      assert report["success_rate"] == 0.0
      assert report["failures"] == %{"http_529" => report["requests"]}
      assert report["stub_profile"]["failure_rate"] == 1.0
    end

    test "labels a transport failure by its reason, not by the harness's own bug" do
      # `Finch.stream_while/5` returns `{:error, exception, partial_acc}` — a
      # three-tuple. Matching `{:error, reason}` compiles, never matches, and
      # drops every transport failure into the catch-all rescue, where it is
      # counted correctly and labelled `CaseClauseError`. The success-rate
      # gate still fires; the operator reading the failure histogram learns
      # nothing. Dialyzer caught it, this pins it.
      report = lane("http://127.0.0.1:1", rps: 5, duration_ms: 200)

      assert report["success_rate"] == 0.0
      assert [{reason, _count}] = Map.to_list(report["failures"])
      assert reason =~ "TransportError"
      refute reason =~ "CaseClauseError"
    end

    @tag :regression
    test "keeps the exception's message, not just its module name, for a failure with no :reason field" do
      # Regression guard: `reason_label/1` used to drop straight to the
      # module name for any exception without a `:reason` field (Mint's
      # transport errors have one; most don't) — found chasing a capacity
      # ramp whose failure histogram said only "RuntimeError" at every step
      # once it appeared, with nothing to distinguish a gateway defect from
      # a bench-harness one. `KeyError` (no `:url` key here) reproduces the
      # same shape without needing a server to be reachable at all.
      report =
        Sustained.run(
          headers: [{"content-type", "application/json"}],
          body: @body,
          rps: 5,
          duration_ms: 200
        )

      assert report["success_rate"] == 0.0
      assert [{reason, _count}] = Map.to_list(report["failures"])
      assert reason =~ "KeyError"
      assert reason =~ "url"
    end

    test "records the backend's configured behaviour in the report" do
      profile = Profile.preset(:healthy)
      url = StubProvider.start(always: "bench-stream", profile: profile)
      report = lane(url, rps: 20, duration_ms: 500, profile: profile)

      # A latency number with no record of what the backend was doing is not
      # a measurement anyone can re-run.
      assert report["stub_profile"]["kind"] == "profile"
      assert report["stub_profile"]["latency_ms"]["p50"] == 8
    end
  end

  describe "the gate can fail" do
    test "a per-request leak shows up as RSS growth and breaches the growth ceiling" do
      # The permanent guard that a gate must be able to fail: it stops the
      # gate quietly un-wiring itself later.
      # A fresh OS process keeps the preceding suite's allocator high-water
      # mark from absorbing the seed without growing RSS. The actual bench
      # lane, leak seed, OS measurement and 15 MiB gate remain unchanged.
      %{
        clean: clean,
        leaky: leaky,
        retained_entries: retained_entries,
        retained_bytes: retained_bytes,
        os_pid: os_pid
      } =
        RssFixture.isolated_pair()

      refute os_pid == System.pid()

      for report <- [clean, leaky] do
        assert report["requests"] == 80
        assert report["succeeded"] == 80
        assert report["success_rate"] == 1.0
      end

      assert retained_entries == 80
      assert retained_bytes == 80 * 1_048_576

      assert leaky["rss_growth_mb"] > clean["rss_growth_mb"] + 15,
             "leaky growth #{leaky["rss_growth_mb"]}MB vs clean #{clean["rss_growth_mb"]}MB"

      assert {:error, [%{metric: "sustained_rss_growth_mb", ok?: false}]} =
               Budget.check(%{"sustained" => leaky}, %{"sustained_rss_growth_mb" => 15.0})

      assert {:ok, _results} =
               Budget.check(%{"sustained" => clean}, %{"sustained_rss_growth_mb" => 15.0})
    end
  end
end
