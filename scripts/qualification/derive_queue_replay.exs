# MIX_ENV=test mise exec -- mix run --no-start scripts/qualification/derive_queue_replay.exs smoke report.json
# Use a fresh, migrated ixway_derive_coord_* test DB on owned localhost Postgres.
# The test application runs its default Oban in manual mode. Only this replay's
# named queue is active. The scheduling prototypes run exclusively in this script.

defmodule Ixway.DeriveQueueReplay.Batch do
  use Oban.Worker, queue: :derive, max_attempts: 5

  alias Ixway.Observe.Derive

  @impl Oban.Worker
  def perform(
        %Oban.Job{attempt: 1, args: %{"interrupt" => true, "requests" => [first | _]}} = job
      ) do
    :ok = derive(job, first)
    :telemetry.execute([:ixway, :derive_queue_replay, :interrupt], %{}, %{})
    Process.exit(self(), :kill)
  end

  def perform(%Oban.Job{args: %{"requests" => ids}} = job) do
    Enum.reduce(ids, :ok, fn id, result ->
      case derive(job, id) do
        :ok -> result
        {:snooze, seconds} -> {:snooze, max(seconds, snooze(result))}
      end
    end)
  end

  @impl Oban.Worker
  def backoff(%Oban.Job{args: %{"interrupt" => true}}), do: 1
  def backoff(job), do: super(job)

  defp derive(job, id),
    do: Derive.perform(%{job | args: %{"request_id" => id, "source" => "settlement"}})

  defp snooze(:ok), do: 0
  defp snooze({:snooze, seconds}), do: seconds
end

defmodule Ixway.DeriveQueueReplay do
  import Ecto.Query

  alias Ixway.DeriveQueueReplay.Batch
  alias Ixway.Gateway.Keys
  alias Ixway.Observe.Derive
  alias Ixway.{Repo, SessionFixture}

  @oban Ixway.DeriveReplayOban
  @other_oban Ixway.DeriveReplayObanPeer
  @queue_nodes [@oban, @other_oban]
  @table :ixway_derive_queue_replay
  @fixture "cc-2.1.332-subagent-compaction"
  @modes [:stock, :ordered, :grouped]
  @patterns [:mixed, :skewed]
  @batch_limit 4
  @offer_gap_ms 150
  @deadline_ms 180_000

  def run(profile, output) do
    true = Mix.env() == :test
    nil = Process.whereis(Ixway.Supervisor)
    true = Application.fetch_env!(:ixway, Oban)[:testing] == :manual
    false = Application.fetch_env!(:ixway, IxwayWeb.Endpoint)[:server]
    repo = Application.fetch_env!(:ixway, Repo)
    "localhost" = repo[:hostname]
    true = String.starts_with?(repo[:database], "ixway_derive_coord_")
    true = repo[:database] == System.fetch_env!("MIX_TEST_DATABASE_PREFIX")
    true = repo[:port] != 5432

    Application.put_env(
      :ixway,
      Repo,
      Keyword.merge(repo,
        pool: DBConnection.ConnectionPool,
        pool_size: 24,
        parameters: [synchronous_commit: "on"]
      )
    )

    Logger.configure(level: :warning)
    {:ok, _apps} = Application.ensure_all_started(:ixway)
    false = Repo.exists?(from(r in "gateway_requests"))
    false = Repo.exists?(Oban.Job)

    :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
    :ok = :telemetry.attach_many(__MODULE__, events(), &__MODULE__.event/4, nil)

    {sha, 0} = System.cmd("git", ["rev-parse", "HEAD"])
    {diff, 0} = System.cmd("git", ["status", "--porcelain"])

    report = %{
      source: String.trim(sha),
      dirty: diff != "",
      fixture: @fixture,
      profile: profile,
      offer_gap_ms: @offer_gap_ms,
      batch_limit: @batch_limit,
      database: %{
        version: scalar("SHOW server_version"),
        connection_synchronous_commit: scalar("SHOW synchronous_commit")
      },
      otp_release: System.otp_release(),
      elixir_version: System.version(),
      schedulers: System.schedulers_online(),
      arms: []
    }

    save(output, report)

    # Rotate the modes between trials and reverse the pattern order to spread
    # cache and table-growth effects. Record each arm before moving on.
    for shape <- shapes(profile), reduce: report do
      acc -> replay_shape(shape, acc, output)
    end
  end

  defp shapes("smoke"), do: [%{slots: 4, producers: 2, waves: 2, sessions: 8, trials: 1}]
  defp shapes("retry"), do: [%{slots: 1, producers: 1, waves: 1, sessions: 1, trials: 1}]

  defp shapes("scale") do
    [
      %{slots: 8, producers: 1, waves: 4, sessions: 8, trials: 2},
      %{slots: 16, producers: 2, waves: 6, sessions: 16, trials: 2}
    ]
  end

  defp replay_shape(shape, report, output) do
    workers =
      for name <- Enum.take(@queue_nodes, shape.producers) do
        {:ok, pid} =
          Oban.start_link(
            name: name,
            repo: Repo,
            notifier: Oban.Notifiers.PG,
            peer: {Oban.Peers.Isolated, leader?: name == @oban},
            queues: [derive: div(shape.slots, shape.producers)]
          )

        pid
      end

    try do
      replay_trials(shape, report, output)
    after
      workers |> Enum.reverse() |> Enum.each(&Supervisor.stop/1)
    end
  end

  defp replay_trials(shape, %{profile: "retry"} = report, output) do
    replay_modes([:stock, :grouped, :interrupted], shape, 1, :mixed, report, output)
  end

  defp replay_trials(shape, report, output) do
    for trial <- 1..shape.trials,
        pattern <- if(trial == 1, do: @patterns, else: Enum.reverse(@patterns)),
        reduce: report do
      acc ->
        modes = if trial == 1, do: @modes, else: Enum.reverse(@modes)
        replay_modes(modes, shape, trial, pattern, acc, output)
    end
  end

  defp replay_modes(modes, shape, trial, pattern, report, output) do
    Enum.reduce(modes, {report, nil}, fn mode, {acc, reference} ->
      descriptor = Map.merge(shape, %{mode: mode, trial: trial, pattern: pattern})

      case replay(descriptor) do
        {metrics, findings} ->
          parity = is_nil(reference) or findings == reference
          arm = Map.merge(descriptor, Map.put(metrics, :output_parity, parity))
          next = %{acc | arms: acc.arms ++ [arm]}
          save(output, next)
          IO.puts(Jason.encode!(arm))
          true = parity
          true = valid_attempts?(mode, metrics)
          {next, findings}

        {:error, reason, metrics} ->
          arm = Map.merge(descriptor, Map.put(metrics, :failure, reason))
          save(output, %{acc | arms: acc.arms ++ [arm]})
          raise "arm failed: #{reason}"
      end
    end)
    |> elem(0)
  end

  defp valid_attempts?(:interrupted, metrics),
    do: metrics.injected_worker_deaths == 1 and metrics.exceptions == 1 and metrics.cancelled == 0

  defp valid_attempts?(_mode, metrics), do: metrics.exceptions == 0 and metrics.cancelled == 0

  defp replay(descriptor) do
    waves = seed(descriptor)
    ids = for wave <- waves, session <- wave, {_turn, id} <- session.turns, do: id
    :ets.delete_all_objects(@table)
    # Start timing after fixture storage. Each wave's relative arrival time is
    # identical within a matched trial, and ordering works within that wave.
    wal_before = scalar("SELECT pg_current_wal_insert_lsn()")
    started = now()
    :ets.insert(@table, {:active, true})

    jobs =
      waves
      |> Enum.with_index()
      |> Enum.reduce(0, fn {wave, offset}, count ->
        offered = started + offset * @offer_gap_ms * 1_000
        wait_to_offer(offered)
        count + offer(wave, descriptor, offered)
      end)

    case await_attempts(length(ids), started + @deadline_ms * 1_000) do
      :ok ->
        :ets.delete(@table, :active)
        metrics = metrics(started, wal_before, length(ids), jobs)

        case findings(ids) do
          {:ok, rows} -> {metrics, rows}
          {:error, reason} -> {:error, reason, metrics}
        end

      {:error, reason} ->
        :ets.delete(@table, :active)
        {:error, reason, metrics(started, wal_before, length(ids), jobs)}
    end
  end

  defp seed(descriptor) do
    %{waves: waves, sessions: sessions} = descriptor
    label = "#{descriptor.slots}-#{descriptor.trial}-#{descriptor.pattern}-#{descriptor.mode}"

    for wave <- 1..waves do
      for session <- 1..sessions do
        name = "#{label}-#{wave}-#{session}"
        {:ok, key, _secret} = Keys.create_key(%{name: name})

        turns =
          @fixture
          |> SessionFixture.seed(
            virtual_key_id: key.id,
            session_id: name,
            fixture_namespace: name
          )
          |> Enum.sort()

        %{lane: if(session <= max(div(sessions, 4), 1), do: :hot, else: :quiet), turns: turns}
      end
    end
  end

  defp offer(wave, %{mode: mode, pattern: pattern}, offered) do
    # Equal scheduled timestamps within each offer leave Oban's tiebreaker ID
    # to encode the compared order. A slightly late insert is still available.
    scheduled_at = DateTime.utc_now()
    entries = wave_entries(wave, mode, pattern)

    changesets =
      for {{lane, turns}, index} <- Enum.with_index(entries) do
        opts = [meta: %{"lane" => to_string(lane), "offered" => offered}]
        ids = Enum.map(turns, &elem(&1, 1))

        mode
        |> job(ids, opts, index)
        |> Ecto.Changeset.put_change(:scheduled_at, scheduled_at)
      end

    inserted = Oban.insert_all(@oban, changesets)
    expected_args = Enum.map(changesets, &Ecto.Changeset.get_field(&1, :args))
    ^expected_args = inserted |> Enum.sort_by(& &1.id) |> Enum.map(& &1.args)
    length(inserted)
  end

  defp wave_entries(wave, :stock, :mixed) do
    wave |> Enum.map(&mixed_entries/1) |> interleave()
  end

  defp wave_entries(wave, :stock, :skewed) do
    {hot, quiet} = Enum.split_with(wave, &(&1.lane == :hot))

    Enum.flat_map(hot, fn session -> jobs(session, 1) |> Enum.reverse() end) ++
      interleave(Enum.map(quiet, &jobs(&1, 1)))
  end

  defp wave_entries(wave, :ordered, _pattern), do: interleave(Enum.map(wave, &jobs(&1, 1)))

  defp wave_entries(wave, mode, _pattern) when mode in [:grouped, :interrupted],
    do: interleave(Enum.map(wave, &jobs(&1, @batch_limit)))

  defp mixed_entries(%{lane: :hot, turns: turns}), do: Enum.map(jitter(turns), &{:hot, [&1]})
  defp mixed_entries(session), do: jobs(session, 1)

  defp job(:grouped, ids, opts, _index), do: Batch.new(%{"requests" => ids}, opts)

  defp job(:interrupted, ids, opts, index),
    do: Batch.new(%{"requests" => ids, "interrupt" => index == 0}, opts)

  defp job(_mode, [id], opts, _index),
    do: Derive.new(%{"request_id" => id, "source" => "settlement"}, opts)

  defp jitter(turns) do
    Enum.flat_map(Enum.chunk_every(turns, 4), fn
      [first, second, third, fourth] -> [first, third, second, fourth]
      tail -> tail
    end)
  end

  defp jobs(session, limit) do
    session.turns |> Enum.chunk_every(limit) |> Enum.map(&{session.lane, &1})
  end

  # Each session uses the same corpus. Refuse a mismatch instead of allowing
  # zip to silently truncate an input and misstate completion.
  defp interleave([first | _] = sessions) do
    true = Enum.all?(sessions, &(length(&1) == length(first)))
    sessions |> Enum.zip() |> Enum.flat_map(&Tuple.to_list/1)
  end

  defp wait_to_offer(offered) do
    remaining = div(offered - now(), 1_000)
    if remaining > 0, do: Process.sleep(remaining)
    put_max(:offer_lateness_us, max(now() - offered, 0))
  end

  defp events do
    [
      [:ixway, :repo, :query],
      [:ixway, :derive_queue_replay, :interrupt],
      [:oban, :job, :start],
      [:oban, :job, :stop],
      [:oban, :job, :exception]
    ]
  end

  def event([:ixway, :derive_queue_replay, :interrupt], _values, _meta, _) do
    increment(:injected_worker_deaths)
  end

  def event([:oban, :job, :start], _values, %{conf: %{name: name}}, _)
      when name in @queue_nodes do
    Process.put({__MODULE__, :derivation}, true)
    increment(:attempts)
    increment({:claims, name})
  end

  def event([:oban, :job, :stop], _values, %{conf: %{name: name}, state: :success, job: job}, _)
      when name in @queue_nodes do
    members = length(Map.get(job.args, "requests", [job.args["request_id"]]))
    elapsed = now() - job.meta["offered"]
    :ets.insert(@table, {{:latency, job.id}, job.meta["lane"], elapsed, members})
    increment(:acknowledged, members)
  end

  def event([:oban, :job, :stop], _values, %{conf: %{name: name}, state: state}, _)
      when name in @queue_nodes do
    increment({:oban_result, state})
  end

  def event([:oban, :job, :exception], _values, %{conf: %{name: name}}, _)
      when name in @queue_nodes do
    increment(:exceptions)
  end

  def event([:ixway, :repo, :query], times, meta, _) do
    if :ets.member(@table, :active) do
      increment(:sql_calls)
      increment(:sql_native, Map.get(times, :query_time, 0))
      increment(:checkout_native, Map.get(times, :queue_time, 0))

      if meta.source == "oban_jobs" or
           (is_binary(meta.query) and String.contains?(meta.query, ~s("oban_jobs"))) do
        increment(:oban_sql)
      end

      if Process.get({__MODULE__, :derivation}, false) and meta.source == "request_input_blocks" and
           is_binary(meta.query) and String.contains?(meta.query, ~s("content_blocks")) do
        increment(:full_input_reads)
      end
    end
  end

  def event(_event, _values, _meta, _arg), do: :ok

  defp await_attempts(count, deadline) do
    cond do
      lookup(:acknowledged) == count ->
        :ok

      now() > deadline ->
        {:error, "deadline exceeded"}

      true ->
        Process.sleep(15)
        await_attempts(count, deadline)
    end
  end

  defp metrics(started, wal_before, requests, jobs) do
    elapsed = now() - started
    wal_after = scalar("SELECT pg_current_wal_insert_lsn()")
    wal_bytes = Repo.query!("SELECT $1::pg_lsn - $2::pg_lsn", [wal_after, wal_before]).rows

    %{
      requests: requests,
      jobs: jobs,
      acknowledged: lookup(:acknowledged),
      elapsed_ms: elapsed / 1_000,
      offer_lateness_ms: lookup(:offer_lateness_us) / 1_000,
      throughput_rps: lookup(:acknowledged) * 1_000_000 / max(elapsed, 1),
      hot_latency_ms: latency("hot"),
      quiet_latency_ms: latency("quiet"),
      attempts: lookup(:attempts),
      attempts_by_producer: Enum.map(@queue_nodes, &lookup({:claims, &1})),
      snoozes: lookup({:oban_result, :snoozed}),
      cancelled: lookup({:oban_result, :cancelled}),
      exceptions: lookup(:exceptions),
      injected_worker_deaths: lookup(:injected_worker_deaths),
      full_input_reads: lookup(:full_input_reads),
      oban_sql: lookup(:oban_sql),
      sql_calls: lookup(:sql_calls),
      sql_query_ms: in_ms(lookup(:sql_native)),
      sql_checkout_ms: in_ms(lookup(:checkout_native)),
      wal_bytes: wal_bytes |> List.first() |> List.first() |> Decimal.to_integer()
    }
  end

  defp latency(lane) do
    times =
      @table
      |> :ets.match_object({{:latency, :_}, lane, :_, :_})
      |> Enum.flat_map(fn {_, _, elapsed, members} -> List.duplicate(elapsed, members) end)
      |> Enum.sort()

    if times == [] do
      nil
    else
      for pct <- [50, 95, 99], into: %{} do
        {pct, Enum.at(times, ceil(length(times) * pct / 100) - 1) / 1_000}
      end
    end
  end

  defp findings(ids) do
    index = ids |> Enum.with_index() |> Map.new()
    binary_ids = Enum.map(ids, &Ecto.UUID.dump!/1)
    version = Derive.derive_version()

    rows =
      Repo.all(
        from r in "gateway_requests",
          where: r.id in ^binary_ids,
          select:
            {type(r.id, Ecto.UUID), type(r.prefix_parent_id, Ecto.UUID), r.prefix_delta,
             r.prefix_break, r.cache_miss_class, r.replay_tokens, r.frozen_floor_message_index,
             r.derive_version, r.inline_derive_version}
      )

    complete =
      for {id, parent, delta, break, class, replay, floor, ^version, inline} <- rows,
          is_binary(class),
          inline in [nil, version],
          is_nil(parent) or is_map_key(index, parent) do
        {Map.fetch!(index, id), parent && Map.fetch!(index, parent), delta, break, class, replay,
         floor}
      end

    if length(complete) == length(ids) do
      {:ok, Enum.sort(complete)}
    else
      {:error, "missing findings, stale version or parent outside the replay"}
    end
  end

  defp increment(key, by \\ 1), do: :ets.update_counter(@table, key, {2, by}, {key, 0})
  defp lookup(key), do: :ets.lookup_element(@table, key, 2, 0)
  defp put_max(key, value), do: :ets.insert(@table, {key, max(value, lookup(key))})
  defp now, do: System.monotonic_time(:microsecond)
  defp scalar(sql), do: Repo.query!(sql).rows |> List.first() |> List.first()
  defp in_ms(native), do: System.convert_time_unit(native, :native, :microsecond) / 1_000
  defp save(output, report), do: File.write!(output, Jason.encode!(report, pretty: true))
end

[profile, output] = System.argv()
Ixway.DeriveQueueReplay.run(profile, output)
