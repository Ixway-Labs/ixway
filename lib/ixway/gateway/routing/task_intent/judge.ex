defmodule Ixway.Gateway.Routing.TaskIntent.Judge do
  @moduledoc """
  The one judge call ixway makes while a client waits (ADR-0287): Task
  intent's blocking first-request `kind` judgment.

  It is the narrowest seam `.reach.exs` opens in the request path's
  no-inference rule: only this module may call
  `Ixway.Routing.Intelligence.Client`, the same strict SDK client the
  deferred worker uses, so the egress guard, response cap, model pin,
  credential resolution and no-retry rule are the off-path judge's own.
  `.reach.exs` checks direct calls only, so the rest is this module's own
  discipline: the waiting request reads no Postgres, serves no local model
  and never calls the gateway, and the one durable write is made by the
  call's own process after the request has its answer.

  ## What it does, in order

    1. A recent failed *call* for this exact ask is answered from memory, so
       a timed-out judge is not re-costed on every turn of an agent loop. A
       refusal (rate, concurrency, budget, circuit) is not remembered: it is
       re-checked, cheaply, on the next request. The deferred judge still
       judges the ask after the request settles.
    2. **Single flight** per `{virtual key, session, intent, evidence
       generation}`: concurrent first requests wait for one call instead of
       each paying for one. A waiter whose ask is not the one judged takes
       the session's carried label and stays wanted for its own deferred
       judgment (`TaskIntent`). Only the flight's own leader can clear its
       entry, and a result reaches a waiter through a process alias, so a
       result that arrives after a waiter gave up is dropped, never left in a
       request process's mailbox.
    3. **Local admission**, node-scoped and therefore approximate across
       nodes: the judge profile's concurrent-call, calls-per-minute and
       recent-failure limits, its daily budget counted from this node's
       blocking reservations, its deterministic sample, and the key's soft
       budget. A concurrency slot carries the call's deadline, so a slot
       whose holder was killed stops counting at that deadline. The durable
       admission (`Ixway.Routing.Intelligence.Admission`) is a Postgres
       advisory lock and cannot run here; each blocking call's row counts
       toward its rate, failure and daily-budget limits once recorded. It
       never counts toward its concurrency: a blocking row is written only
       once the call has ended, so it is never left pending.
    4. One call, made by a process of its own under this module's task
       supervisor (the *flight*), never retried. If that process cannot be
       started, nothing is called. One deadline,
       `routing.task_intent.timeout_blocking_ms` from the moment the request
       reached this step, bounds the whole step: the flight kills a call
       still running shortly before it, and the request stops waiting at it.
    5. Whatever the request process does meanwhile — gives up, raises, is
       killed — the flight finishes the call's accounting exactly once: it
       emits the internal `system_one` ledger envelope as soon as the call
       ends (`Billing.emit/4`, the deferred worker's own cast into Observe;
       usage a timed-out call never reported stays unpriced), puts the
       judgment in this node's System One cache, answers the request, and
       only then writes the completed row and publishes it to every node
       (`Ixway.Routing.Intelligence.BlockingRecord`). A decided row takes
       the claim key the deferred worker would use for that ask, so that
       worker does not judge it again; a failed one takes a key of its own,
       so the deferred judge still has its one attempt.
  """

  use GenServer

  alias Ixway.Gateway.Budget
  alias Ixway.Gateway.Routing.SystemOne.Cache
  alias Ixway.Routing.Intelligence.{Admission, Billing, BlockingRecord, Client, Config}
  alias Ixway.Routing.Intelligence.{Judgment, Policy, Questions, State}

  @table __MODULE__
  @slots __MODULE__.Slots
  @waiters __MODULE__.Waiters
  @tasks __MODULE__.TaskSupervisor
  # A failed call is remembered for ten minutes: about as long as settlement
  # takes to hand the deferred judge the same ask (ADR-0283's handoff TTL).
  @failure_ttl_ms 600_000
  # How long a flight's landed result stays readable by a waiter that found
  # the flight gone: longer than any wait (the timeout's ceiling is 5 s).
  @landed_ttl_ms 10_000
  # The flight ends a call this long before the request's deadline, so the
  # result, the cache write and the reply fit inside it.
  @reply_margin_ms 25
  @sweep_ms 60_000
  # Only the outcome of a call that was made is remembered for its ask.
  @remembered [:judge_timeout, :judge_unavailable]

  @type reason ::
          :judge_timeout
          | :judge_unavailable
          | :concurrency_limit
          | :rate_limit
          | :circuit_open
          | :judge_budget
          | :budget_exhausted
          | :sampled_out
          | :no_judgeable_tasks

  @type request :: %{
          required(:scope) => map(),
          required(:tasks) => [map()],
          required(:threshold) => float(),
          required(:signals) => map(),
          required(:timeout_ms) => pos_integer(),
          optional(:project_id) => term()
        }

  @doc false
  def child_spec(opts) do
    %{
      id: __MODULE__,
      type: :supervisor,
      start:
        {Supervisor, :start_link,
         [
           [
             {Registry, keys: :duplicate, name: @waiters},
             {Task.Supervisor, name: @tasks},
             %{
               id: :owner,
               start: {GenServer, :start_link, [__MODULE__, opts, [name: __MODULE__]]}
             }
           ],
           [strategy: :one_for_all, name: __MODULE__.Supervisor]
         ]}
    }
  end

  @impl GenServer
  def init(_opts) do
    options = [:public, :named_table, read_concurrency: true, write_concurrency: true]
    :ets.new(@table, [:set | options])
    :ets.new(@slots, [:bag | options])
    Process.send_after(self(), :sweep, @sweep_ms)
    {:ok, %{}}
  end

  @impl GenServer
  def handle_info(:sweep, state) do
    sweep(now(), Date.utc_today(), current_minute())
    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp sweep(now, today, minute) do
    :ets.foldl(
      fn
        {{:failed, _, _}, _reason, expires} = entry, acc when expires < now -> [entry | acc]
        {{:landed, _}, _ref, _result, expires} = entry, acc when expires < now -> [entry | acc]
        {{:flight, _}, _pid, _ref, deadline} = entry, acc when deadline < now -> [entry | acc]
        {{:minute, _, at}, _, _} = entry, acc when at < minute - 1 -> [entry | acc]
        {{:spent, _, day}, _} = entry, acc when day != today -> [entry | acc]
        _entry, acc -> acc
      end,
      [],
      @table
    )
    |> Enum.each(&:ets.delete_object(@table, &1))

    :ets.select_delete(@slots, [{{:_, :_, :"$1"}, [{:<, :"$1", now}], [true]}])
  end

  @doc """
  Judges `request.scope`'s ask while the caller waits, or says why it did
  not. `:ok` means a call in this scope (this request's, or the one a
  concurrent request in the same scope was making) succeeded, and this
  node's cache holds its judgment unless the cache refused it; the caller
  reads it back through its ordinary cache lookups. The whole step ends by
  `request.timeout_ms` from now.
  """
  @spec call(request()) :: :ok | {:error, reason()}
  def call(%{scope: scope} = request) do
    deadline = now() + request.timeout_ms
    flight = {scope.key_id, scope.session, scope.intent, scope.generation}

    case failure(flight, scope.ask_hash) do
      {:ok, reason} -> {:error, reason}
      :none -> fly(request, flight, deadline)
    end
  catch
    # The table or its owner is gone (a restart): nothing is judged.
    :error, :badarg -> {:error, :judge_unavailable}
  end

  defp failure(flight, ask_hash) do
    case :ets.lookup(@table, {:failed, flight, ask_hash}) do
      [{_key, reason, expires}] -> if expires >= now(), do: {:ok, reason}, else: :none
      [] -> :none
    end
  end

  defp fly(request, flight, deadline) do
    entry = {{:flight, flight}, self(), make_ref(), deadline}

    cond do
      :ets.insert_new(@table, entry) ->
        lead(request, flight, entry)

      cleared_dead_flight?(flight) and :ets.insert_new(@table, entry) ->
        lead(request, flight, entry)

      true ->
        follow(flight, deadline)
    end
  end

  # A leader killed before it landed leaves its entry behind until its
  # deadline; past that, the next request may lead.
  defp cleared_dead_flight?(flight) do
    case :ets.lookup(@table, {:flight, flight}) do
      [{_key, _pid, _ref, deadline} = stale] ->
        deadline < now() and :ets.delete_object(@table, stale)

      [] ->
        true
    end
  end

  # ── The caller that pays ──

  defp lead(request, flight, entry) do
    outcome = judge(request, deadline(entry))
    result = result(outcome)
    remember(outcome, flight, request.scope.ask_hash)
    land(flight, entry, result)
    result
  catch
    kind, reason ->
      land(flight, entry, {:error, :judge_unavailable})
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp deadline({_key, _pid, _ref, deadline}), do: deadline

  # What reaches the strategy is a closed set of atoms: an SDK error struct
  # or a transport detail stays in the durable row, never in a replay.
  defp result({:called, :ok}), do: :ok
  defp result({:called, {:error, reason}}), do: bounded({:error, reason})
  defp result(refusal), do: bounded(refusal)

  defp bounded({:error, reason}) when is_atom(reason), do: {:error, reason}
  defp bounded(_other), do: {:error, :judge_unavailable}

  defp remember({:called, {:error, reason}}, flight, ask_hash) when reason in @remembered do
    expires = now() + @failure_ttl_ms
    :ets.insert(@table, {{:failed, flight, ask_hash}, reason, expires})
  end

  defp remember(_outcome, _flight, _ask_hash), do: :ok

  # The result is readable before the flight entry goes, and the entry goes
  # before waiters are told: a waiter that registered while the entry was
  # still there is told, and one that finds it gone reads the landed result.
  defp land(flight, {_key, _pid, ref, _deadline} = entry, result) do
    :ets.insert(@table, {{:landed, flight}, ref, result, now() + @landed_ttl_ms})
    :ets.delete_object(@table, entry)

    Registry.dispatch(@waiters, {flight, ref}, fn waiters ->
      for {_pid, reply} <- waiters, do: send(reply, {__MODULE__, ref, result})
    end)
  end

  defp judge(%{scope: scope} = request, deadline) do
    profile = scope.profile
    key = request.signals[:key]

    with {:ok, request_id} <- request_id(request.signals),
         true <- sampled_in?(scope, profile) || {:error, :sampled_out},
         :ok <- budget(key),
         {:ok, questions} <- Questions.prepare("kind", request.tasks, profile),
         {:ok, slot} <- admit(scope.judge, profile, deadline) do
      attempt(request, request_id, questions, slot, deadline)
    end
  end

  defp request_id(%{request_id: id}) when is_binary(id), do: {:ok, id}
  defp request_id(_signals), do: {:error, :judge_unavailable}

  defp sampled_in?(scope, profile),
    do: Admission.sampled_in?(scope.key_id, scope.session, scope.ask_hash, profile)

  defp budget(nil), do: :ok
  defp budget(key), do: Budget.check(key)

  # Hands the call to its flight and waits for the answer until the
  # deadline. A flight that cannot be started makes no call.
  defp attempt(%{scope: scope} = request, request_id, questions, slot, deadline) do
    reply = Process.alias([:reply])
    requested_at = requested_at(request.signals)
    row = claim(request, request_id, requested_at)

    flight = %{
      row: row,
      profile: Map.put(scope.profile, "timeout_ms", call_timeout(scope.profile, deadline)),
      state: %{"opening" => scope.ask.opening, "latest" => scope.ask.latest},
      questions: questions,
      tasks: request.tasks,
      threshold: request.threshold,
      key: request.signals[:key],
      slot: slot,
      call_deadline: deadline - @reply_margin_ms,
      reply: reply
    }

    case start_flight(flight) do
      {:ok, pid} ->
        {:called, answer(pid, reply, deadline)}

      _error ->
        Process.unalias(reply)
        release(slot)
        {:error, :judge_unavailable}
    end
  end

  defp start_flight(flight) do
    Task.Supervisor.start_child(@tasks, __MODULE__, :flight, [flight])
  catch
    # The supervisor is gone or restarting: no call is made.
    :exit, _reason -> {:error, :unavailable}
  end

  defp call_timeout(profile, deadline),
    do: max(min(deadline - @reply_margin_ms - now(), profile["timeout_ms"]), 1)

  defp answer(pid, reply, deadline) do
    monitor = Process.monitor(pid)

    receive do
      {^reply, result} -> result
      {:DOWN, ^monitor, :process, _pid, _reason} -> {:error, :judge_unavailable}
    after
      max(deadline - now(), 0) -> {:error, :judge_timeout}
    end
    |> tap(fn _result ->
      Process.unalias(reply)
      Process.demonitor(monitor, [:flush])
      flush(reply)
    end)
  end

  defp flush(tag) do
    receive do
      {^tag, _result} -> :ok
    after
      0 -> :ok
    end
  end

  # The time base the deferred worker keys the same ask on: when the
  # request arrived, not when its judge was called.
  defp requested_at(%{requested_at: %DateTime{} = at}), do: at
  defp requested_at(_signals), do: DateTime.utc_now()

  # ── The flight ──

  @doc false
  # The call's own process: everything the call costs is accounted for here,
  # whatever became of the request that is waiting on it.
  @spec flight(map()) :: :ok
  def flight(flight) do
    billing =
      Billing.capture(
        %{
          key: flight.key,
          project_id: flight.row.project_id,
          profile_revision: flight.row.profile_revision,
          profile: flight.row.profile,
          request_id: flight.row.request_id,
          judgment_id: flight.row.id,
          purpose: "kind",
          input_hash: input_hash(flight)
        },
        flight.profile
      )

    started = DateTime.utc_now()
    clock = now()
    result = evaluate(flight)
    latency = now() - clock
    release(flight.slot)
    count_outcome(flight.row.profile, result)
    ledger_id = Billing.emit(billing, flight.profile, result, started)

    {outcome, row} =
      complete(flight.row, result, flight, %{
        input_hash: billing.input_hash,
        latency_ms: latency,
        judge_request_id: ledger_id
      })

    if outcome == :ok, do: store(row, flight.call_deadline + @reply_margin_ms)
    send(flight.reply, {flight.reply, if(outcome == :ok, do: :ok, else: {:error, outcome})})
    BlockingRecord.record(row)
  end

  defp input_hash(flight),
    do: Config.fingerprint({flight.state, Questions.revision("kind"), flight.tasks})

  # The call runs in a process of its own so the deadline holds whatever the
  # transport does; a call past it is killed, not awaited, and kept as an
  # error whose reservation stands, because its provider effect is unknown.
  defp evaluate(flight) do
    task =
      Task.Supervisor.async_nolink(@tasks, fn ->
        Client.evaluate(flight.profile, flight.state, flight.questions)
      end)

    case Task.yield(task, max(flight.call_deadline - now(), 0)) ||
           Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      nil -> {:error, :judge_timeout}
      {:exit, _reason} -> {:error, :client_failure}
    end
  end

  # This node's cache, so the waiting request reads the judgment back at
  # once; bounded by the request's deadline. A cache that is slow, full or
  # gone only costs that read-back: the published row reaches it later.
  defp store(row, deadline) do
    for payload <- State.payloads(row),
        do: Cache.put(payload.key, payload.value, max(deadline - now(), 1))

    :ok
  catch
    :exit, _timeout_or_gone -> :ok
  end

  defp claim(%{scope: scope} = request, request_id, requested_at) do
    profile = scope.profile

    %Judgment{
      id: Ecto.UUID.generate(),
      claim_key:
        BlockingRecord.claim_key(
          scope.key_id,
          scope.session,
          scope.intent,
          scope.generation,
          scope.ask_hash,
          requested_at
        ),
      request_id: request_id,
      virtual_key_id: request_key(scope),
      project_id: request[:project_id],
      session_id: scope.session,
      intent: scope.intent,
      generation: scope.generation,
      source: "live",
      purpose: "kind",
      profile: scope.judge,
      profile_revision: Config.fingerprint(profile),
      question_revision: Questions.revision("kind"),
      ask_hash: scope.ask_hash,
      provider: profile["provider"],
      requested_model: profile["model"],
      reserved_usd: Decimal.new(profile["reservation_usd"]),
      source_requested_at: requested_at,
      timings: %{"path" => "blocking"},
      verdict: "pending"
    }
  end

  defp request_key(%{key_id: key_id}) when is_binary(key_id), do: key_id
  defp request_key(_scope), do: nil

  defp complete(row, {:ok, response}, flight, extra) do
    tasks = Enum.map(flight.tasks, & &1.name)

    reason =
      case Policy.kind(response["answers"], tasks, flight.threshold) do
        {:label, _label, _p} -> nil
        {:other, _p} -> "outside_tasks"
        {:uncertain, reason, _p} -> reason
      end

    row =
      settled(row, extra, %{
        verdict: "ready",
        reason: reason,
        answers: response["answers"],
        usage: response["usage"],
        returned_model: response["model"],
        runtime_meta: response["runtime_meta"] || %{}
      })

    {:ok, Map.merge(row, Admission.settled_reservation({:ok, response}, flight.profile))}
  end

  defp complete(row, {:error, reason}, _flight, extra) do
    reason = Client.reason(reason)
    timeout? = reason in ["timeout", "judge_timeout"]
    outcome = if timeout?, do: :judge_timeout, else: :judge_unavailable
    reason = if timeout?, do: "judge_timeout", else: reason
    {outcome, settled(row, extra, %{verdict: "error", reason: reason})}
  end

  defp settled(row, extra, outcome) do
    now = DateTime.utc_now()

    row
    |> Map.merge(outcome)
    |> Map.merge(%{
      input_hash: extra.input_hash,
      latency_ms: extra.latency_ms,
      judge_request_id: extra.judge_request_id,
      attempted_at: DateTime.add(now, -extra.latency_ms, :millisecond),
      judged_at: now,
      timings: Map.put(row.timings, "judge_ms", extra.latency_ms)
    })
  end

  # ── The callers that wait ──

  defp follow(flight, deadline) do
    case :ets.lookup(@table, {:flight, flight}) do
      [{_key, pid, ref, _leader_deadline}] -> await(flight, pid, ref, deadline)
      # The flight landed between the two reads.
      [] -> landed(flight, nil)
    end
  end

  defp await(flight, pid, ref, deadline) do
    reply = Process.alias()
    {:ok, _owner} = Registry.register(@waiters, {flight, ref}, reply)

    try do
      # Registered while the entry stands: the leader's dispatch, which
      # follows its delete, includes this waiter. Gone: read what it landed.
      case :ets.lookup(@table, {:flight, flight}) do
        [{_key, ^pid, ^ref, _deadline}] -> wait(flight, pid, ref, deadline)
        _gone -> landed(flight, ref)
      end
    after
      Process.unalias(reply)
      Registry.unregister(@waiters, {flight, ref})
      flush_waiter(ref)
    end
  end

  defp wait(flight, pid, ref, deadline) do
    monitor = Process.monitor(pid)

    receive do
      {__MODULE__, ^ref, result} -> result
      {:DOWN, ^monitor, :process, _pid, _reason} -> landed(flight, ref)
    after
      max(deadline - now(), 0) -> {:error, :judge_timeout}
    end
    |> tap(fn _result -> Process.demonitor(monitor, [:flush]) end)
  end

  defp flush_waiter(ref) do
    receive do
      {__MODULE__, ^ref, _result} -> :ok
    after
      0 -> :ok
    end
  end

  # The flight's landed result: the given leader's, or with no leader known,
  # the newest in this scope.
  defp landed(flight, ref) do
    case :ets.lookup(@table, {:landed, flight}) do
      [{_key, landed_ref, result, _expires}] when is_nil(ref) or landed_ref == ref -> result
      _none -> {:error, :judge_unavailable}
    end
  end

  # ── Local admission ──

  # A concurrency slot is a row that expires at the call's deadline: the
  # flight releases it when the call ends, and one whose holder was killed
  # stops counting at the deadline instead of holding the slot forever.
  defp admit(judge, profile, deadline) do
    slot = {judge, make_ref(), deadline}
    :ets.insert(@slots, slot)
    now = now()
    inflight = @slots |> :ets.lookup(judge) |> Enum.count(fn {_, _, ends} -> ends >= now end)
    minute = current_minute()
    {calls, errors} = minute_counts(judge, minute)
    reserve = micro(profile["reservation_usd"])
    spent = spent(judge)

    refusal =
      cond do
        inflight > profile["max_concurrent"] -> :concurrency_limit
        calls >= profile["calls_per_minute"] -> :rate_limit
        errors >= profile["failure_limit"] -> :circuit_open
        spent + reserve > micro(profile["daily_budget_usd"]) -> :judge_budget
        true -> nil
      end

    if refusal do
      release(slot)
      {:error, refusal}
    else
      :ets.update_counter(
        @table,
        {:minute, judge, minute},
        {2, 1},
        {{:minute, judge, minute}, 0, 0}
      )

      day = {:spent, judge, Date.utc_today()}
      :ets.update_counter(@table, day, reserve, {day, 0})
      {:ok, slot}
    end
  end

  defp release(slot), do: :ets.delete_object(@slots, slot)

  defp count_outcome(judge, {:error, _reason}) do
    minute = current_minute()

    :ets.update_counter(
      @table,
      {:minute, judge, minute},
      {3, 1},
      {{:minute, judge, minute}, 0, 0}
    )
  end

  defp count_outcome(_judge, _result), do: :ok

  defp minute_counts(judge, minute) do
    case :ets.lookup(@table, {:minute, judge, minute}) do
      [{_key, calls, errors}] -> {calls, errors}
      [] -> {0, 0}
    end
  end

  defp spent(judge) do
    case :ets.lookup(@table, {:spent, judge, Date.utc_today()}) do
      [{_key, micro}] -> micro
      [] -> 0
    end
  end

  defp micro(usd) when is_binary(usd),
    do:
      usd
      |> Decimal.new()
      |> Decimal.mult(1_000_000)
      |> Decimal.round(0, :up)
      |> Decimal.to_integer()

  defp now, do: System.monotonic_time(:millisecond)
  defp current_minute, do: div(System.system_time(:second), 60)

  @doc false
  @spec inflight(judge :: String.t()) :: non_neg_integer()
  def inflight(judge) do
    now = now()
    @slots |> :ets.lookup(judge) |> Enum.count(fn {_, _, ends} -> ends >= now end)
  end

  @doc false
  @spec reset() :: :ok
  def reset do
    :ets.delete_all_objects(@table)
    :ets.delete_all_objects(@slots)
    :ok
  end
end
