defmodule Ixway.Bench.Sustained do
  @moduledoc """
  The sustained fixed-RPS lane: N seconds of open-loop arrivals against the
  gateway, gated on success rate and peak RSS.

  ## Why this lane exists

  The defect behind ADR-0015 was a scheduler that starved **only under
  sustained arrival rates** — invisible to a fixture-based test suite and to
  a paired latency bench, because neither ever keeps the system busy for
  long enough. Comparable gateway harnesses measure sustained throughput,
  success rate, and RSS, and this one measured neither. This lane is that
  lesson turned into CI.

  ## Open loop, deliberately

  Requests are launched **on a schedule**, not when the previous one
  finishes. A closed-loop harness (N workers looping) throttles itself the
  moment the system slows down, so a gateway that has begun to starve simply
  receives less traffic and looks fine — coordinated omission, and the exact
  failure mode this lane is here to catch. The schedule slip reported
  alongside the results is the harness auditing itself: if it could not keep
  up with its own arrival schedule, the offered rate was not the rate.

  The overhead task drives its disposable gateway from a separate, warmed BEAM
  and samples RSS in the gateway VM. Slip is the elapsed time from the scheduled
  arrival to the request task actually starting. A full missed interval fails
  qualification even when every request eventually succeeds.

  ## Absolute ceilings, and why

  The paired lanes gate on a ratio because a ratio cancels host speed. There
  is no paired arm here: nothing meaningful is "direct peak RSS", and running
  a second stub-only arm at the same rate would measure the two systems'
  contention with each other rather than either one. So the gates are
  absolute — a failure rate and two memory numbers — which is honest about
  what they are: coarse regression catchers, not calibrated targets.

  ## What it does not cover

  The observation pipeline is detached for the whole bench, as it is for the
  other lanes, so this lane cannot catch a starver *inside the observation
  plane* — the very defect that motivated it. `mix ixway.audit` against real
  traffic is the other half of that job, and neither substitutes for the
  other. Stated here rather than discovered later.

  """

  alias Ixway.Bench.Profile

  @default_rps 100
  @default_duration_ms 10_000
  @rss_sample_ms 200
  @dedicated_spin_us 2_000

  @type opts :: [
          url: String.t(),
          headers: [{String.t(), String.t()}],
          body: binary(),
          rps: pos_integer(),
          duration_ms: pos_integer(),
          pacing_clock: {(-> integer()), (integer() -> :ok)},
          profile: Profile.t() | nil
        ]

  @doc """
  Runs the lane and returns the report fragment that lands under
  `"sustained"` in `bench/overhead.json`.

  A supplied `:pacing_clock` provides the monotonic microsecond clock and
  absolute deadline wait in the caller. Its samples use that clock. The
  default measures the request task start and reports launcher delay separately.
  """
  @spec run(opts()) :: map()
  def run(opts), do: measure(opts, &arrivals/3)

  @doc "Run the overhead rig's load generator in a separate BEAM. RSS is sampled on the gateway."
  @spec run_isolated(opts()) :: map()
  def run_isolated(opts) do
    cpu = System.get_env("MIX_BENCH_GENERATOR_CPU")
    {:ok, peer, _node} = :peer.start_link(generator_options(cpu))

    try do
      verify_generator_affinity!(peer, cpu)
      :ok = :peer.call(peer, __MODULE__, :warm_generator, [opts], 60_000)

      measure(opts, fn total, interval, options ->
        options = Keyword.put(options, :dedicated_generator, cpu != nil)
        :peer.call(peer, __MODULE__, :arrivals, [total, interval, options], :infinity)
      end)
      |> Map.put("generator", "separate_beam")
    after
      :peer.stop(peer)
    end
  end

  defp generator_options(nil) do
    %{connection: :standard_io, args: [~c"+S", ~c"2:2", ~c"-pa" | :code.get_path()]}
  end

  # CI reserves one of the runner's CPUs for the load generator. Set affinity
  # before starting its VM so its scheduler and timer threads inherit it.
  defp generator_options(cpu) do
    unless :os.type() == {:unix, :linux}, do: raise("MIX_BENCH_GENERATOR_CPU requires Linux")

    taskset =
      System.find_executable("taskset") || raise "MIX_BENCH_GENERATOR_CPU requires taskset"

    %{
      connection: :standard_io,
      exec: {to_charlist(taskset), [~c"--cpu-list", to_charlist(cpu), ~c"erl"]},
      args: [~c"+S", ~c"1:1", ~c"-pa" | :code.get_path()]
    }
  end

  defp verify_generator_affinity!(_peer, nil), do: :ok

  defp verify_generator_affinity!(peer, cpu) do
    {effective, schedulers} = :peer.call(peer, __MODULE__, :generator_affinity, [])

    unless {effective, schedulers} == {cpu, 1} do
      raise "Benchmark launcher expected CPU #{cpu} and one online scheduler, " <>
              "got CPUs #{effective} and #{schedulers} online schedulers"
    end

    IO.puts("Benchmark launcher verified: CPU #{effective}, #{schedulers} online scheduler")
  end

  @doc false
  @spec generator_affinity() :: {String.t(), pos_integer()}
  def generator_affinity do
    status = File.read!("/proc/thread-self/status")

    case Regex.run(~r/^Cpus_allowed_list:[ \t]+(\S+)$/m, status) do
      [_, cpus] -> {cpus, System.schedulers_online()}
      nil -> raise "Linux did not report the benchmark launcher's effective CPU affinity"
    end
  end

  @doc false
  @spec warm_generator(opts :: keyword()) :: :ok
  def warm_generator(opts) do
    {:ok, _} = Application.ensure_all_started(:finch)
    {:ok, pool} = Finch.start_link(name: Ixway.Finch)
    Process.unlink(pool)
    # Dispatch the warm request through the same Task path as the measured
    # requests. A synchronous Finch call leaves Task loading inside arrival 1.
    # A supplied pacing clock belongs to the measured schedule.
    {[%{ok?: true}], [_sample], _elapsed} = arrivals(1, 1, Keyword.delete(opts, :pacing_clock))
    :ok
  end

  defp measure(opts, drive) do
    rps = Keyword.get(opts, :rps, @default_rps)
    duration_ms = Keyword.get(opts, :duration_ms, @default_duration_ms)
    total = max(div(rps * duration_ms, 1000), 1)
    interval_us = max(div(1_000_000, rps), 1)
    baseline_kb = rss_kb()
    sampler = start_sampler()

    {outcomes, slips, elapsed_us} =
      try do
        drive.(total, interval_us, opts)
      catch
        kind, reason ->
          stop_sampler(sampler)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    report(outcomes, slips, %{
      rps: rps,
      duration_ms: duration_ms,
      total: total,
      elapsed_us: elapsed_us,
      baseline_kb: baseline_kb,
      peak_kb: stop_sampler(sampler),
      profile: Keyword.get(opts, :profile)
    })
  end

  @doc false
  @spec arrivals(total :: pos_integer(), interval_us :: pos_integer(), opts :: keyword()) ::
          {[map()], [{non_neg_integer(), non_neg_integer()}], integer()}
  def arrivals(total, interval_us, opts),
    do: arrivals(total, interval_us, opts, fn _ -> attempt(opts) end)

  @doc false
  @spec arrivals(
          total :: pos_integer(),
          interval_us :: pos_integer(),
          opts :: keyword(),
          attempt :: (non_neg_integer() -> result)
        ) :: {[result], [{non_neg_integer(), non_neg_integer()}], integer()}
        when result: var
  def arrivals(total, interval_us, opts, attempt) do
    default_wait =
      if opts[:dedicated_generator], do: &wait_on_dedicated_cpu/1, else: &sleep_until/1

    {now, wait} = Keyword.get(opts, :pacing_clock, {&monotonic_us/0, default_wait})
    started = now.()

    tasks =
      Enum.map(0..(total - 1), fn nth ->
        deadline = started + nth * interval_us
        wait.(deadline)
        wake_slip = max(now.() - deadline, 0)
        # A caller-supplied clock may be process-local. Snapshot its virtual
        # timestamp in its owner. Real arrivals use the task's own start time.
        sample =
          if Keyword.has_key?(opts, :pacing_clock),
            do: {:virtual, wake_slip},
            else: {:real, deadline}

        Task.async(fn -> scheduled_attempt(sample, wake_slip, attempt, nth) end)
      end)

    {outcomes, slips} = tasks |> await() |> Enum.unzip()
    {outcomes, slips, now.() - started}
  end

  defp scheduled_attempt(sample, wake_slip, attempt, nth) do
    slip =
      case sample do
        {:virtual, delay} -> delay
        {:real, deadline} -> max(monotonic_us() - deadline, 0)
      end

    {attempt.(nth), {slip, wake_slip}}
  end

  defp monotonic_us, do: System.monotonic_time(:microsecond)

  defp await(tasks) do
    # No per-task timeout: a request that hangs must show up as a hung bench,
    # not as a silently dropped sample that improves the success rate.
    Task.await_many(tasks, :infinity)
  end

  # A pinned CPU can still be quota-limited. Sleep for whole milliseconds
  # outside the final window so the clock does not exhaust its own CPU budget.
  defp wait_on_dedicated_cpu(due_us) do
    wait_on_dedicated_cpu(due_us, &monotonic_us/0, &Process.sleep/1)
  end

  @doc false
  @spec wait_on_dedicated_cpu(
          due_us :: integer(),
          now :: (-> integer()),
          sleep :: (non_neg_integer() -> term())
        ) :: :ok
  def wait_on_dedicated_cpu(due_us, now, sleep) do
    sleep_ms = div(due_us - now.() - @dedicated_spin_us, 1_000)
    if sleep_ms > 0, do: sleep.(sleep_ms)
    yield_until(due_us, now)
  end

  defp yield_until(due_us, now) do
    if now.() < due_us do
      :erlang.yield()
      yield_until(due_us, now)
    else
      :ok
    end
  end

  defp sleep_until(due_us) do
    case due_us - System.monotonic_time(:microsecond) do
      remaining_us when remaining_us > 0 ->
        Process.sleep(div(remaining_us + 999, 1000))
        sleep_until(due_us)

      _already_due ->
        :ok
    end
  end

  defp attempt(opts) do
    url = Keyword.fetch!(opts, :url)
    headers = Keyword.fetch!(opts, :headers)
    body = Keyword.fetch!(opts, :body)

    t0 = System.monotonic_time(:microsecond)
    request = Finch.build(:post, url, headers, body)

    outcome =
      Finch.stream_while(
        request,
        Ixway.Finch,
        %{first_us: nil, chunks: 0, status: nil},
        fn
          {:status, status}, acc -> {:cont, %{acc | status: status}}
          {:headers, _headers}, acc -> {:cont, acc}
          {:trailers, _trailers}, acc -> {:cont, acc}
          {:data, _data}, acc -> {:cont, on_data(acc)}
        end,
        receive_timeout: 60_000
      )

    case outcome do
      {:ok, %{status: 200, first_us: first_us} = acc} when is_integer(first_us) ->
        %{
          ok?: true,
          ttft_us: first_us - t0,
          total_us: System.monotonic_time(:microsecond) - t0,
          chunks: acc.chunks
        }

      {:ok, %{status: status}} ->
        %{ok?: false, reason: "http_#{status}"}

      # Three-tuple, not two: `Finch.stream_while/5` hands back the partial
      # accumulator alongside the exception. Written as `{:error, reason}`
      # first, which can never match — the clause fell through to the rescue
      # below and every transport failure was labelled `CaseClauseError`
      # instead of `econnrefused`. Dialyzer caught it; the success-rate gate
      # would still have fired, with a useless reason attached.
      {:error, exception, _partial} ->
        %{ok?: false, reason: reason_label(exception)}
    end
  rescue
    exception -> %{ok?: false, reason: reason_label(exception)}
  catch
    :exit, reason -> %{ok?: false, reason: reason_label(reason)}
  end

  defp on_data(%{first_us: nil} = acc),
    do: %{acc | first_us: System.monotonic_time(:microsecond), chunks: acc.chunks + 1}

  defp on_data(acc), do: %{acc | chunks: acc.chunks + 1}

  defp reason_label(%{__struct__: module} = exception) do
    case exception do
      %{reason: reason} ->
        "#{inspect(module)}:#{inspect(reason)}"

      _other ->
        # The module name alone throws away the one thing that would say
        # *why* — found chasing a capacity-ramp failure histogram that said
        # only "RuntimeError" at every step past the rate where it first
        # appeared, with no way to tell a gateway defect from a bench-harness
        # one without re-instrumenting mid-investigation.
        "#{inspect(module)}:#{exception |> Exception.message() |> String.slice(0, 120)}"
    end
  end

  defp reason_label(reason), do: reason |> inspect() |> String.slice(0, 80)

  defp report(outcomes, samples, context) do
    {succeeded, failed} = Enum.split_with(outcomes, & &1.ok?)
    attempted = length(outcomes)
    elapsed_s = context.elapsed_us / 1_000_000

    %{
      "offered_rps" => context.rps,
      "duration_ms" => context.duration_ms,
      "requests" => attempted,
      "succeeded" => length(succeeded),
      "failed" => length(failed),
      "success_rate" => ratio(length(succeeded), attempted),
      "failure_rate" => ratio(length(failed), attempted),
      "achieved_rps" => Float.round(length(succeeded) / max(elapsed_s, 0.001), 1),
      "elapsed_ms" => Float.round(context.elapsed_us / 1000, 1),
      "ttft_ms" => percentiles(succeeded, :ttft_us),
      "total_ms" => percentiles(succeeded, :total_us),
      "chunks_per_stream" => succeeded |> Enum.map(& &1.chunks) |> median(),
      # The harness auditing its own arrival schedule: a slip comparable to
      # the inter-arrival interval means the offered rate was aspirational
      # and every rate-derived number below it should be read as such.
      "schedule_slip_ms" => schedule_slip(samples, max(div(1_000_000, context.rps), 1)),
      "baseline_rss_mb" => mb(context.baseline_kb),
      "peak_rss_mb" => mb(context.peak_kb),
      "rss_growth_mb" => growth_mb(context.baseline_kb, context.peak_kb),
      "peak_beam_mb" => Float.round(:erlang.memory(:total) / 1_048_576, 1),
      "failures" => failure_histogram(failed),
      "stub_profile" => Profile.describe(context.profile)
    }
  end

  defp schedule_slip(samples, interval_us) do
    {slips, launcher_slips} = Enum.unzip(samples)

    {{worst_slip, launcher_slip}, arrival} =
      samples
      |> Enum.with_index(1)
      |> Enum.max_by(fn {{slip, _launcher_slip}, _arrival} -> slip end)

    %{
      "p50" => ms(median(slips)),
      "max" => ms(worst_slip),
      "max_launcher_slip_ms" => ms(Enum.max(launcher_slips)),
      "missed_intervals" => div(worst_slip, interval_us),
      "late_requests" => Enum.count(slips, &(&1 >= interval_us)),
      "worst_arrival" => arrival,
      "worst_arrival_launcher_ms" => ms(launcher_slip),
      "worst_arrival_dispatch_ms" => ms(worst_slip - launcher_slip)
    }
  end

  defp failure_histogram(failed) do
    failed |> Enum.frequencies_by(& &1.reason) |> Map.new()
  end

  defp ratio(_part, 0), do: nil
  defp ratio(part, whole), do: Float.round(part / whole, 4)

  defp percentiles([], _key), do: %{"p50" => nil, "p99" => nil}

  defp percentiles(results, key) do
    sorted = results |> Enum.map(&Map.fetch!(&1, key)) |> Enum.sort()
    count = length(sorted)

    %{
      "p50" => ms(Enum.at(sorted, div(count * 50, 100))),
      "p99" => ms(Enum.at(sorted, min(div(count * 99, 100), count - 1)))
    }
  end

  defp median([]), do: 0
  defp median(values), do: values |> Enum.sort() |> Enum.at(div(length(values), 2))

  defp ms(nil), do: nil
  defp ms(us), do: Float.round(us / 1000, 3)

  defp mb(nil), do: nil
  defp mb(kb), do: Float.round(kb / 1024, 1)

  defp growth_mb(nil, _peak), do: nil
  defp growth_mb(_baseline, nil), do: nil
  defp growth_mb(baseline, peak), do: Float.round(max(peak - baseline, 0) / 1024, 1)

  ## RSS sampling

  # The OS number, not `:erlang.memory/1`. Bifrost's harness samples the
  # gateway's RSS by finding its process by port, and RSS is the number that
  # catches what the BEAM's own accounting does not: allocator fragmentation,
  # NIF and driver memory, binaries the allocator has not returned. BEAM
  # total is reported beside it, never instead of it.
  #
  # An unreadable RSS yields nil, which `Ixway.Bench.Budget` treats as a
  # failed gate rather than a passed one.
  defp start_sampler do
    parent = self()

    spawn_link(fn -> sample_loop(parent, rss_kb() || 0) end)
  end

  defp sample_loop(parent, peak) do
    receive do
      {:stop, from} -> send(from, {:peak, peak})
    after
      @rss_sample_ms -> sample_loop(parent, max(peak, rss_kb() || 0))
    end
  end

  defp stop_sampler(sampler) do
    send(sampler, {:stop, self()})

    receive do
      {:peak, 0} -> nil
      {:peak, peak} -> peak
    after
      5_000 -> nil
    end
  end

  defp rss_kb do
    case System.cmd("ps", ["-o", "rss=", "-p", System.pid()], stderr_to_stdout: true) do
      {output, 0} ->
        case output |> String.trim() |> Integer.parse() do
          {kb, _rest} -> kb
          :error -> nil
        end

      _failed ->
        nil
    end
  rescue
    ErlangError -> nil
  end
end
