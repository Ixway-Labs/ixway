defmodule Ixway.Query.Executor do
  @moduledoc """
  Runs a plan on `Ixway.QueryRepo` — and nothing else runs one (ADR-0068).

  Three bounds the pool's parameters do not give: a **per-user semaphore**
  of one in-flight query (a second run under the same scope answers
  `{:error, :busy}` at once rather than queueing behind the first; the
  table is owned by this process and an entry dies with the caller that
  took it, so a killed LiveView cannot wedge its user), a **row cap** (the
  plan fetched one row past its limit; the extra is dropped and the result
  says `truncated`) and a **byte cap** (rows are streamed and the stream
  stops at `@byte_cap` of serialised size, also `truncated`).

  `truncated` means a cap — the operator's row cap, the planner's default
  limit, or the byte cap — cut the answer short; a reader's own `limit`
  stopping the stream is `more` (rows exist past what was asked for),
  never `truncated`. Both are stated; a result with `more` and no
  `truncated` is complete for what the reader asked.

  The Ecto call timeout is the server's `statement_timeout` plus a second,
  so the server is always the first to give up — a client-side timeout
  drops the connection and leaves the backend running until it next
  writes. A caller may *tighten* the server bound for one run
  (`statement_timeout_ms:`), never loosen it: `SET LOCAL` inside the
  read-only transaction, capped at the configured statement budget.

  Every run emits `[:ixway, :query, :run]` with `%{duration: native, rows:
  n}` and `%{entity, outcome, result_id, user}`; `outcome` is `:ok`,
  `:timeout`, `:busy` or `:error`. The result id is what a chart or an
  answer later cites.
  """

  use GenServer

  alias Ixway.Query.Planner.Plan
  alias Ixway.Query.Scope
  alias Ixway.QueryRepo

  @table __MODULE__
  @byte_cap 5 * 1_024 * 1_024
  @batch 500

  @type outcome :: :ok | :timeout | :busy | :error

  @type run :: %{
          result_id: String.t(),
          rows: [map()],
          truncated: boolean(),
          more: boolean(),
          elapsed_ms: non_neg_integer(),
          plan: Plan.t()
        }

  ## Semaphore process

  @doc false
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, %{}}
  end

  @impl true
  def handle_call({:acquire, key}, {pid, _tag}, monitors) do
    ref = Process.monitor(pid)

    if :ets.insert_new(@table, {key, pid, ref}) do
      {:reply, :ok, Map.put(monitors, ref, {key, pid})}
    else
      Process.demonitor(ref, [:flush])
      {:reply, :busy, monitors}
    end
  end

  def handle_call({:release, key}, {pid, _tag}, monitors) do
    case :ets.lookup(@table, key) do
      [{^key, ^pid, ref}] ->
        :ets.delete_object(@table, {key, pid, ref})
        Process.demonitor(ref, [:flush])
        {:reply, :ok, Map.delete(monitors, ref)}

      _ ->
        {:reply, :ok, monitors}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, monitors) do
    case Map.pop(monitors, ref) do
      {{key, pid}, monitors} ->
        :ets.delete_object(@table, {key, pid, ref})
        {:noreply, monitors}

      {nil, monitors} ->
        {:noreply, monitors}
    end
  end

  @doc "Whether a scope has a query in flight."
  @spec busy?(scope :: Scope.t()) :: boolean()
  def busy?(%Scope{} = scope), do: :ets.member(@table, Scope.key(scope))

  ## Running

  @doc """
  Executes a plan. `statement_timeout_ms:` tightens the server bound for
  this run only.
  """
  @spec run(plan :: Plan.t(), opts :: [statement_timeout_ms: pos_integer()]) ::
          {:ok, run()} | {:error, :busy | :timeout | {:error, term()}}
  def run(%Plan{scope: scope} = plan, opts \\ []) do
    key = Scope.key(scope)

    case GenServer.call(__MODULE__, {:acquire, key}) do
      :busy ->
        emit(plan, :busy, 0, 0, nil)
        {:error, :busy}

      :ok ->
        try do
          execute(plan, opts)
        after
          GenServer.call(__MODULE__, {:release, key})
        end
    end
  end

  defp execute(plan, opts) do
    result_id = result_id()
    started = System.monotonic_time()

    outcome =
      QueryRepo.read_transaction(
        fn -> plan.query |> QueryRepo.stream(max_rows: @batch) |> collect(plan.limit) end,
        opts
      )

    elapsed = System.monotonic_time() - started
    settle(plan, result_id, outcome, elapsed)
  rescue
    e in Postgrex.Error ->
      case e.postgres do
        %{code: :query_canceled} ->
          emit(plan, :timeout, 0, 0, nil)
          {:error, :timeout}

        _other ->
          emit(plan, :error, 0, 0, nil)
          {:error, {:error, e}}
      end

    # The pool shed us: every connection busy for longer than its
    # queue_target. Same answer as the semaphore's, for the same reason.
    _e in DBConnection.ConnectionError ->
      emit(plan, :busy, 0, 0, nil)
      {:error, :busy}
  end

  # Rows in reverse, the count kept, and what stopped the stream: the
  # limit (one row past it arrived), the byte cap, or nothing.
  defp collect(stream, limit) do
    Enum.reduce_while(stream, {[], 0, 0, nil}, fn row, {rows, count, bytes, _} ->
      bytes = bytes + :erlang.external_size(row)

      cond do
        count >= limit -> {:halt, {rows, count, bytes, :limit}}
        bytes > @byte_cap -> {:halt, {rows, count, bytes, :bytes}}
        true -> {:cont, {[row | rows], count + 1, bytes, nil}}
      end
    end)
  end

  defp settle(plan, result_id, {:ok, {rows, count, _bytes, halt}}, elapsed) do
    emit(plan, :ok, elapsed, count, result_id)
    {:ok, finish(plan, result_id, rows, count, elapsed, halt)}
  end

  defp settle(plan, result_id, {:error, reason}, elapsed) do
    emit(plan, :error, elapsed, 0, result_id)
    {:error, {:error, reason}}
  end

  defp finish(plan, result_id, rows, _count, elapsed, halt) do
    %{
      result_id: result_id,
      rows: Enum.reverse(rows),
      truncated: halt == :bytes or (halt == :limit and plan.capped),
      more: not is_nil(halt),
      elapsed_ms: System.convert_time_unit(elapsed, :native, :millisecond),
      plan: plan
    }
  end

  defp emit(plan, outcome, duration, rows, result_id) do
    :telemetry.execute(
      [:ixway, :query, :run],
      %{duration: duration, rows: rows},
      %{
        entity: plan.spec.from,
        outcome: outcome,
        result_id: result_id,
        user: Scope.key(plan.scope)
      }
    )
  end

  defp result_id, do: Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
end
