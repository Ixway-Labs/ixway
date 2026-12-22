defmodule Ixway.RuntimeLifecycle do
  @moduledoc """
  Incarnation-bound pre-stop drain for trusted orchestrators and release operators.

  A command closes new gateway admission on this node, pauses only its queues,
  waits for its admitted requests/jobs, drains an opted-in usage policy and flushes
  observations. Processing and SQL/WAL coverage are separate results; only
  confirmed observation durability with no remaining work completes the drain.
  Timeout, worker failure or unsupported policy remains unconfirmed. Neither that
  proof nor process exit is a statement about unknown downstream accounting.

  Identity, payload and absolute deadline remain fixed for the life of this boot.
  A replacement refuses the predecessor's command; it never reconstructs success.
  The management adapter commits the immutable intent before calling `begin/1`.
  """
  use GenServer
  alias Ixway.{Drain, Observe}
  alias Ixway.Egress.Pump
  alias Ixway.Gateway.{Admission, UsagePolicy}

  @max_budget_ms 120_000
  @default_budget_ms 25_000

  @doc "Starts the drain coordinator for this runtime incarnation."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc "Reads the current incarnation and drain state."
  @spec status(server :: GenServer.server()) :: map()
  def status(server \\ __MODULE__), do: GenServer.call(server, :status, 1000)

  @doc "Reports the durability conditions the runtime checks during a drain."
  @spec durability_status(server :: GenServer.server()) :: map()
  def durability_status(server \\ __MODULE__),
    do: GenServer.call(server, :durability_status, 1000)

  @doc "Checks the drain request against this runtime without beginning a drain."
  @spec validate(payload :: map(), server :: GenServer.server()) :: :ok | {:error, atom()}
  def validate(payload, server \\ __MODULE__),
    do: GenServer.call(server, {:validate, payload}, 1000)

  @doc "Starts the pre-stop drain when the request matches this incarnation."
  @spec begin(payload :: map(), server :: GenServer.server()) :: {:ok, map()} | {:error, atom()}
  def begin(payload, server \\ __MODULE__), do: GenServer.call(server, {:begin, payload}, 1000)

  @impl true
  def init(opts) do
    boot =
      if Keyword.get(opts, :name, __MODULE__) == __MODULE__,
        do: boot(),
        else: Ecto.UUID.generate()

    phase = if Drain.admission_closed?(), do: "unconfirmed", else: "idle"

    {:ok,
     %{boot: boot, operation: nil, phase: phase, task: nil, timer: nil, proof: nil, opts: opts}}
  end

  @impl true
  def handle_call(:status, _, state), do: {:reply, view(state), state}
  def handle_call(:durability_status, _, state), do: {:reply, durability_view(state), state}
  def handle_call({:validate, payload}, _, state), do: {:reply, valid(state, payload), state}

  def handle_call({:begin, payload}, _, state) do
    case valid(state, payload) do
      :ok when state.operation == nil ->
        # Publish the gate before acknowledging acceptance. Existing slots remain
        # counted until their handlers settle, including bodies and queue waits.
        :ok = Keyword.get(state.opts, :close_admission, &Drain.close_admission/0).()
        budget = max(0, payload["deadline_ms"] - System.system_time(:millisecond))
        options = state.opts

        task =
          Task.Supervisor.async_nolink(Keyword.get(options, :tasks, __MODULE__.Tasks), fn ->
            drain(options, budget)
          end)

        timer = Process.send_after(self(), {:deadline, task.ref}, budget)
        state = %{state | operation: payload, phase: "draining", task: task, timer: timer}
        {:reply, {:ok, view(state)}, state}

      :ok ->
        {:reply, {:ok, view(state)}, state}

      error ->
        {:reply, error, state}
    end
  end

  @impl true
  def handle_info({ref, proof}, %{task: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    Process.cancel_timer(state.timer)

    state = %{
      state
      | phase:
          if(match?({:ok, %{"status" => "confirmed"}}, proof),
            do: "complete",
            else: "unconfirmed"
          ),
        proof: proof,
        task: nil,
        timer: nil
    }

    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{task: %{ref: ref}} = state) do
    Process.cancel_timer(state.timer)
    {:noreply, %{state | phase: "unconfirmed", task: nil, timer: nil}}
  end

  def handle_info({:deadline, ref}, %{task: %{ref: ref}} = state) do
    Task.Supervisor.terminate_child(
      Keyword.get(state.opts, :tasks, __MODULE__.Tasks),
      state.task.pid
    )

    {:noreply, %{state | phase: "unconfirmed", task: nil, timer: nil}}
  end

  def handle_info(_, state), do: {:noreply, state}

  defp valid(state, payload) do
    cond do
      not shape?(payload) ->
        {:error, :invalid_input}

      payload["node_instance"] != state.boot ->
        {:error, :wrong_node_instance}

      true ->
        valid_command(state, payload)
    end
  end

  defp valid_command(state, payload) do
    cond do
      state.phase == "unconfirmed" and is_nil(state.operation) ->
        {:error, :reconciliation_required}

      state.operation == payload ->
        :ok

      not is_nil(state.operation) ->
        {:error, :idempotency_conflict}

      payload["deadline_ms"] <= System.system_time(:millisecond) ->
        {:error, :deadline_expired}

      payload["deadline_ms"] > System.system_time(:millisecond) + max_budget(state.opts) ->
        {:error, :invalid_input}

      true ->
        :ok
    end
  end

  defp boot do
    key = {__MODULE__, :boot}

    case :persistent_term.get(key, nil) do
      nil ->
        id = Ecto.UUID.generate()
        :persistent_term.put(key, id)
        id

      id ->
        id
    end
  end

  defp shape?(p) when is_map(p),
    do:
      Enum.sort(Map.keys(p)) == ~w(deadline_ms node_instance operation_id) and
        uuid?(p["operation_id"]) and uuid?(p["node_instance"]) and is_integer(p["deadline_ms"])

  defp shape?(_), do: false
  defp uuid?(id), do: is_binary(id) and match?({:ok, ^id}, Ecto.UUID.cast(id))

  defp max_budget(opts),
    do:
      min(
        @max_budget_ms,
        Keyword.get(
          opts,
          :max_budget_ms,
          min(@max_budget_ms, Application.get_env(:ixway, :drain_timeout_ms, @default_budget_ms))
        )
      )

  defp view(state) do
    {processed, _proof} = observation_result(state.proof)

    %{
      "node_instance" => state.boot,
      "operation_id" => state.operation && state.operation["operation_id"],
      "deadline_ms" => state.operation && state.operation["deadline_ms"],
      "phase" => state.phase,
      "admission_closed" => state.phase != "idle",
      "active_requests" => if(state.phase == "complete", do: 0),
      "running_jobs" => if(state.phase == "complete", do: 0),
      "observations_flushed" => processed,
      "usage_policy_drained" => if(state.phase == "complete", do: true),
      "complete" => state.phase == "complete"
    }
  end

  defp durability_view(state) do
    {processed, proof} = observation_result(state.proof)

    view(state)
    |> Map.take(~w(node_instance operation_id deadline_ms phase complete))
    |> Map.merge(%{"processing_complete" => processed, "durability" => proof})
  end

  defp observation_result({status, proof}) when status in [:ok, :unconfirmed], do: {true, proof}
  defp observation_result(_), do: {nil, nil}

  defp drain(opts, budget) do
    deadline = System.monotonic_time(:millisecond) + budget
    pause = Keyword.get(opts, :pause_jobs, &pause_jobs/0)
    jobs = Keyword.get(opts, :jobs, &jobs/0)
    in_flight = Keyword.get(opts, :in_flight, &Admission.in_flight/0)
    policy = Keyword.get(opts, :usage_policy, &UsagePolicy.drain/1)
    flush = Keyword.get(opts, :flush, &Observe.sync/1)
    durability = Keyword.get(opts, :durability, &Observe.durable_sync/1)

    with :ok <- pause.(),
         :ok <- wait_for_work(opts, jobs, in_flight, deadline, budget),
         :ok <- policy.(remaining(deadline)),
         :ok <- flush.(remaining(deadline)),
         {:ok, proof} <- durability.(remaining(deadline)),
         0 <- in_flight.(),
         %{paused: true, running: 0} <- jobs.(),
         true <- remaining(deadline) > 0 do
      {:ok, proof}
    else
      {:error, proof} when is_map(proof) -> {:unconfirmed, proof}
      _ -> :unconfirmed
    end
  end

  defp wait_for_work(opts, jobs, in_flight, deadline, budget) do
    poll = Keyword.get(opts, :poll_ms, 50)
    grace = min(3000, div(budget, 5))

    case await_idle(jobs, in_flight, deadline - grace, poll) do
      :ok ->
        :ok

      :unconfirmed ->
        # Use the same in-band cancellation owned by the ordinary shutdown
        # drain, leaving the original deadline for handlers to emit settlement.
        cut =
          Keyword.get(opts, :cut, fn ->
            Enum.each(Admission.pids(), &Pump.cut(&1, :drain_deadline))
            :ok
          end)

        with :ok <- cut.(), do: await_idle(jobs, in_flight, deadline, poll)
    end
  end

  defp await_idle(jobs, in_flight, deadline, poll) do
    case {jobs.(), in_flight.(), remaining(deadline)} do
      {%{paused: true, running: 0}, 0, left} when left > 0 ->
        :ok

      {_, _, 0} ->
        :unconfirmed

      {_, _, left} ->
        Process.sleep(min(poll, left))
        await_idle(jobs, in_flight, deadline, poll)
    end
  end

  defp remaining(deadline), do: max(0, deadline - System.monotonic_time(:millisecond))

  defp pause_jobs do
    case Oban.pause_all_queues(Oban, local_only: true) do
      :ok -> :ok
      _ -> :unconfirmed
    end
  end

  defp jobs do
    expected = Keyword.keys(Oban.config().queues)
    queues = Enum.to_list(Oban.check_all_queues())
    present = Enum.map(queues, & &1.queue)

    %{
      paused: Enum.all?(queues, & &1.paused) and Enum.all?(expected, &(to_string(&1) in present)),
      running: Enum.sum(Enum.map(queues, &length(&1.running)))
    }
  end
end
