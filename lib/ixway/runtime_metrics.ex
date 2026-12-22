defmodule Ixway.RuntimeMetrics do
  @moduledoc """
  Optional off-path workload sampler for deployment controllers. Operator budgets
  describe independently enforced limits; this module does not enforce or qualify
  them. Missing probes, reset counters and delayed windows remain unavailable.
  These diagnostics never authorize spend, release custody or prove persistence.
  """
  use GenServer
  alias Ixway.Gateway.Admission
  alias Ixway.Observe.Progress
  alias Ixway.{Repo, RuntimeLifecycle}

  @interval 30_000
  @fresh 45_000
  @settled [:ixway, :gateway, :request, :settled]
  @query [:ixway, :repo, :query]

  @doc "Starts the workload sampler when enabled for this runtime."
  @spec start_link(opts :: keyword()) :: GenServer.on_start() | :ignore
  def start_link(opts) do
    opts = Keyword.merge(Application.get_env(:ixway, __MODULE__, []), opts)

    if opts[:enabled] == true do
      case Keyword.get(opts, :name, __MODULE__) do
        nil -> GenServer.start_link(__MODULE__, opts)
        name -> GenServer.start_link(__MODULE__, opts, name: name)
      end
    else
      :ignore
    end
  end

  @doc "Returns the latest workload sample or the reason one is unavailable."
  @spec status(server :: GenServer.server()) :: {:ok, map()} | {:error, atom()}
  def status(server \\ __MODULE__), do: read(server, :frame)

  @doc "Read the latest boot and database observations without performing a probe."
  @spec scoped_status(server :: GenServer.server()) :: {:ok, map()} | {:error, atom()}
  def scoped_status(server \\ __MODULE__), do: read(server, :scoped_frame)

  defp read(server, format) do
    GenServer.call(server, format, 1000)
  catch
    :exit, _ -> {:error, :runtime_metrics_unavailable}
  end

  @impl true
  def init(opts) do
    cpu = Keyword.fetch!(opts, :cpu_budget_millis)
    memory = Keyword.fetch!(opts, :memory_budget_bytes)
    profile = Keyword.fetch!(opts, :profile_id)
    true = is_integer(cpu) and cpu in 100..64_000
    true = is_integer(memory) and memory in 134_217_728..274_877_906_944
    true = is_binary(profile) and Regex.match?(~r/\A[A-Za-z0-9_-]{1,64}\z/, profile)
    counters = :counters.new(4, [:write_concurrency])
    handler = {__MODULE__, self()}
    :ok = :telemetry.attach_many(handler, [@settled, @query], &__MODULE__.event/4, counters)
    boot = Keyword.get(opts, :boot, fn -> RuntimeLifecycle.status()["node_instance"] end).()

    state = %{
      opts: opts,
      cpu: cpu,
      memory: memory,
      profile: profile,
      boot: boot,
      counters: counters,
      handler: handler,
      previous: nil,
      frame: nil,
      scoped_frame: nil
    }

    send(self(), :sample)
    {:ok, state}
  end

  @doc false
  @spec event(
          name :: [atom()],
          measurements :: map(),
          metadata :: map(),
          counters :: :counters.counters_ref()
        ) :: :ok
  def event(@settled, _, _, counters), do: :counters.add(counters, 1, 1)

  def event(@query, measurements, _, counters) do
    record_queue(measurements, counters)
    :counters.add(counters, 3, 1)
  end

  defp record_queue(%{queue_time: queue}, counters) when is_integer(queue) and queue >= 0 do
    :counters.add(counters, 2, System.convert_time_unit(queue, :native, :microsecond))
    :counters.add(counters, 4, 1)
  end

  defp record_queue(_, _), do: :ok

  @impl true
  def handle_call(format, _, state) when format in [:frame, :scoped_frame] do
    now = wall(state)

    response =
      case {state.previous, Map.fetch!(state, format)} do
        {%{at: at}, frame} when is_map(frame) and now >= at and now - at <= @fresh ->
          {:ok, frame}

        _ ->
          {:error, :runtime_metrics_unavailable}
      end

    {:reply, response, state}
  end

  @impl true
  def handle_info(:sample, state) do
    current = collect(state)
    window = window(state, current)
    frame = frame(state, current, window)
    scoped_frame = scoped_frame(state, current, window)
    Process.send_after(self(), :sample, Keyword.get(state.opts, :interval_ms, @interval))
    {:noreply, %{state | previous: current, frame: frame, scoped_frame: scoped_frame}}
  end

  @impl true
  def terminate(_, state), do: :telemetry.detach(state.handler)

  defp collect(state) do
    case Keyword.get(state.opts, :probe, &probe/0).() do
      {:ok, metrics} when is_map(metrics) ->
        %{
          metrics: metrics,
          at: wall(state),
          tick: monotonic(state),
          requests: :counters.get(state.counters, 1),
          queue_us: :counters.get(state.counters, 2),
          queries: :counters.get(state.counters, 3),
          queue_samples: :counters.get(state.counters, 4)
        }

      _ ->
        nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp window(%{previous: previous} = state, current)
       when is_map(previous) and is_map(current) do
    elapsed = current.tick - previous.tick
    requests = current.requests - previous.requests
    queue = current.queue_us - previous.queue_us
    queries = current.queries - previous.queries
    queue_samples = current.queue_samples - previous.queue_samples

    if elapsed in 25_000..35_000 and (current.at - previous.at) in 25_000..35_000 and
         requests >= 0 and queue >= 0 and queries >= 0 and queue_samples >= 0 do
      %{
        elapsed: elapsed,
        cpu: cpu_permille(state, current, elapsed),
        rps: ceil_div(requests * 1000, elapsed),
        sql_queue_ms: queue_average(queue, queue_samples),
        # v1 counts queries with no reported checkout time as zero wait.
        legacy_sql_queue_ms: queue_average(queue, queries) || 0
      }
    end
  end

  defp window(_, _), do: nil

  defp cpu_permille(state, current, elapsed) do
    with before when is_integer(before) <- nonnegative(state.previous.metrics[:cpu_usec]),
         after_sample when is_integer(after_sample) and after_sample >= before <-
           nonnegative(current.metrics[:cpu_usec]) do
      min(1000, ceil_div((after_sample - before) * 1000, elapsed * state.cpu))
    else
      _ -> nil
    end
  end

  defp frame(%{previous: previous} = state, current, %{cpu: cpu} = window)
       when is_integer(cpu) do
    if valid_probe?(previous.metrics) and valid_probe?(current.metrics) do
      state
      |> boot_sample(current, window)
      |> Map.drop(["beam_memory_bytes", "beam_process_count"])
      |> Map.put("job_backlog", current.metrics.job_backlog)
      |> Map.put("sql_queue_ms", window.legacy_sql_queue_ms)
    end
  end

  defp frame(_, _, _), do: nil

  defp scoped_frame(state, %{at: at, metrics: metrics} = current, window) do
    %{
      "schema_version" => 2,
      "boot" => boot_sample(state, current, window),
      "database" => database_sample(at, metrics),
      "tenant" => nil
    }
  end

  defp scoped_frame(_, _, _), do: nil

  defp boot_sample(state, current, window) do
    metrics = current.metrics
    window = window || %{}

    %{
      "node_instance" => state.boot,
      "profile_id" => state.profile,
      "observed_at_ms" => current.at,
      "window_ms" => window[:elapsed],
      "cpu_permille" => window[:cpu],
      "rps" => window[:rps],
      "sql_queue_ms" => window[:sql_queue_ms],
      "cpu_budget_millis" => state.cpu,
      "memory_budget_bytes" => state.memory,
      "memory_permille" => memory_permille(metrics[:memory_bytes], state.memory),
      "streams" => nonnegative(metrics[:streams]),
      "run_queue" => nonnegative(metrics[:run_queue]),
      "observation_backlog" => nonnegative(metrics[:observation_backlog]),
      "beam_memory_bytes" => nonnegative(metrics[:beam_memory_bytes]),
      "beam_process_count" => nonnegative(metrics[:beam_process_count])
    }
  end

  defp database_sample(at, %{database_instance: instance, job_backlog: jobs})
       when is_binary(instance) and is_integer(jobs) and jobs >= 0 do
    %{"database_instance" => instance, "observed_at_ms" => at, "job_backlog" => jobs}
  end

  defp database_sample(_, _), do: nil

  defp nonnegative(value) when is_integer(value) and value >= 0, do: value
  defp nonnegative(_), do: nil

  defp memory_permille(bytes, budget) when is_integer(bytes) and bytes >= 0,
    do: min(1000, ceil_div(bytes * 1000, budget))

  defp memory_permille(_, _), do: nil

  defp queue_average(queue, samples) when samples > 0, do: ceil_div(queue, samples * 1000)
  defp queue_average(_, _), do: nil

  defp ceil_div(n, d), do: div(n + d - 1, d)

  defp wall(state),
    do: Keyword.get(state.opts, :wall, fn -> System.system_time(:millisecond) end).()

  defp monotonic(state),
    do: Keyword.get(state.opts, :monotonic, fn -> System.monotonic_time(:millisecond) end).()

  defp valid_probe?(metrics) when is_map(metrics),
    do:
      Enum.all?(
        ~w(cpu_usec memory_bytes streams run_queue observation_backlog job_backlog)a,
        &(is_integer(metrics[&1]) and metrics[&1] >= 0)
      )

  defp valid_probe?(_), do: false

  @doc false
  @spec probe() :: {:ok, map()}
  def probe do
    {:ok,
     %{
       cpu_usec: sampled_value(cpu_usage()),
       memory_bytes: sampled_value(memory_usage()),
       streams: Admission.in_flight(),
       run_queue: :erlang.statistics(:run_queue),
       observation_backlog: observation_backlog(),
       beam_memory_bytes: :erlang.memory(:total),
       beam_process_count: :erlang.system_info(:process_count)
     }
     |> Map.merge(probe_database())}
  end

  defp sampled_value({:ok, value}), do: value
  defp sampled_value({:error, _}), do: nil

  defp observation_backlog do
    if is_pid(Process.whereis(Ixway.Observe.Writer)), do: Progress.pending()
  end

  defp probe_database do
    case Repo.query(
           """
           SELECT db.oid::text, extract(epoch FROM pg_postmaster_start_time())::text, (
             SELECT count(*) FROM oban_jobs
             WHERE state IN ('available','executing','retryable')
               OR (state='scheduled' AND scheduled_at <= clock_timestamp())
           )
           FROM pg_database db WHERE db.datname = current_database()
           """,
           [],
           timeout: 250
         ) do
      {:ok, %{rows: [[database_oid, started, jobs]]}} ->
        instance = :crypto.hash(:sha256, [database_oid, " ", started])
        %{database_instance: Base.encode16(instance, case: :lower), job_backlog: jobs}

      _ ->
        %{}
    end
  rescue
    _error in [DBConnection.ConnectionError, RuntimeError] -> %{}
  catch
    :exit, _reason -> %{}
  end

  defp cpu_usage do
    case File.read("/sys/fs/cgroup/cpu.stat") do
      {:ok, bytes} ->
        case Regex.run(~r/^usage_usec ([0-9]+)$/m, bytes) do
          [_, number] -> {:ok, String.to_integer(number)}
          _ -> {:error, :cpu_unavailable}
        end

      _ ->
        parse_number(File.read("/sys/fs/cgroup/cpuacct/cpuacct.usage"), 1000)
    end
  end

  defp memory_usage do
    case parse_number(File.read("/sys/fs/cgroup/memory.current"), 1) do
      {:ok, _} = result -> result
      _ -> parse_number(File.read("/sys/fs/cgroup/memory/memory.usage_in_bytes"), 1)
    end
  end

  defp parse_number(reading, divisor) do
    with {:ok, bytes} <- reading,
         {number, ""} when number >= 0 <- Integer.parse(String.trim(bytes)),
         do: {:ok, div(number, divisor)},
         else: (_ -> {:error, :cgroup_unavailable})
  end
end
