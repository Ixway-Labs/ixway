defmodule Ixway.Observe.Writer do
  @moduledoc """
  The single writer per chain, and the only thing in the observation plane
  that has to be serialized.

  The tamper-evident ledger hashes each row over its predecessor, and
  `unique_index(gateway_requests, [:chain_id, :chain_seq])` makes two
  concurrent writers collide by construction. So `Ixway.Observe.Pipeline` runs
  its processors concurrently and pins its batcher to one, and that batcher
  calls here.

  Everything that does *not* need the chain — usage, pricing, counterfactuals,
  row assembly — happened already, in `Ixway.Observe.Settlement`, on whichever
  processor picked the message up.

  ## Two orderings that are load-bearing

  **The chain advances the instant the ledger insert commits, before any
  dependent work.** Doing it the other way round is how ingest wedges: a
  failing side effect leaves `seq` behind the database, and every later row
  then collides on the unique index forever — the proxy keeps serving while
  nothing is recorded or billed.

  **The chain is stamped only over rows that will insert.** `insert_all` over
  a batch returns a count rather than per-row conflict information, and a
  row stamped into the chain that then fails to insert is exactly how the
  chain gaps. So a batch first sets aside the envelopes the ledger already
  holds, stamps the rest in order, and inserts them as one statement in one
  transaction — one commit, one WAL flush (ADR-0143) — checking that every
  stamped row inserted. When one did not, or Postgres refused the batch, the
  transaction rolls back, the in-memory chain is left where it was, and the
  batch goes again a row at a time, where the `{1, _}` signal is per row and
  a poison row costs only itself. The side effects that used to run per row
  — block storage, the derive enqueue — run once per batch.

  ## Storage fans out; derive waits for it

  The chain is the only thing that needs one process, and it was the smallest
  part of the work: the load lane measured the ledger insert at 4%
  of the writer's time and block storage plus raw capture at 95%, with the
  writer 99% busy — the node's settlement ceiling (ADR-0143). So a committed
  batch's blocks, captures and declared MCP servers (ADR-0296) are stored
  across `observe.write_concurrency`
  connections at once, each group of requests on its own task, and only after
  every group has returned are derive and the other readers of those rows
  told. That ordering is load-bearing: accretion re-walks the capture and the
  prefix graph reads the block rows, and a derive job that ran first would
  settle a request that was not there yet — as a root, for good. The serial
  writer used to enqueue derive before the capture was written; that race is
  closed rather than widened.

  Spend and rate-limit accounting move the other way, to straight after the
  ledger commit: they are ETS writes that admission reads, and waiting for a
  batch's bodies to be stored first only let an over-budget key through for
  longer.

  The fan-out runs after the ledger's pinned checkout is returned. A task
  cannot share the writer's connection, and under the test sandbox's shared
  mode a task waiting on a checkout the writer holds would deadlock it.

  ## Fencing

  `chain_id` is the node name plus a per-boot suffix. Two writers
  sharing a bare node name — two undistributed replicas behind a load
  balancer, or old and new instances overlapping in a rolling restart — used
  to resume the same chain and coin-flip-drop each other's rows on the
  `(chain_id, chain_seq)` unique index, silently. With the suffix each boot
  writes its own chain; `mix ixway.verify_chain` already audits every chain.
  """

  use GenServer

  import Ecto.Query

  require Logger

  alias Ixway.Drain

  alias Ixway.Gateway.{
    Admission,
    Budget,
    ClusterDeltas,
    Key,
    RateLimit,
    StoredResponses,
    Utilization,
    WaitEstimate
  }

  alias Ixway.Gateway.Routing.CacheEvidence
  alias Ixway.Metrics

  alias Ixway.Observe.{
    Blocks,
    CaptureBody,
    CaptureCodec,
    Chain,
    DeriveBatch,
    Durability,
    Envelope,
    InputTokens,
    Progress,
    Rollups,
    Settlement,
    Spend
  }

  alias Ixway.Observe.Durability.Probe
  alias Ixway.Observe.Extract.Ephemeral
  alias Ixway.Observe.ObservedModels
  alias Ixway.Observe.Pipeline.Producer
  alias Ixway.Observe.Routing.Handoff
  alias Ixway.Observe.UsageReceipts
  alias Ixway.Operability.Webhooks
  alias Ixway.Operator.Settings
  alias Ixway.Pricing
  alias Ixway.Pricing.BilledMode
  alias Ixway.Repo

  alias Ixway.Routing.Intelligence.Worker, as: SystemOneWorker

  alias Ixway.Security.Credentials
  alias Postgrex.Error, as: PostgresError

  @doc "Starts the serialized ledger writer with the supplied options."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts) do
    # hibernate_after: each commit call carries a batch of settlements whose
    # decoded blocks and refc body references land on this heap; a quiet
    # writer GCing rarely would pin those binaries long after the batch
    # settled. Hibernation forces the release.
    GenServer.start_link(__MODULE__, opts, name: __MODULE__, hibernate_after: 15_000)
  end

  @doc """
  Chain-stamps, persists, and announces a batch of prepared settlements.

  `{:error, :db_unavailable}` means Postgres is unreachable and *nothing* was
  settled — the caller owns the batch and should retry it (idempotency keys
  make re-commit of a partially persisted batch safe). `{:error, :pool_busy}`
  means the same for the batch, but the cause is this node's own connection
  pool timing out a checkout while Postgres is up — see `failure/1`. The writer never
  crashes on an unreachable database: its supervisor restart intensity is
  shared with the whole node, and exceeding it shuts down the ETS hot path
  that was engineered to survive without Postgres.
  """
  @spec commit(settlements :: [Settlement.t()], timeout :: timeout()) ::
          :ok | {:error, :db_unavailable | :pool_busy}
  def commit(settlements, timeout \\ 30_000) do
    GenServer.call(__MODULE__, {:commit, settlements}, timeout)
  end

  @doc """
  Records that `count` envelopes left the pipeline without reaching the writer.

  Failures still have to move the settled counter or `Ixway.Observe.sync/0`
  waits for rows that are never coming.
  """
  @spec failed(count :: pos_integer()) :: :ok
  def failed(count), do: GenServer.cast(__MODULE__, {:failed, count})

  @doc false
  @spec register_source(pid :: pid()) :: :ok
  def register_source(pid), do: GenServer.cast(__MODULE__, {:durability_source, pid})

  @doc """
  Waits for aggregate processing progress, including failed envelopes.

  Later accepted envelopes may settle ahead of an earlier one. This is not a
  prefix or durability proof. Use `durable_sync/1` with closed admission and a
  quiesced producer set for a separately result-bearing persistence check.
  """
  @spec sync(timeout :: timeout()) :: :ok
  def sync(timeout \\ 30_000) do
    GenServer.call(__MODULE__, {:sync, Progress.accepted()}, timeout)
  end

  @doc "Wait for independently witnessed durability of this node's fixed, quiesced cohort."
  @spec durable_sync(timeout :: pos_integer()) :: {:ok, map()} | {:error, map()}
  def durable_sync(timeout \\ 30_000)

  def durable_sync(timeout) when is_integer(timeout) and timeout in 1..120_000 do
    deadline = System.monotonic_time(:millisecond) + timeout

    with false <- Repo.in_transaction?(),
         {:ok, checkpoint} <- GenServer.call(__MODULE__, :durability_checkpoint, timeout) do
      await_durability(checkpoint, deadline)
    else
      true -> Durability.unconfirmed(:outer_transaction)
      error -> error
    end
  rescue
    # The result-bearing public boundary also refuses a stopped Repo. No
    # database/process absence is interpreted as an empty durable cohort.
    _ in RuntimeError -> Durability.unconfirmed(:sql_fence_unavailable)
  catch
    :exit, _ -> Durability.unconfirmed(:writer_unavailable)
  end

  def durable_sync(_), do: Durability.unconfirmed(:invalid_timeout)

  defp await_durability(checkpoint, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining > 0 do
      case GenServer.call(__MODULE__, {:durability_status, checkpoint}, remaining) do
        {:ready, proof} ->
          confirm_durability(checkpoint, proof, deadline)

        :pending ->
          Process.sleep(min(10, remaining))
          await_durability(checkpoint, deadline)

        error ->
          error
      end
    else
      Durability.unconfirmed(:processing_timeout, checkpoint)
    end
  end

  defp confirm_durability(checkpoint, proof, deadline) do
    cohort = %{coverage_epoch: proof.epoch, cohort_size: checkpoint.target}

    with :ok <- Probe.flush(proof.database, proof.lsn, deadline, cohort),
         remaining when remaining > 0 <- deadline - System.monotonic_time(:millisecond),
         {:ready, current} <-
           GenServer.call(__MODULE__, {:durability_status, checkpoint}, remaining) do
      Durability.result(current, checkpoint.target)
    else
      {:error, reason} when is_atom(reason) -> Durability.unconfirmed(reason, checkpoint)
      {:error, _} = error -> error
      _ -> Durability.unconfirmed(:processing_timeout, checkpoint)
    end
  end

  @doc "The chain id this writer stamps rows with: node name plus a per-boot fencing suffix."
  @spec chain_id() :: String.t()
  def chain_id, do: GenServer.call(__MODULE__, :chain_id)

  @impl true
  def init(_opts) do
    Progress.setup()
    Process.flag(:trap_exit, true)
    continuous? = not :persistent_term.get({__MODULE__, :durability_started}, false)
    :persistent_term.put({__MODULE__, :durability_started}, true)
    proof = Durability.new(Progress.identity(), continuous?)
    :ok = Durability.attach(proof)

    # See "Fencing" in the moduledoc for why the suffix exists.
    chain_id =
      Atom.to_string(node()) <>
        "#" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

    # Database-free init: the chain position loads lazily (warmed here when
    # the database is up, retried at the next commit when it is not). Loading
    # in init crash-looped the writer through a Postgres outage until the
    # root supervisor's restart intensity took the whole node down.
    {:ok,
     %{
       chain_id: chain_id,
       chain: :not_loaded,
       waiters: [],
       proof: proof,
       producer: nil,
       producer_ref: nil
     }, {:continue, :warm_chain}}
  end

  @impl true
  def handle_continue(:warm_chain, state) do
    # ADR-0083 decision 3: the observed catalogue reaches the request path's
    # ETS descriptors here, because here is where this module's own table
    # gets read at boot and because the read must not happen inside
    # `Ixway.Gateway.Capability` — `.reach.exs` forbids `Ixway.Gateway.*` a
    # `Repo` call, and `Ixway.Observe.ObservedModels` is the seam that keeps
    # it legal. Tolerant of a down database for the same reason the chain
    # warm above it is: a missing descriptor lets requests through
    # (`supports?/3`), a crash-looping writer does not.
    if Application.get_env(:ixway, :warm_caches, true), do: ObservedModels.warm()

    case load_chain_state(state.chain_id) do
      {:ok, chain} -> {:noreply, %{state | chain: chain}}
      {:error, _unreachable} -> {:noreply, state}
    end
  end

  @impl true
  def handle_call({:commit, settlements}, _from, state) do
    case ensure_chain(state) do
      {:ok, state} ->
        try do
          started = System.monotonic_time()
          plan = Probe.plan(settlements)
          # One pinned connection for every ledger insert in the batch — the
          # moduledoc's "one checkout for many rows", made real.
          {state, inserted} = Repo.checkout(fn -> commit_batch(settlements, state) end)
          batch_side_effects(inserted)

          count = length(settlements)
          cohort = %{coverage_epoch: state.proof.epoch, batch_size: count}
          witness = timed(:witness, fn -> Probe.batch(plan, cohort) end)
          state = %{state | proof: Durability.record(state.proof, witness, count)}

          record_stage(:batch, started)
          Progress.settle(length(settlements))
          {:reply, :ok, notify_waiters(state)}
        rescue
          exception in DBConnection.ConnectionError ->
            {:reply, {:error, failure(exception)}, defer_commit(state, exception)}
        catch
          {:db_unavailable, exception} ->
            {:reply, {:error, failure(exception)}, defer_commit(state, exception)}
        end

      :db_unavailable ->
        {:reply, {:error, :db_unavailable}, state}
    end
  end

  def handle_call(:chain_id, _from, state), do: {:reply, state.chain_id, state}

  def handle_call(:durability_checkpoint, _from, state) do
    checkpoint = %{
      writer: self(),
      epoch: state.proof.epoch,
      progress: Progress.identity(),
      producer: state.producer,
      target: Progress.accepted(),
      emitted: Progress.emitted()
    }

    response =
      case durability_source(state, checkpoint) do
        :ok -> {:ok, checkpoint}
        {:error, reason} -> Durability.unconfirmed(reason, checkpoint)
      end

    {:reply, response, state}
  end

  def handle_call({:durability_status, checkpoint}, _from, state) do
    response =
      case durability_source(state, checkpoint) do
        :ok -> durability_progress(state, checkpoint)
        {:error, reason} -> Durability.unconfirmed(reason, checkpoint)
      end

    {:reply, response, state}
  end

  def handle_call({:sync, target}, from, state) do
    if Progress.settled() >= target do
      {:reply, :ok, state}
    else
      {:noreply, %{state | waiters: [{target, from} | state.waiters]}}
    end
  end

  @impl true
  def handle_cast({:failed, count}, state) do
    state = %{state | proof: Durability.dropped(state.proof, count)}
    Progress.settle(count)
    {:noreply, notify_waiters(state)}
  end

  def handle_cast({:durability_source, pid}, state) do
    if state.producer_ref, do: Process.demonitor(state.producer_ref, [:flush])
    continuous = is_nil(state.producer) or state.producer == pid
    proof = %{state.proof | continuity: state.proof.continuity and continuous}
    {:noreply, %{state | producer: pid, producer_ref: Process.monitor(pid), proof: proof}}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, %{producer_ref: ref} = state),
    do:
      {:noreply,
       %{state | producer: nil, producer_ref: nil, proof: %{state.proof | continuity: false}}}

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def terminate(_, _state), do: Durability.detach()

  defp durability_source(state, checkpoint) do
    with :ok <- quiesced(),
         :ok <- continuous_writer(state, checkpoint),
         :ok <- continuous_progress(state, checkpoint) do
      available_source(state, checkpoint)
    end
  end

  defp quiesced do
    if Drain.admission_closed?() and Admission.in_flight() == 0,
      do: :ok,
      else: {:error, :producer_not_quiesced}
  end

  defp continuous_writer(state, checkpoint) do
    if checkpoint.writer == self() and checkpoint.epoch == state.proof.epoch,
      do: :ok,
      else: {:error, :writer_changed}
  end

  defp continuous_progress(state, checkpoint) do
    cond do
      not state.proof.continuity or state.proof.progress != checkpoint.progress or
          checkpoint.progress != Progress.identity() ->
        {:error, :pipeline_changed}

      checkpoint.emitted != checkpoint.target ->
        {:error, :emission_gap}

      true ->
        :ok
    end
  end

  defp available_source(state, checkpoint) do
    attached =
      Enum.any?(
        :telemetry.list_handlers(Ixway.Observe.event()),
        &(&1.id == Producer.telemetry_handler_id())
      )

    if is_nil(state.producer) or state.producer != checkpoint.producer or
         state.producer != Producer.identity() or
         not Process.alive?(state.producer) or not attached do
      {:error, :source_unavailable}
    else
      :ok
    end
  end

  defp durability_progress(state, checkpoint) do
    settled = Progress.settled()

    cond do
      Progress.accepted() != checkpoint.target or Progress.emitted() != checkpoint.emitted ->
        Durability.unconfirmed(:cohort_changed, checkpoint)

      settled > checkpoint.target or state.proof.processed > checkpoint.target ->
        Durability.unconfirmed(:counter_mismatch, checkpoint)

      settled == checkpoint.target and state.proof.processed == checkpoint.target ->
        {:ready, state.proof}

      true ->
        :pending
    end
  end

  defp notify_waiters(state) do
    settled = Progress.settled()

    {ready, waiting} = Enum.split_with(state.waiters, fn {target, _from} -> settled >= target end)
    Enum.each(ready, fn {_target, from} -> GenServer.reply(from, :ok) end)

    %{state | waiters: waiting}
  end

  ## Chain

  @doc false
  # A checkout that timed out in the pool is not an outage. The pool is shared
  # with every Oban worker and every dashboard read, so under load it queues
  # this writer behind them while Postgres answers fine — and the caller used
  # to count that as unreachable and drop the batch after ~21s, losing settled
  # (billable) requests with the database up. The caller waits a busy pool out.
  @spec failure(exception :: Exception.t()) :: :db_unavailable | :pool_busy
  def failure(%DBConnection.ConnectionError{reason: :queue_timeout}), do: :pool_busy
  def failure(_exception), do: :db_unavailable

  defp defer_commit(state, exception) do
    Logger.warning(
      "observe commit deferred (#{failure(exception)}): " <> failure_label(exception)
    )

    # Rows persisted before the failure advanced the chain in Postgres but
    # not reliably here — forget the in-memory position and re-derive from
    # the database (the only source of truth) on the retry. Idempotency keys
    # make the re-commit of those rows a no-op.
    %{state | chain: :not_loaded}
  end

  defp ensure_chain(%{chain: :not_loaded} = state) do
    case load_chain_state(state.chain_id) do
      {:ok, chain} -> {:ok, %{state | chain: chain}}
      {:error, _unreachable} -> :db_unavailable
    end
  end

  defp ensure_chain(state), do: {:ok, state}

  defp load_chain_state(chain_id) do
    last =
      Repo.one(
        from r in "gateway_requests",
          where: r.chain_id == ^chain_id,
          order_by: [desc: r.chain_seq],
          limit: 1,
          select: %{seq: r.chain_seq, hash: r.row_hash}
      )

    case last do
      nil -> {:ok, %{chain_id: chain_id, seq: 0, prev_hash: nil}}
      %{seq: seq, hash: hash} -> {:ok, %{chain_id: chain_id, seq: seq, prev_hash: hash}}
    end
  rescue
    # No sandbox owner (a test emitting outside checkout): the old fresh-chain
    # fallback, so those commits keep their historic drop-per-row behavior
    # instead of parking the batcher in a retry loop.
    _exception in DBConnection.OwnershipError ->
      {:ok, %{chain_id: chain_id, seq: 0, prev_hash: nil}}

    # Postgres unreachable: report rather than raise. Raising here inside a
    # rescue is exactly the path that terminated the writer and, through
    # restart intensity, the node.
    exception in DBConnection.ConnectionError ->
      {:error, exception}
  end

  # Runs on the pinned connection. Ledger inserts stay per-row (the chain
  # needs the per-row conflict signal); everything batchable happens once
  # afterwards, over the rows that actually inserted.
  defp commit_batch(settlements, state) do
    {state, inserted} =
      timed(:ledger, fn ->
        case in_one_transaction(settlements, state) do
          {:ok, committed} -> committed
          _refused_or_raced -> row_by_row(settlements, state)
        end
      end)

    {state, Enum.reverse(inserted)}
  end

  # One statement and one commit — so one WAL flush — for the whole batch.
  # Each row used to be its own round trip into a table with thirty indexes,
  # committing on its own and waiting on its own flush; at the load lane's
  # 1,000 sessions that made the ledger, the one step that must be serial,
  # 35% of the writer's time (ADR-0143).
  #
  # The chain needs to know which rows insert before it stamps the next one,
  # which is why this used to go a row at a time. So the envelopes already in
  # the ledger — a retried batch re-commits the rows that landed, and one
  # batch can carry an envelope twice — are set aside first, and the rest are
  # stamped in order and inserted together. If fewer insert than were
  # stamped, another writer settled one of them in between and the chain
  # stamped over it would gap: the transaction rolls back and the batch goes
  # a row at a time instead.
  #
  # So does a batch Postgres refuses: a refused row aborts everything after it
  # in the transaction, and a row at a time it costs only itself, loudly, as
  # it always has.
  @ledger_chunk 200

  defp in_one_transaction(settlements, state) do
    Repo.transaction(fn ->
      {state, stamped} =
        settlements
        |> unsettled()
        |> Enum.reduce({state, []}, fn settlement, {state, stamped} ->
          row = stamp(settlement, state.chain)
          {advance(state, row), [{settlement, row} | stamped]}
        end)

      inserted =
        stamped
        |> Enum.reverse()
        |> Enum.map(fn {_settlement, row} -> row end)
        |> Enum.chunk_every(@ledger_chunk)
        |> Enum.reduce(0, fn rows, count -> count + elem(insert(rows), 0) end)

      if inserted == length(stamped) do
        UsageReceipts.insert!(stamped)
        {state, stamped}
      else
        Repo.rollback(:raced)
      end
    end)
  rescue
    exception in DBConnection.ConnectionError ->
      throw({:db_unavailable, exception})

    exception ->
      Logger.warning(
        "observe batch of #{length(settlements)} refused as a whole " <>
          "(#{inspect(exception.__struct__)}); inserting its rows one at a time"
      )

      :refused
  end

  defp row_by_row(settlements, state) do
    Enum.reduce(settlements, {state, []}, fn settlement, {state, inserted} ->
      persist(settlement, state, inserted)
    end)
  end

  defp stamp(%Settlement{} = settlement, chain), do: Chain.stamp(settlement.fields, chain)

  defp unsettled(settlements) do
    keys = Enum.map(settlements, & &1.fields.idempotency_key)

    settled =
      Repo.all(
        from r in "gateway_requests",
          where: r.idempotency_key in type(^keys, {:array, :binary}),
          select: r.idempotency_key
      )
      |> MapSet.new()

    settlements
    |> Enum.reject(&MapSet.member?(settled, &1.fields.idempotency_key))
    |> Enum.uniq_by(& &1.fields.idempotency_key)
  end

  defp insert(rows) when is_list(rows) do
    Repo.insert_all("gateway_requests", rows,
      on_conflict: :nothing,
      conflict_target: :idempotency_key
    )
  end

  defp insert(row), do: insert([row])

  defp insert_with_receipt(settlement, row) do
    if UsageReceipts.enabled?() do
      {:ok, result} =
        Repo.transaction(fn -> insert_receipt(settlement, row) end)

      result
    else
      insert(row)
    end
  end

  defp insert_receipt(settlement, row) do
    result = insert(row)
    if elem(result, 0) == 1, do: UsageReceipts.insert!([{settlement, row}])
    result
  end

  defp advance(state, row),
    do: %{state | chain: %{state.chain | seq: row.chain_seq, prev_hash: row.row_hash}}

  # Per-stage time on `/metrics` (`ixway_observe_writer_seconds`). The writer
  # is serial, so the stages of a batch add up to how many envelopes a second
  # this node can settle — the number the load lane found binding once the
  # database stopped being.
  defp timed(stage, fun) do
    started = System.monotonic_time()

    try do
      fun.()
    after
      record_stage(stage, started)
    end
  end

  # `storage` is the fan-out's wall time; `blocks` and `raw_capture` are
  # summed over its tasks, so beside it they read as connection-seconds.
  defp record_stage(stage, started) do
    seconds =
      System.convert_time_unit(System.monotonic_time() - started, :native, :microsecond) / 1.0e6

    Metrics.observe("ixway_observe_writer_seconds", [stage: stage], seconds)
  end

  defp persist(%Settlement{} = settlement, state, inserted) do
    row = stamp(settlement, state.chain)

    case insert_with_receipt(settlement, row) do
      {1, _returned} ->
        {advance(state, row), [{settlement, row} | inserted]}

      {0, _returned} ->
        # Duplicate envelope (idempotency): nothing inserted, chain unmoved.
        {state, inserted}
    end
  rescue
    # Infrastructure down is a batch-level condition, not a poison row: hand
    # the whole batch back to the caller for retry instead of dropping every
    # row of it one by one.
    exception in DBConnection.ConnectionError ->
      throw({:db_unavailable, exception})

    exception ->
      # One bad settlement must not take down ingest — but a dropped row is a
      # billing loss, so it is loud, and the chain position is re-derived from
      # Postgres so the failure cannot cascade into every subsequent request.
      Logger.error(
        "observe persist failed (request not recorded): " <>
          failure_label(exception)
      )

      :telemetry.execute([:ixway, :observe, :envelope_dropped], %{count: 1}, %{
        reason: exception.__struct__
      })

      {resync_chain(state), inserted}
  end

  # An insert that raised may or may not have committed, so the in-memory chain
  # position is no longer trustworthy. Re-derive from Postgres — the only
  # source of truth, and what makes a poison envelope a single lost row rather
  # than a permanently dead ingest path.
  defp resync_chain(state) do
    case load_chain_state(state.chain_id) do
      {:ok, %{seq: seq} = reloaded} when seq >= state.chain.seq -> %{state | chain: reloaded}
      _stale_or_unreachable -> state
    end
  end

  ## Side effects — independent of the ledger rows and of each other

  defp batch_side_effects([]), do: :ok

  defp batch_side_effects(inserted) do
    endpoints = isolate(:webhook_endpoints, fn -> crossing_endpoints(inserted) end)

    # What admission reads comes first: ETS, per row, and nothing below it
    # depends on it.
    Enum.each(inserted, fn {%Settlement{envelope: envelope} = settlement, row} ->
      isolate(:spend, fn ->
        # A partial row's floor counts toward the window (ADR-0277 decision 5).
        record_spend(
          endpoints,
          envelope.key,
          BilledMode.budget_usd(settlement.costing),
          envelope.requested_at
        )
      end)

      isolate(:rate_limit, fn ->
        record_rate_limits(endpoints, envelope.key, settlement.usage, envelope.requested_at)
      end)

      isolate(:wait_estimate, fn -> observe_duration(envelope) end)
      isolate(:stored_responses, fn -> record_stored(envelope, row) end)
    end)

    # Batch-level: one fixed set of statements for the whole batch's blocks
    # (see Blocks.Store.put_batch/1), rollup increments, and derive jobs,
    # instead of three-plus statements per row. Isolation is
    # correspondingly batch-granular — a failure here loses the batch's
    # blocks, buckets, or jobs, loudly, never the ledger rows. The rollups
    # and the storage fan out together, and both finish before the tail
    # broadcasts, so any row a dashboard hears about is already inside the
    # figures a reconcile would read; storage finishes before anything that
    # reads the stored rows — see the moduledoc.
    fan_out(inserted)
    # Tokens and spend for `/metrics`. Here rather than on the request path
    # because this is the first moment either number exists — see
    # `Ixway.Metrics.Ledger`.
    isolate(:metrics, fn -> Metrics.Ledger.record_batch(inserted) end)

    isolate(:cache_evidence, fn ->
      CacheEvidence.record_batch(for {_settlement, row} <- inserted, do: row)
    end)

    isolate(:execution_correlation, fn ->
      Ixway.Execution.Store.correlate_gateway_rows(for {_settlement, row} <- inserted, do: row)
    end)

    # ADR-0283: the deferred routing judges read these projections before
    # storage, so they are held before any judge job can be scheduled.
    isolate(:routing_handoff, fn ->
      Enum.each(inserted, fn {%Settlement{routing_handoff: offer}, row} ->
        Handoff.put(offer, row.id)
      end)
    end)

    # Captures are committed: typed judgments can begin before accretion.
    # Derive repeats this idempotent scheduling as a repair path.
    isolate(:system_one, fn ->
      Enum.each(inserted, fn {_settlement, row} ->
        SystemOneWorker.maybe_schedule(row)
      end)
    end)

    isolate(:derive, fn ->
      DeriveBatch.enqueue(inserted)
    end)

    # ADR-0083 decision 3: one upsert for the whole batch's `fail_open`
    # dispatches. Here rather than in accretion, which sees only in-thread,
    # uninterrupted requests — this is a log of what clients sent, and a
    # `count_tokens` probe naming a model ixway has never heard of is exactly
    # the kind of thing an operator needs listed.
    isolate(:observed_models, fn ->
      ObservedModels.record_batch(for {_settlement, row} <- inserted, do: row)
    end)

    # The ephemeral tier's labeling task, started here because this is the
    # first moment the ledger row its anchor points at exists (ADR-0073). The
    # digest was built in the processor, `N` wide; all this does is
    # `start_child`, so the single writer never waits on a backend — and the
    # task is refused rather than queued when the one labeling slot is taken.
    isolate(:ephemeral_extraction, fn ->
      # Traffic whose bodies are stored is the stored tier's: it labels the
      # same digests from content, so labeling here too would race it for
      # one memo entry and spend the slot twice (ADR-0279).
      Enum.each(inserted, fn {%Settlement{ephemeral_turn: turn, envelope: envelope}, row} ->
        Ephemeral.dispatch(turn, row.id, captured?: capture_allowed?(envelope))
      end)
    end)

    Enum.each(inserted, fn {%Settlement{envelope: envelope} = settlement, row} ->
      isolate(:tail, fn -> broadcast_tail(row, settlement.usage, envelope.key) end)
    end)
  end

  # A task per group of requests, each on its own connection, and one for
  # each rollup beside them. The groups are disjoint, so no two tasks write
  # the same `request_blocks` or `raw_captures` row, and a content block two
  # groups both carry is an `ON CONFLICT DO NOTHING` in hash order. The
  # rollups write only their own tables. A concurrency of one keeps it all on
  # the writer, in turn, with no task to start.
  #
  # Each task is handed its own work, never a closure over the batch: a
  # closure's environment is copied to every task, and a settlement carries
  # its whole block walk. The rollups read only the ledger row and the key,
  # so they get the batch without its blocks.
  @storage_timeout_ms 20_000

  defp fan_out(inserted) do
    started = System.monotonic_time()
    concurrency = Settings.value!("observe.write_concurrency")
    light = Enum.map(inserted, fn {settlement, row} -> {without_blocks(settlement), row} end)

    work =
      [{:rollups, light}, {:spend_rollups, light}] ++
        Enum.map(groups(inserted, concurrency), &{:store, &1})

    if concurrency == 1 do
      Enum.each(work, &perform/1)
    else
      __MODULE__.TaskSupervisor
      |> Task.Supervisor.async_stream_nolink(work, &perform/1,
        max_concurrency: length(work),
        ordered: false,
        timeout: @storage_timeout_ms,
        on_timeout: :kill_task
      )
      |> Enum.each(&storage_result/1)
    end

    record_stage(:storage, started)
  end

  defp without_blocks(%Settlement{} = settlement),
    do: %{settlement | blocks: [], response_blocks: [], ephemeral_turn: nil}

  defp perform({:rollups, inserted}),
    do: isolate(:rollups, fn -> Rollups.apply_batch(inserted) end)

  # A separate isolation from the ledger buckets on purpose: the spend
  # dimensions are four more upserts, and a failure in them must cost this
  # batch's *slices*, not the window figures every dashboard reads.
  defp perform({:spend_rollups, inserted}),
    do: isolate(:spend_rollups, fn -> Spend.apply_batch(inserted) end)

  defp perform({:store, group}), do: store_group(group)

  defp groups([], _concurrency), do: []

  defp groups(inserted, concurrency) do
    Enum.chunk_every(inserted, ceil(length(inserted) / concurrency))
  end

  # `isolate/2` rescues inside the task, so an exit here is a kill — the
  # timeout, or something outside Elixir's reach. Its rows' blocks and
  # captures are lost, loudly, exactly as a failed stage loses them.
  defp storage_result({:ok, _stored}), do: :ok

  defp storage_result({:exit, _reason}) do
    Logger.error("observe storage task exited")
    :telemetry.execute([:ixway, :observe, :side_effect_failed], %{count: 1}, %{stage: :storage})
  end

  # The checkout itself can fail — a pool timing out under load. That must
  # cost this group's storage and nothing else: raised on the writer, it would
  # defer the commit, and the retry finds every ledger row already inserted
  # and so never stores their blocks at all.
  defp store_group(group) do
    # Capture byte work does not hold a pool connection. Keep its failure
    # isolated from blocks, as it was when it ran after the block write.
    prepared = isolate(:capture_prepare, fn -> prepare_captures(group) end)

    Repo.checkout(fn ->
      isolate(:blocks, fn -> store_blocks_batch(group) end)
      if is_map(prepared), do: store_captures(prepared)
      isolate(:mcp_servers, fn -> store_mcp_servers(group) end)
    end)
  rescue
    exception ->
      Logger.error("observe storage failed: #{failure_label(exception)}")

      :telemetry.execute([:ixway, :observe, :side_effect_failed], %{count: 1}, %{stage: :storage})
      :error
  end

  # ADR-0144: a group's captures are prepared first — each request body cut
  # into content-addressed chunks — so their chunks go in as one upsert
  # before any row that lists them. A capture whose chunks could not be
  # stored is not written: a row naming chunks that do not exist would read
  # as a body gone missing, which is worse than a capture never taken. The
  # rows themselves stay isolated one by one, as they always were.
  #
  # One clock for the group: a chunk is dated the day of the capture that
  # references it, which is what `Retention.sweep_capture_chunks/1` relies on
  # — two clocks straddling midnight would date the chunk a day early.
  defp prepare_captures(group) do
    now = DateTime.utc_now()

    captures =
      for {%Settlement{envelope: envelope}, row} <- group, capture_allowed?(envelope) do
        capture(envelope, row.id, now)
      end

    # A prepared capture and every chunk it names share this exact clock.
    %{captures: captures, day: DateTime.to_date(now)}
  end

  defp store_captures(%{captures: captures, day: day}) do
    stored =
      isolate(:raw_capture, fn ->
        without_flush(fn ->
          captures
          |> Enum.flat_map(& &1.chunks)
          |> CaptureBody.put_chunks(day)
        end)
      end)

    if match?({:ok, _written}, stored), do: insert_captures(Enum.map(captures, & &1.row))
    :ok
  end

  # The group's rows in one statement, as the ledger goes in (ADR-0146): one
  # commit where each row was its own. A row Postgres refuses sends the group
  # a row at a time, so it costs only itself, loudly.
  defp insert_captures([]), do: :ok

  defp insert_captures(rows) do
    case insert_capture_rows(rows) do
      :error -> Enum.each(rows, &insert_capture_rows([&1]))
      _inserted -> :ok
    end
  end

  defp insert_capture_rows(rows) do
    isolate(:raw_capture, fn ->
      without_flush(fn -> Repo.insert_all("raw_captures", rows) end)
    end)
  end

  # Storage is vouched for by the derive jobs inserted once every group has
  # returned, so it need not wait for its WAL (`Ixway.Repo.commit_without_flush!/0`).
  defp without_flush(fun) do
    {:ok, result} =
      Repo.transaction(fn ->
        Repo.commit_without_flush!()
        fun.()
      end)

    result
  end

  # ADR-0296: the MCP servers each request declared to its provider, one
  # statement for the group. Written whatever capture allows: a declaration
  # holds no content and no credential. `ON CONFLICT DO NOTHING` on the
  # request and ordinal makes a repeated group a no-op.
  defp store_mcp_servers(group) do
    rows =
      for {%Settlement{mcp_servers: servers}, row} <- group, server <- servers do
        %{
          gateway_request_id: row.id,
          project_id: row.project_id,
          ordinal: server.ordinal,
          provider: server.provider,
          label: server.label,
          origin: server.origin,
          connector_id: server.connector_id,
          transport: server.transport,
          auth_mode: server.auth_mode,
          requested_at: row.requested_at
        }
      end

    if rows != [] do
      without_flush(fn ->
        # Schemaless, like the ledger and captures: the ids are already dumped.
        Repo.insert_all("request_mcp_servers", rows,
          on_conflict: :nothing,
          conflict_target: [:gateway_request_id, :ordinal]
        )
      end)
    end

    :ok
  end

  defp store_blocks_batch(inserted) do
    ephemeral? = Settings.value!("extract.ephemeral")

    entries =
      Enum.flat_map(inserted, fn {%Settlement{} = settlement, row} ->
        allowed = capture_allowed?(settlement.envelope)

        # What the request's sequence row records and its base is found by
        # (ADR-0146), from the row in hand rather than read back.
        meta = %{
          key_id: row.virtual_key_id,
          requested_at: row.requested_at,
          message_count: settlement.message_count,
          # What a web call asked for may be kept as text where ephemeral
          # analysis may read these bytes (`Ixway.Observe.ToolAsked`).
          asked_text?: ephemeral? and not Key.private?(settlement.envelope.key)
        }

        for {blocks, direction} <- [
              {settlement.blocks, :input},
              {settlement.response_blocks, :output}
            ],
            blocks != [] do
          {row.id, blocks, allowed, direction, meta}
        end
      end)

    # Rows the ledger inserted this batch have no blocks yet (ADR-0145).
    Blocks.Store.put_batch(entries, fresh: true)
  end

  defp isolate(stage, fun) do
    timed(stage, fun)
  rescue
    exception ->
      Logger.error("observe #{stage} failed: #{failure_label(exception)}")

      :telemetry.execute([:ixway, :observe, :side_effect_failed], %{count: 1}, %{stage: stage})
      :error
  end

  # Database exceptions can contain complete capture rows, and exception
  # messages/stack arguments can contain protected bytes. Keep diagnostics
  # useful without formatting either payload; stage telemetry remains intact.
  defp failure_label(%PostgresError{postgres: %{code: code}}) when is_atom(code),
    do: "#{inspect(PostgresError)} (#{code})"

  defp failure_label(%{__struct__: kind}), do: inspect(kind)

  defp capture_allowed?(%Envelope{} = envelope) do
    # ADR-0280: a private key or project stores no body whatever its
    # capture flag says.
    key_allows =
      is_nil(envelope.key) or (envelope.key.raw_capture and not Key.private?(envelope.key))

    Settings.value!("gateway.raw_capture") and key_allows
  end

  # The request and response bodies arrive already redacted, because
  # `Settlement.prepare/1` rebinds the envelope onto the protected copies, and
  # they are stored exactly as settlement hashed them (ADR-0076). One
  # redaction, one set of bytes.
  #
  # `forwarded_body` is the exception: settlement never walks it, so nothing
  # hashes it and it is protected here.
  #
  # The request body is stored as chunks (ADR-0144): it replays the whole
  # conversation, so stored whole it was the conversation again on every
  # turn. The optional compressed format shares shaped upstream bodies too,
  # and stores a response codec beside the unique inline response.
  defp capture(%Envelope{} = envelope, row_id, now) do
    max_bytes = Settings.value!("gateway.max_capture_bytes")
    secrets = Credentials.all_secret_values(envelope.request_headers || [])
    compress? = CaptureCodec.enabled?()
    {chunks, request} = capture_request(bounded_body(envelope.request_body, max_bytes))
    forwarded = protected_body(forwarded_body(envelope), max_bytes, secrets)
    {forward_chunks, forward} = capture_forwarded(forwarded, compress?)

    {response, codec} =
      CaptureCodec.pack(bounded_body(envelope.response_body, max_bytes), compress?)

    row = %{
      id: Ecto.UUID.bingenerate(),
      gateway_request_id: row_id,
      method: envelope.method,
      path: envelope.path,
      request_headers: capture_request_headers(envelope),
      response_headers: scrub_headers(envelope.response_headers),
      response_body: response,
      response_codec: codec,
      chunk_timings: envelope.chunk_timings || [],
      inserted_at: now
    }

    %{chunks: chunks ++ forward_chunks, row: row |> Map.merge(request) |> Map.merge(forward)}
  end

  defp capture_request(nil),
    do: {[], %{request_chunks: nil, request_bytes: nil, request_sha256: nil}}

  defp capture_request(body) do
    chunks = CaptureBody.chunks(body)

    {chunks,
     %{
       request_chunks: Enum.map(chunks, &elem(&1, 0)),
       request_bytes: byte_size(body),
       request_sha256: :crypto.hash(:sha256, body)
     }}
  end

  defp capture_forwarded(nil, _compress?),
    do:
      {[],
       %{forwarded_body: nil, forwarded_chunks: nil, forwarded_bytes: nil, forwarded_sha256: nil}}

  defp capture_forwarded(body, compress?) do
    {chunks, fields} =
      if compress?,
        do: capture_request(body),
        else:
          {[],
           %{
             request_chunks: nil,
             request_bytes: byte_size(body),
             request_sha256: :crypto.hash(:sha256, body)
           }}

    forwarded = %{
      forwarded_body: if(compress?, do: nil, else: body),
      forwarded_chunks: if(compress?, do: fields.request_chunks),
      forwarded_bytes: fields.request_bytes,
      forwarded_sha256: fields.request_sha256
    }

    {if(compress?, do: chunks, else: []), forwarded}
  end

  defp forwarded_body(%Envelope{shape: %{forwarded_body: body}}) when is_binary(body), do: body
  defp forwarded_body(%Envelope{}), do: nil

  # Oversized bodies are dropped rather than stored: replay fidelity is worth a
  # lot, but not an unbounded row. The metadata row still exists, so the
  # request is never invisible.
  defp bounded_body(nil, _max_bytes), do: nil
  defp bounded_body(body, max_bytes) when byte_size(body) <= max_bytes, do: body

  defp bounded_body(body, _max_bytes) do
    :telemetry.execute([:ixway, :observe, :capture_skipped], %{bytes: byte_size(body)}, %{})
    nil
  end

  defp protected_body(nil, max_bytes, _secrets), do: bounded_body(nil, max_bytes)

  defp protected_body(body, max_bytes, secrets),
    do: body |> Credentials.redact_text(secrets) |> bounded_body(max_bytes)

  defp capture_request_headers(%Envelope{
         auth_mode: :claude_subscription_relay,
         request_ids: %{upstream_credential_fp: fp},
         request_headers: headers
       })
       when is_binary(fp) do
    headers |> scrub_headers() |> Map.put("authorization", "<fp:" <> fp <> ">")
  end

  defp capture_request_headers(envelope), do: scrub_headers(envelope.request_headers)

  defp scrub_headers(nil), do: nil

  defp scrub_headers(headers) do
    headers
    |> Credentials.redact_headers(fn value ->
      "<fp:" <> Ixway.Observe.credential_fingerprint(value) <> ">"
    end)
    |> Map.new()
  end

  # One read for the batch, and none when no row in it has a limit to cross.
  # A failed read is isolated like any side effect; its batch records no
  # crossings rather than failing the accounting beside them.
  defp crossing_endpoints(inserted) do
    limited? =
      Enum.any?(inserted, fn {%Settlement{envelope: %Envelope{key: key}}, _row} ->
        match?(%Key{}, key) and
          (is_binary(key.budget_window) or is_integer(key.rpm_limit) or
             is_integer(key.tpm_limit))
      end)

    if limited?, do: Webhooks.enabled_endpoints(), else: []
  end

  defp record_spend(endpoints, %Key{budget_window: window} = key, %Decimal{} = cost, at)
       when is_binary(window) do
    micro = Budget.to_micro(cost)
    window_key = Budget.window_key(window, at)
    Budget.record_spend(key.id, window_key, micro)

    Webhooks.crossings(
      endpoints,
      key,
      "budget",
      Budget.window_key_string(window_key),
      Budget.spent_micro(key.id, window_key),
      Budget.to_micro(key.budget_usd)
    )

    # Peers learn it on the next coalesced flush, not from a broadcast per
    # settled request (`Ixway.Gateway.ClusterDeltas`).
    ClusterDeltas.add(:spend, key.id, window_key, micro)
  end

  defp record_spend(_endpoints, _key, _cost, _at), do: :ok

  defp record_rate_limits(endpoints, %Key{} = key, usage, at) do
    RateLimit.record_usage(key, usage, at)
    window = RateLimit.window_key(at)
    counters = RateLimit.counters(key.id, window)
    window_name = "minute:#{window}"

    Webhooks.crossings(endpoints, key, "rpm", window_name, counters.rpm, key.rpm_limit)
    Webhooks.crossings(endpoints, key, "tpm", window_name, counters.tpm, key.tpm_limit)
  end

  defp record_rate_limits(_endpoints, _key, _usage, _at), do: :ok

  # Feeds the serialized-backend wait estimator. Only successful
  # upstream work teaches it anything: an auth rejection or a routing error
  # returns in milliseconds and would drag the mean toward a duration no real
  # generation has.
  defp observe_duration(%Envelope{backend_id: backend_id, status: :ok} = envelope)
       when is_binary(backend_id) do
    case {envelope.upstream_started_at, envelope.completed_at} do
      {%DateTime{} = from, %DateTime{} = to} ->
        busy_ms = max(DateTime.diff(to, from, :millisecond), 0)
        WaitEstimate.observe(backend_id, busy_ms)
        # The same measurement answers a second question: how hard this backend is
        # being worked, which is the denominator amortized cost divides by.
        Utilization.observe(backend_id, busy_ms)

      _incomplete ->
        :ok
    end
  end

  defp observe_duration(%Envelope{}), do: :ok

  defp local_resource_usage(nil), do: nil

  defp local_resource_usage(decision) do
    get_in(decision, [:feature_values, :local_resource_usage]) ||
      get_in(decision, ["feature_values", "local_resource_usage"])
  end

  # The relay recorded the response id already; settlement knows the items.
  defp record_stored(%{relay: %{stored_reply: true}, requested_at: at}, row) do
    StoredResponses.put(
      [row.served_response_id | row.served_item_ids || []],
      row.project_id,
      at
    )
  end

  defp record_stored(_envelope, _row), do: :ok

  defp broadcast_tail(row, usage, key) do
    Phoenix.PubSub.broadcast(Ixway.PubSub, Ixway.Observe.tail_topic(), {
      :gateway_request,
      %{
        id: Ecto.UUID.load!(row.id),
        # The two dimensions the spend page slices by. They travel on the
        # broadcast so `Ixway.Observe.Overview` can fold them like every other
        # figure on that page; without them the key and user tables would have
        # to be queried per viewer, and would then disagree with the folded
        # totals sitting directly above them.
        virtual_key_id: row.virtual_key_id && Ecto.UUID.load!(row.virtual_key_id),
        project_id: row.project_id && Ecto.UUID.load!(row.project_id),
        key_name: key && key.name,
        account_uuid: row.account_uuid,
        asserted_user: row.asserted_user,
        application_name: row.application_name,
        requested_at: row.requested_at,
        upstream_started_at: row.upstream_started_at,
        completed_at: row.completed_at,
        local_resource_usage: local_resource_usage(row.routing_decision),
        # When the row hit the ledger, as distinct from when the request was
        # made. A subscriber maintaining figures alongside periodic queries
        # needs it to tell "already counted by my last query" from "arrived
        # since" — `requested_at` cannot distinguish those.
        inserted_at: row.inserted_at,
        requested_model: row.requested_model,
        resolved_model: row.resolved_model,
        backend_id: row.backend_id,
        status: row.status,
        http_status: row.http_status,
        # Carried so a row page can tell a policy refusal (a key's budget or
        # rate limit) from a failure without re-reading the row: the stored
        # status is `gateway_error` for both, and `error.dimension` is the
        # difference.
        error: row.error,
        stream: row.stream,
        ttft_ms: elapsed_ms(row.requested_at, row.first_byte_at),
        duration_ms: elapsed_ms(row.requested_at, row.completed_at),
        cost_usd: row.cost_usd && Decimal.to_string(row.cost_usd, :normal),
        unpriced: row.unpriced,
        # Carried so a live total can label the part no price declared
        # (`Ixway.Observe.CostParts`) the way the rollups it reconciles with do.
        cost_basis: Map.get(row, :cost_basis),
        cost_provenance: Map.get(row, :cost_provenance),
        saving_usd: row.saving_usd && Decimal.to_string(row.saving_usd, :normal),
        baseline_unpriced: row.baseline_unpriced,
        interrupted: row.interrupted,
        session_id: row.session_id,
        # Carried so a class-scoped subscriber can decide *before* folding.
        # The sessions list excludes `ixway_extraction` in its query but could
        # not in its live fold — the class was on the row here and simply was
        # not broadcast — so every labeler call prepended a row that the next
        # reconcile deleted, and the table jumped under the reader's cursor.
        # Additive on purpose: the tail and requests pages promise *every*
        # settled request, so the filtering belongs in the subscriber that
        # wants it, never here.
        request_class: row.request_class
      }
      |> Map.merge(tail_tokens(row, usage))
    })
  end

  defp tail_tokens(row, nil),
    do: %{
      input_tokens: nil,
      total_input_tokens: Map.get(row, :total_input_tokens),
      uncached_input_tokens: nil,
      cache_write_tokens: nil,
      output_tokens: nil,
      cache_read_tokens: nil
    }

  defp tail_tokens(row, usage) do
    %{
      # The provider's raw meter, kept beside Input because the rollups
      # still sum it under `input_tokens` for compatibility. It is NOT
      # Input: Anthropic's excludes cached tokens, OpenAI's includes them.
      input_tokens: usage["input_tokens"],
      # Input as every list shows it — uncached input plus cache reads and
      # writes (`Ixway.Pricing.total_input/1`), already computed for the
      # row — and its uncached and cache-write parts, so a live-folded
      # request, session row or overview total states the figure its
      # reconciling query will (`Ixway.Observe.InputTokens`), not the raw
      # meter.
      total_input_tokens: Map.get(row, :total_input_tokens),
      uncached_input_tokens: Pricing.uncached_input(usage),
      cache_write_tokens: InputTokens.cache_writes(usage),
      output_tokens: usage["output_tokens"],
      # Carried so a subscriber can maintain the overview's figures from the
      # broadcast alone. Without them a dashboard has to re-query Postgres
      # per settled request to show a cache or savings hint, which is the
      # cost this event exists to avoid.
      cache_read_tokens: usage["cache_read_tokens"]
    }
  end

  defp elapsed_ms(%DateTime{} = from, %DateTime{} = to), do: DateTime.diff(to, from, :millisecond)
  defp elapsed_ms(_from, _to), do: nil
end
