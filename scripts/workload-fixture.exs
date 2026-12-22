# Loaded only by the owned qualification containers. No application module or
# production route imports this fixture. All exported values are aggregate;
# configure returns one synthetic credential privately to the in-memory driver.
defmodule Ixway.WorkloadQualification do
  @moduledoc false
  alias Ixway.{Access, Execution, QueryRepo, Repo, RuntimeLifecycle, RuntimeMetrics}
  alias Ixway.Accounts.User
  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Admission, Dispatch, Keys, Registry}
  alias Ixway.Management.Canonical
  alias Ixway.Batches.Cipher
  alias Ixway.Observe.{Chain, Progress, UsageReceipts}
  alias Ixway.Observe.Extract.RekeyWorker
  alias Ixway.Operator.Settings

  def configure(options) do
    owned!()
    upstream = options["upstream"]
    true = Regex.match?(~r/\Ahttp:\/\/host\.docker\.internal:[0-9]+\z/, upstream)
    profile = options["resource"]
    capture = options["capture"]
    policy = profile["credential_policy"]

    {:ok, _} =
      Execution.update_project(Project.default_id(), %{
        credential_rpm_limit: policy["rpm_limit"],
        credential_tpm_limit: policy["tpm_limit"]
      })

    Application.put_env(:ixway, UsageReceipts, enabled: true)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "workload-fixture",
          dialect: :openai_chat,
          engine: :ollama,
          base_url: upstream,
          auth: :none,
          models: ["workload-fixture"],
          priority: 1
        }
      ],
      aliases: [],
      baseline: nil,
      raw_capture: capture
    )

    Registry.reload()
    {:ok, _} = Settings.put("gateway.raw_capture", capture)
    {:ok, _} = Settings.put("routing.batches_enabled", true)
    :ok = allowances(options["nodes"], options["fleet_limit"])

    # Reuse the application sampler and its existing SQL telemetry counters.
    Application.put_env(:ixway, RuntimeMetrics,
      enabled: true,
      profile_id: profile["id"],
      cpu_budget_millis: profile["cpu_millis"],
      memory_budget_bytes: profile["memory_bytes"]
    )

    case Process.whereis(RuntimeMetrics) do
      nil -> {:ok, _} = Supervisor.restart_child(Ixway.Supervisor, RuntimeMetrics)
      _ -> :ok
    end

    suffix = Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

    user =
      %User{}
      |> User.email_changeset(%{email: "workload-#{suffix}@example.invalid"})
      |> Repo.insert!()

    user = Repo.update!(Ecto.Changeset.change(user, status: "active", role: "operator"))

    {:ok, key, token} =
      Keys.create_key(Access.deployment_operator(), %{
        name: "workload-#{suffix}",
        custody_kind: "service",
        service_custodian_user_id: user.id,
        raw_capture: capture
      })

    # Match Admin's mint path before measurement; do not rely on a later backfill.
    :ok = Ixway.Org.ensure_key_principal(key)

    :persistent_term.put({__MODULE__, :user}, user.id)
    :persistent_term.put({__MODULE__, :key}, key.id)
    :persistent_term.put({__MODULE__, :fleet_limit}, options["fleet_limit"])
    %{token: token, node: Atom.to_string(node()), profile: profile()}
  end

  def allowances(nodes, limit) do
    owned!()
    true = length(nodes) in 1..8 and limit >= length(nodes)

    limits =
      nodes
      |> Enum.with_index()
      |> Map.new(fn {name, index} ->
        {name, div(limit, length(nodes)) + if(index < rem(limit, length(nodes)), do: 1, else: 0)}
      end)

    {:ok, _} =
      Settings.put("routing.dispatch", %{
        "workload-fixture" => %{
          "limit" => limit,
          "node_limits" => limits,
          "queue_limit" => 128,
          "wait_ms" => 5000,
          "batch_wait_ms" => 5000,
          "foreground_reserved" => 0
        }
      })

    :ok
  end

  def redistribute(nodes), do: allowances(nodes, :persistent_term.get({__MODULE__, :fleet_limit}))

  def refresh_authority do
    owned!()
    :ok = Keys.warm_cache()
    :ok
  end

  def connect(nodes) do
    owned!()

    Enum.each(nodes, fn name ->
      peer = String.to_atom(name)
      if peer != node(), do: true = Node.connect(peer)
    end)

    %{
      connected: length(Node.list()),
      expected: length(nodes) - 1,
      pubsub_connected: await_pubsub(nodes, 100)
    }
  end

  defp await_pubsub(_nodes, 0), do: false

  defp await_pubsub(nodes, remaining) do
    groups = :pg.which_groups(Phoenix.PubSub)

    ready =
      groups != [] and
        Enum.all?(groups, fn group ->
          members = :pg.get_members(Phoenix.PubSub, group)
          Enum.all?(nodes, fn name -> Enum.any?(members, &(Atom.to_string(node(&1)) == name)) end)
        end)

    if ready do
      true
    else
      Process.sleep(50)
      await_pubsub(nodes, remaining - 1)
    end
  end

  def profile do
    owned!()

    queues =
      Oban.config().queues
      |> Map.new(fn {name, options} ->
        {Atom.to_string(name), if(is_integer(options), do: options, else: options[:limit])}
      end)

    observation =
      ~w(gateway.raw_capture gateway.max_capture_bytes gateway.max_settlement_copy_bytes
      gateway.admission.max_in_flight gateway.admission.max_observe_pending
      observe.degrade_queue_envelopes observe.degrade_queue_bytes observe.max_queue_envelopes
      observe.max_queue_bytes observe.processor_concurrency observe.batch_size observe.batch_timeout_ms
      observe.write_concurrency)

    {primary_host, primary_port} = database_endpoint(Repo)
    {query_host, query_port} = database_endpoint(QueryRepo)

    %{
      database_topology: %{
        primary_host: primary_host,
        primary_port: primary_port,
        query_host: query_host,
        query_port: query_port
      },
      primary_pool_size: Repo.config()[:pool_size],
      query_pool_size: QueryRepo.config()[:pool_size],
      processor_concurrency: Settings.value!("observe.processor_concurrency"),
      writer_concurrency: Settings.value!("observe.write_concurrency"),
      queues: queues,
      credential_policy: credential_policy(),
      raw_capture: Settings.value!("gateway.raw_capture"),
      receipts: UsageReceipts.enabled?(),
      observation_settings: Map.new(observation, &{&1, Settings.value!(&1)}),
      fixture_sha256:
        :crypto.hash(:sha256, File.read!(__ENV__.file)) |> Base.encode16(case: :lower),
      dispatch: Settings.value!("routing.dispatch"),
      schedulers: :erlang.system_info(:schedulers_online)
    }
  end

  defp database_endpoint(repo) do
    config = repo.config()
    uri = URI.parse(config[:url] || "")
    {config[:hostname] || uri.host, config[:port] || uri.port || 5432}
  end

  def query_pool_safety do
    owned!()

    names =
      ~w(transaction_read_only statement_timeout idle_in_transaction_session_timeout work_mem jit)

    observe = fn ->
      QueryRepo.query!("SELECT name,setting FROM pg_settings WHERE name=ANY($1) ORDER BY name", [
        names
      ]).rows
      |> Map.new(fn [name, value] -> {name, value} end)
    end

    expected = %{
      "transaction_read_only" => "on",
      "jit" => "off",
      "statement_timeout" => "10000",
      "idle_in_transaction_session_timeout" => "5000",
      "work_mem" => "16384"
    }

    [application_name: "ixway_query"] = QueryRepo.config()[:parameters]
    baseline = observe.()
    "off" = baseline["transaction_read_only"]

    for _ <- 1..8 do
      {:ok, ^expected} = QueryRepo.read_transaction(observe)
      [["off"]] = Repo.query!("SHOW transaction_read_only", []).rows
    end

    {:error, :write_refused} =
      QueryRepo.read_transaction(fn ->
        {:error, %Postgrex.Error{postgres: %{code: :read_only_sql_transaction}}} =
          QueryRepo.query("CREATE TABLE workload_query_write_must_fail(id integer)", [])

        QueryRepo.rollback(:write_refused)
      end)

    {:error, :server_cancelled} =
      QueryRepo.read_transaction(
        fn ->
          {:error, %Postgrex.Error{postgres: %{code: :query_canceled}}} =
            QueryRepo.query("SELECT pg_sleep(0.1)", [], timeout: 1000)

          QueryRepo.rollback(:server_cancelled)
        end,
        statement_timeout_ms: 20
      )

    ^baseline = observe.()
    {:ok, ^expected} = QueryRepo.read_transaction(observe)

    %{
      passed: true,
      fixed_query_policy: expected,
      query_policy_unchanged: true,
      primary_write_posture_unchanged: true,
      writes_refused: true,
      server_timeout_cancels: true,
      local_timeout_restored: true
    }
  end

  defp credential_policy do
    key = Repo.get!(Ixway.Gateway.Key, :persistent_term.get({__MODULE__, :key}))
    project = Execution.project_scope(key.project_id)

    %{
      key_rpm_limit: key.rpm_limit,
      key_tpm_limit: key.tpm_limit,
      project_rpm_limit: project.credential_rpm_limit,
      project_tpm_limit: project.credential_tpm_limit
    }
  end

  def sample do
    owned!()

    runtime =
      case RuntimeMetrics.probe() do
        {:ok, metrics} -> metrics
        {:error, _} -> nil
      end

    counters = :sys.get_state(RuntimeMetrics).counters

    result = %{
      runtime: runtime,
      sql_queries: :counters.get(counters, 3),
      sql_queue_usec: :counters.get(counters, 2),
      accepted: Progress.accepted(),
      processed: Progress.settled(),
      emitted: Progress.emitted(),
      queues:
        Enum.map(Oban.check_all_queues(), fn queue ->
          %{
            queue: queue.queue,
            limit: queue.limit,
            running: length(queue.running),
            paused: queue.paused
          }
        end),
      admission: Admission.in_flight(),
      dispatch: Dispatch.snapshot("workload-fixture"),
      cpu_stat: integers("/sys/fs/cgroup/cpu.stat"),
      memory_events: integers("/sys/fs/cgroup/memory.events"),
      memory_peak: number("/sys/fs/cgroup/memory.peak")
    }

    if sql_profile?() do
      result |> Map.put(:sql_activity, sql_activity()) |> Map.put(:writer_stages, writer_stages())
    else
      result
    end
  end

  # Sample within the serving VM. Repeated release `rpc` commands start extra
  # BEAM VMs inside the measured cgroup and can dominate its CPU throttling.
  def start_sampling do
    first = sample()
    {:ok, pid} = Task.start(fn -> sampling([], 240) end)
    :persistent_term.put({__MODULE__, :sampler}, pid)
    first
  end

  def stop_sampling do
    owned!()
    pid = :persistent_term.get({__MODULE__, :sampler})
    ref = Process.monitor(pid)
    send(pid, {:stop, self(), ref})

    receive do
      {:samples, ^ref, samples} ->
        Process.demonitor(ref, [:flush])
        %{samples: samples, last: sample()}

      {:DOWN, ^ref, :process, ^pid, _reason} ->
        raise "workload sampler did not complete"
    after
      2_000 -> raise "workload sampler did not reply"
    end
  end

  defp sampling(_samples, 0), do: exit(:sample_limit)

  defp sampling(samples, remaining) do
    receive do
      {:stop, caller, ref} -> send(caller, {:samples, ref, Enum.reverse(samples)})
    after
      500 -> sampling([sample() | samples], remaining - 1)
    end
  end

  def sql_snapshot do
    owned!()

    [[database, started, version, max_connections]] =
      Repo.query!("""
      SELECT current_database(), pg_postmaster_start_time()::text, version(), current_setting('max_connections')::int
      """).rows

    [[ledger, receipts, captures, bytes, indexes, wal, commits, inserts, updates, deletes]] =
      Repo.query!("""
      SELECT (SELECT count(*) FROM gateway_requests), (SELECT count(*) FROM usage_receipts),
        (SELECT count(*) FROM raw_captures),
        (SELECT sum(pg_table_size(c.oid))::bigint FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public' AND c.relkind IN ('r','m')),
        (SELECT sum(pg_indexes_size(c.oid))::bigint FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public' AND c.relkind IN ('r','m')),
        pg_wal_lsn_diff(pg_current_wal_insert_lsn(),'0/0')::bigint,
        xact_commit,tup_inserted,tup_updated,tup_deleted FROM pg_stat_database WHERE datname=current_database()
      """).rows

    connections =
      Repo.query!("""
      SELECT coalesce(client_addr::text,'local_admin'),application_name,backend_type,state,count(*)
      FROM pg_stat_activity WHERE datname=current_database()
      GROUP BY 1,2,3,4 ORDER BY 1,2,3,4
      """).rows
      |> Enum.map(fn [address, application, type, state, count] ->
        %{address: address, application: application, type: type, state: state, count: count}
      end)

    jobs =
      Repo.query!(
        "SELECT queue,state,count(*) FROM oban_jobs GROUP BY queue,state ORDER BY queue,state"
      ).rows

    result = %{
      identity: :crypto.hash(:sha256, database <> started) |> Base.encode16(case: :lower),
      version: version,
      max_connections: max_connections,
      ledger: ledger,
      receipts: receipts,
      captures: captures,
      table_bytes: bytes,
      index_bytes: indexes,
      wal_bytes: wal,
      commits: commits,
      tuples_inserted: inserts,
      tuples_updated: updates,
      tuples_deleted: deletes,
      connections: connections,
      jobs: jobs
    }

    if sql_profile?(), do: Map.put(result, :profile, sql_profile()), else: result
  end

  defp sql_profile?, do: System.get_env("IXWAY_WORKLOAD_SQL_PROFILE") == "1"

  # These probes run only in this lane's disposable PostgreSQL database.
  # Never return SQL, parameters, PIDs, bodies or credentials. Statement text
  # is classified inside SQL into a closed set of operation/relation labels.
  defp sql_activity do
    Repo.query!("""
    SELECT coalesce(state,'unknown') AS state,
      coalesce(wait_event_type,'none') AS wait_type, coalesce(wait_event,'none') AS wait,
      cardinality(pg_blocking_pids(pid))>0 AS blocked, count(*) AS backends
    FROM pg_stat_activity WHERE datname=current_database() AND pid<>pg_backend_pid()
      AND backend_type='client backend'
    GROUP BY 1,2,3,4 ORDER BY 1,2,3,4
    """)
    |> result_maps()
  end

  defp sql_profile do
    [[reset, dealloc, captured_at, database_reset]] =
      Repo.query!("""
      SELECT i.stats_reset::text, i.dealloc, clock_timestamp()::text, d.stats_reset::text
      FROM pg_stat_statements_info i CROSS JOIN pg_stat_database d
      WHERE d.datname=current_database()
      """).rows

    tables =
      Repo.query!("""
      SELECT s.relid::text AS id, s.relname AS name, s.n_tup_ins AS inserts,
        s.n_tup_upd AS updates, s.n_tup_hot_upd AS hot_updates, s.n_tup_del AS deletes,
        s.n_dead_tup AS dead_tuples, pg_table_size(s.relid) AS table_bytes,
        pg_indexes_size(s.relid) AS index_bytes,
        (SELECT count(*) FROM pg_index i WHERE i.indrelid=s.relid) AS index_count
      FROM pg_stat_user_tables s WHERE s.schemaname='public' ORDER BY s.relid LIMIT 1001
      """)
      |> result_maps()

    statements =
      Repo.query!("""
      SELECT userid::text || ':' || queryid::text || ':' || toplevel::text AS id,
        stats_since::text AS since, toplevel,
        CASE WHEN query ~* '^\\s*INSERT' THEN 'INSERT'
          WHEN query ~* '^\\s*UPDATE' THEN 'UPDATE'
          WHEN query ~* '^\\s*DELETE' THEN 'DELETE'
          WHEN query ~* '^\\s*SELECT' THEN 'SELECT' ELSE 'other' END AS operation,
        CASE WHEN substring(query FROM '(?i)(?:INSERT INTO|UPDATE|DELETE FROM|FROM) (?:"?public"?\\.)?"?([a-z_]+)')
          = ANY(ARRAY['gateway_requests','ledger_rollups','budget_spend_rollups',
            'spend_rollups','sessions','session_occurrences','content_blocks','capture_chunks',
            'raw_captures','request_blocks','request_input_blocks','block_sequences','request_messages',
            'messages','message_blocks','agents','token_attributions','usage_receipts','oban_jobs'])
          THEN substring(query FROM '(?i)(?:INSERT INTO|UPDATE|DELETE FROM|FROM) (?:"?public"?\\.)?"?([a-z_]+)')
          ELSE 'other' END AS relation,
        calls, total_exec_time AS exec_ms, rows, wal_records, wal_fpi, wal_bytes::bigint,
        shared_blks_hit, shared_blks_read, shared_blks_dirtied, shared_blks_written
      FROM pg_stat_statements WHERE dbid=(SELECT oid FROM pg_database WHERE datname=current_database())
      ORDER BY userid,queryid,toplevel LIMIT 1001
      """)
      |> result_maps()

    %{
      status:
        if(length(tables) > 1000 or length(statements) > 1000, do: "truncated", else: "available"),
      captured_at: captured_at,
      stats_reset: reset,
      database_stats_reset: database_reset,
      dealloc: dealloc,
      tables: tables,
      statements: statements
    }
  end

  defp writer_stages do
    for %{name: "ixway_observe_writer_seconds", labels: labels, count: count, sum: sum} <-
          Ixway.Metrics.snapshot() do
      %{stage: Map.new(labels).stage, count: count, seconds: sum}
    end
  end

  defp result_maps(%{columns: columns, rows: rows}) do
    Enum.map(rows, &Map.new(Enum.zip(columns, &1)))
  end

  def audit do
    owned!()
    chain = Chain.verify()
    rows = Repo.query!("SELECT payload,digest FROM usage_receipts").rows

    invalid =
      Enum.count(rows, fn [payload, digest] ->
        Canonical.digest(payload) != digest
      end)

    [[audits, malformed, uncorrelated]] =
      Repo.query!("""
      SELECT count(*),count(*) FILTER (WHERE action IS NULL OR outcome IS NULL OR
        (event_version>=2 AND (resource_type IS NULL OR occurred_at IS NULL))),
        count(*) FILTER (WHERE correlation_id IS NULL) FROM account_access_audits
      """).rows

    [[underived, missing_findings, attribution_mismatches, session_counts, session_tokens]] =
      Repo.query!(
        """
        WITH input_totals AS (
          SELECT gateway_request_id,sum(tokens) AS tokens FROM token_attributions
          WHERE direction='input' AND superseded_by IS NULL GROUP BY gateway_request_id
        ), members AS (
          SELECT derived_session_id,count(*) AS requests FROM gateway_requests
          WHERE derived_session_id IS NOT NULL GROUP BY derived_session_id
        ), totals AS (
          SELECT r.derived_session_id,sum(a.tokens) AS tokens FROM token_attributions a
          JOIN gateway_requests r ON r.id=a.gateway_request_id
          WHERE a.superseded_by IS NULL GROUP BY r.derived_session_id
        )
        SELECT
          (SELECT count(*) FROM gateway_requests WHERE derived_at IS NULL OR derive_version IS DISTINCT FROM $1),
          (SELECT count(*) FROM gateway_requests WHERE total_input_tokens>0 AND block_count>0 AND attributed_at IS NULL),
          (SELECT count(*) FROM gateway_requests r LEFT JOIN input_totals t ON t.gateway_request_id=r.id
            WHERE r.attribution_budget IS NOT NULL AND r.attribution_budget<>coalesce(t.tokens,0)),
          (SELECT count(*) FROM sessions s LEFT JOIN members m ON m.derived_session_id=s.id
            WHERE s.request_count IS DISTINCT FROM coalesce(m.requests,0)),
          (SELECT count(*) FROM sessions s LEFT JOIN totals t ON t.derived_session_id=s.id
            WHERE coalesce(s.tree_total_tokens,0)<>coalesce(t.tokens,0))
        """,
        [Ixway.Observe.Derive.derive_version()]
      ).rows

    %{
      chain_ok: chain.ok?,
      chain_rows: chain.rows,
      chain_findings: length(chain.findings),
      unverifiable: length(chain.unverifiable),
      receipt_digest_mismatches: invalid,
      access_audits: audits,
      malformed_access_audits: malformed,
      uncorrelated_access_audits: uncorrelated,
      underived: underived,
      missing_findings: missing_findings,
      attribution_mismatches: attribution_mismatches,
      session_count_mismatches: session_counts,
      session_token_mismatches: session_tokens
    }
  end

  def batch_counts do
    owned!()

    Repo.query!("SELECT state,count(*) FROM inference_batch_items GROUP BY state ORDER BY state").rows
    |> Map.new(fn [state, count] -> {state, count} end)
  end

  def batch_diagnostics do
    owned!()

    Repo.query!("SELECT id,credential FROM inference_batches").rows
    |> Enum.frequencies_by(fn [id, credential] ->
      case Cipher.open(credential, Ecto.UUID.load!(id) <> ":credential") do
        {:ok, token} when is_binary(token) ->
          case Keys.authenticate(token) do
            {:ok, _} -> "credential_current"
            {:error, reason} -> Atom.to_string(reason)
            _ -> "credential_invalid"
          end

        {:ok, _} ->
          "credential_missing"

        _ ->
          "credential_open_failed"
      end
    end)
  end

  def enqueue_rekey_control do
    owned!()
    Oban.insert!(RekeyWorker.new(%{})).worker
  end

  def await_background do
    owned!()
    :ok = Ixway.Observe.sync(15_000)
    paused = paused_queues()

    150
    |> wait_jobs(paused)
    |> Map.merge(%{parked: parked_jobs(paused), errored: errored_jobs()})
  end

  # Every job that recorded an error, whatever its state now, so a transient
  # failure that recovered inside the window is still visible. Only code
  # names leave the node: the exception module, a PostgreSQL condition and
  # the first Ixway stack frames. The message text never does; it can carry
  # a request identity or captured content.
  defp errored_jobs do
    Repo.query!("""
    WITH last AS (
      SELECT worker, state, errors[array_length(errors, 1)]->>'error' AS error
      FROM oban_jobs WHERE coalesce(array_length(errors, 1), 0) > 0
    )
    SELECT worker, state,
           substring(error FROM '^\\*\\* \\(([A-Za-z0-9_.]{1,120})\\)'),
           substring(error FROM 'ERROR [0-9A-Z]{5} \\(([a-z_]{1,64})\\)'),
           array_to_string(ARRAY(
             SELECT m[1] || ' ' || m[2]
             FROM regexp_matches(error,
               '\\(ixway [^)]{1,40}\\) ([A-Za-z0-9_/.]{1,200}:[0-9]{1,6}): ([A-Za-z0-9_.!?]{1,200}/[0-9]{1,3})',
               'g') AS m
             LIMIT 4), ' < '),
           count(*)
    FROM last GROUP BY 1, 2, 3, 4, 5 ORDER BY 1, 2, 3, 4, 5
    """).rows
    |> Enum.map(fn [worker, state, exception, condition, frames, count] ->
      %{
        worker: worker,
        state: state,
        last_exception: exception,
        pg_condition: condition,
        frames: frames,
        count: count
      }
    end)
  end

  # Processing is observed separately from SQL/WAL durability and derivation.
  def await_observations do
    owned!()
    %{complete: Ixway.Observe.sync(15_000) == :ok}
  end

  def witness_observations do
    owned!()
    Ixway.Drain.close_admission()
    deadline = System.monotonic_time(:millisecond) + 15_000

    with :ok <- await_quiesced(deadline),
         :ok <-
           Ixway.Gateway.UsagePolicy.drain(max(0, deadline - System.monotonic_time(:millisecond))),
         {:ok, proof} <-
           Ixway.Observe.durable_sync(deadline - System.monotonic_time(:millisecond)) do
      %{complete: true, durability: proof}
    else
      {:error, proof} when is_map(proof) -> %{complete: false, durability: proof}
      _ -> %{complete: false, durability: nil}
    end
  end

  defp await_quiesced(deadline) do
    cond do
      System.monotonic_time(:millisecond) >= deadline ->
        :timeout

      Admission.in_flight() == 0 ->
        :ok

      true ->
        Process.sleep(10)
        await_quiesced(deadline)
    end
  end

  def configure_derive_pause(paused) when is_boolean(paused) do
    owned!()
    opts = [queue: :derive, local_only: true]

    :ok = if paused, do: Oban.pause_queue(Oban, opts), else: Oban.resume_queue(Oban, opts)
    await_derive_queue(paused, 100)
  end

  defp await_derive_queue(_paused, 0), do: false

  defp await_derive_queue(paused, retries) do
    case Oban.check_queue(queue: :derive) do
      %{paused: ^paused, running: running} when not paused or running == [] ->
        true

      _ ->
        Process.sleep(20)
        await_derive_queue(paused, retries - 1)
    end
  end

  def derive_paused do
    owned!()
    match?(%{paused: true, running: []}, Oban.check_queue(queue: :derive))
  end

  def findings_freshness do
    owned!()

    [[total, measured, p99]] =
      Repo.query!("""
      WITH timings AS (
        SELECT EXTRACT(EPOCH FROM (greatest(derived_at, attributed_at) - completed_at)) * 1000
          AS ms
        FROM gateway_requests
        WHERE completed_at IS NOT NULL AND derived_at IS NOT NULL
          AND (attributed_at IS NOT NULL OR NOT
            (coalesce(total_input_tokens, 0) > 0 AND coalesce(block_count, 0) > 0))
      )
      SELECT (SELECT count(*) FROM gateway_requests), count(*) FILTER (WHERE ms >= 0),
        percentile_cont(0.99) WITHIN GROUP (ORDER BY ms) FILTER (WHERE ms >= 0)
      FROM timings
      """).rows

    %{total: total, measured: measured, p99_ms: p99}
  end

  def derivation_status(expected_rows) when is_integer(expected_rows) and expected_rows >= 0 do
    owned!()

    [[database, missing, underived, findings, pending, failed]] =
      Repo.query!(
        """
        SELECT current_database() || ':' ||
          (SELECT oid::text FROM pg_database WHERE datname=current_database()) || ':' ||
          pg_postmaster_start_time()::text,
          (SELECT greatest($2::bigint-count(*),0) FROM gateway_requests),
          (SELECT count(*) FROM gateway_requests
            WHERE derived_at IS NULL OR derive_version IS DISTINCT FROM $1),
          (SELECT count(*) FROM gateway_requests
            WHERE total_input_tokens>0 AND block_count>0 AND attributed_at IS NULL),
          (SELECT count(*) FROM oban_jobs WHERE queue IN ('derive','efficiency')
            AND (state IN ('available','executing','retryable') OR
              (state='scheduled' AND (queue='derive' OR scheduled_at<=clock_timestamp())))),
          (SELECT count(*) FROM oban_jobs WHERE queue IN ('derive','efficiency')
            AND state='discarded')
        """,
        [Ixway.Observe.Derive.derive_version(), expected_rows]
      ).rows

    %{
      database_identity: database,
      missing_ledger_rows: missing,
      underived: underived,
      missing_findings: findings,
      pending_jobs: pending,
      failed_jobs: failed
    }
  end

  # A queue this node starts paused by policy — `extract` with no labeling
  # backend named — runs nothing until an operator changes that policy, so a
  # job on it is parked rather than outstanding: the hourly
  # `Extract.RekeyWorker` cron lands there whenever an arm spans minute 37.
  # Parked jobs are reported separately, never silently dropped. Every
  # qualification node runs the same configuration, so this node's paused
  # set stands for the cohort's. The durability witness closes HTTP admission
  # while workers still consume jobs. A full queue pause exempts no work.
  defp paused_queues do
    queues = Oban.check_all_queues()

    if Enum.any?(queues, &(not &1.paused)) and not Ixway.Observe.Extract.backend_named?() do
      for %{queue: name, paused: true} <- queues, name in [:extract, "extract"], do: "extract"
    else
      []
    end
  end

  @pending_jobs """
  FROM oban_jobs WHERE state='executing' OR (NOT (queue = ANY($1)) AND
    (state IN ('available','retryable') OR
      (state='scheduled' AND (scheduled_at<=clock_timestamp() OR queue='derive'))))
  """

  defp wait_jobs(remaining, paused) do
    [[pending]] = Repo.query!("SELECT count(*) " <> @pending_jobs, [paused]).rows

    cond do
      pending == 0 ->
        %{complete: true, pending: 0}

      remaining == 0 ->
        %{complete: false, pending: pending, jobs: pending_jobs(paused)}

      true ->
        Process.sleep(100)
        wait_jobs(remaining - 1, paused)
    end
  end

  defp parked_jobs([]), do: []

  defp parked_jobs(paused) do
    Repo.query!(
      """
      SELECT queue, worker, state, count(*) FROM oban_jobs
      WHERE queue = ANY($1) AND state IN ('available','scheduled','retryable')
      GROUP BY 1, 2, 3 ORDER BY 1, 2, 3
      """,
      [paused]
    ).rows
    |> Enum.map(fn [queue, worker, state, count] ->
      %{queue: queue, worker: worker, state: state, count: count}
    end)
  end

  # What did not drain, without args or error text: either can carry a
  # request identity or captured content. The last error's exception module
  # (`** (Postgrex.Error) ...` gives `Postgrex.Error`) is a code name, so it
  # stays; the message after it does not.
  defp pending_jobs(paused) do
    Repo.query!(
      """
      SELECT queue, worker, state, attempt, coalesce((meta->>'snoozed')::int, 0),
             coalesce(array_length(errors, 1), 0),
             substring(errors[array_length(errors, 1)]->>'error'
                       FROM '^\\*\\* \\(([A-Za-z0-9_.]{1,120})\\)'),
             count(*)
      #{@pending_jobs}
      GROUP BY 1, 2, 3, 4, 5, 6, 7 ORDER BY 1, 2, 3, 4, 5, 6, 7
      """,
      [paused]
    ).rows
    |> Enum.map(fn [queue, worker, state, attempt, snoozed, errors, exception, count] ->
      %{
        queue: queue,
        worker: worker,
        state: state,
        attempt: attempt,
        snoozed: snoozed,
        errors: errors,
        last_exception: exception,
        count: count
      }
    end)
  end

  # Offboards the service key's custodian: the account is closed. A service
  # key outlives its custodian's *suspension* (it keeps working and is
  # flagged for reassignment), so suspension does not fence it. Closing the
  # account must still fence it on every node.
  def disable_custodian do
    owned!()
    user = Repo.get!(User, :persistent_term.get({__MODULE__, :user}))

    {:ok, _} =
      Access.update_user(
        Access.deployment_operator(),
        user.id,
        %{status: "closed"},
        user.access_version
      )

    :ok
  end

  def drain do
    owned!()
    status = RuntimeLifecycle.status()

    {:ok, _} =
      RuntimeLifecycle.begin(%{
        "operation_id" => Ecto.UUID.generate(),
        "node_instance" => status["node_instance"],
        "deadline_ms" => System.system_time(:millisecond) + 20_000
      })

    wait_drain(200)
  end

  defp wait_drain(0), do: RuntimeLifecycle.durability_status()

  defp wait_drain(tries) do
    case RuntimeLifecycle.durability_status() do
      %{"phase" => "draining"} ->
        Process.sleep(100)
        wait_drain(tries - 1)

      status ->
        status
    end
  end

  defp integers(path) do
    case File.read(path) do
      {:ok, bytes} ->
        bytes
        |> String.split("\n", trim: true)
        |> Map.new(fn line ->
          [key, value] = String.split(line, " ", parts: 2)
          {key, String.to_integer(value)}
        end)

      _ ->
        nil
    end
  end

  defp number(path) do
    case File.read(path) do
      {:ok, bytes} -> String.to_integer(String.trim(bytes))
      _ -> nil
    end
  end

  defp owned! do
    run = System.fetch_env!("IXWAY_WORKLOAD_RUN")
    true = Regex.match?(~r/\A[a-z0-9]{8,24}\z/, run)
    [[database]] = Repo.query!("SELECT current_database()").rows
    true = String.starts_with?(database, "ixway_workload_" <> run <> "_")
    true = System.get_env("IXWAY_WORKLOAD_DATABASE") == database
    :ok
  end
end
