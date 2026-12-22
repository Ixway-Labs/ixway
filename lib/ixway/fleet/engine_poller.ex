defmodule Ixway.Fleet.EnginePoller do
  @moduledoc """
  Opt-in, bounded asynchronous engine polling with deterministic ownership.

  At most four workers run on a node. A 250 ms tick schedules only enabled,
  owned backends that are due; each result is fenced against endpoint changes
  and batched into the next tick's broadcast. A timeout kills the worker.
  Disabled deployments perform no HTTP reads. No caller on the gateway path
  waits for this process or for an engine.
  """
  use GenServer

  alias Ixway.Fleet.EngineAdapter
  alias Ixway.Gateway.{EngineCapacity, Registry}

  @tick_ms 250
  @workers 4

  @doc "Starts the named process that schedules telemetry reads for locally owned targets."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc false
  @spec reset() :: :ok
  def reset, do: GenServer.call(__MODULE__, :reset)

  @impl true
  def init(_opts) do
    # Monitors report worker failures; links guarantee an untrappable
    # coordinator kill cannot leave old workers beside its replacement.
    Process.flag(:trap_exit, true)
    Process.send_after(self(), :tick, @tick_ms)

    {:ok,
     %{
       generation: {System.system_time(:microsecond), System.unique_integer([:positive])},
       sequence: 0,
       next: %{},
       tasks: %{},
       pending: %{}
     }}
  end

  @impl true
  def handle_call(:reset, _from, state) do
    Enum.each(state.tasks, fn {_token, task} ->
      Process.exit(task.pid, :kill)
      Process.cancel_timer(task.timer)
      Process.demonitor(task.monitor, [:flush])
    end)

    {:reply, :ok, %{state | tasks: %{}, next: %{}, pending: %{}}}
  end

  @impl true
  def handle_info(:tick, state) do
    state = flush(state)

    backends =
      Enum.filter(
        Registry.backends(),
        &(EngineCapacity.enabled?(&1) and EngineCapacity.owner(&1.id) == node())
      )

    ids = MapSet.new(backends, & &1.id)
    next = Map.filter(state.next, fn {id, _} -> MapSet.member?(ids, id) end)
    state = cancel_obsolete_tasks(%{state | next: next}, backends)

    # Freshly enabled endpoints come first, then the oldest due read. A fixed
    # registry walk lets four reads slower than their interval reclaim every
    # slot forever, starving the rest of the fleet.
    state =
      backends |> Enum.sort_by(&schedule_order(&1, state)) |> Enum.reduce(state, &schedule/2)

    Process.send_after(self(), :tick, @tick_ms)
    {:noreply, state}
  end

  def handle_info({:sample, token, result}, state) do
    case Map.pop(state.tasks, token) do
      {nil, _tasks} ->
        {:noreply, state}

      {task, tasks} ->
        Process.cancel_timer(task.timer)
        Process.demonitor(task.monitor, [:flush])
        envelope = EngineCapacity.envelope(task.backend, result, state.generation, task.sequence)
        pending = Map.put(state.pending, task.backend.id, envelope)
        {:noreply, %{state | tasks: tasks, pending: pending}}
    end
  end

  def handle_info({:timeout, token}, state) do
    case state.tasks[token] do
      nil ->
        {:noreply, state}

      task ->
        Process.exit(task.pid, :kill)
        handle_info({:sample, token, {:error, :timeout}}, state)
    end
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    case Enum.find(state.tasks, fn {_token, task} -> task.monitor == monitor end) do
      nil -> {:noreply, state}
      {token, _task} -> handle_info({:sample, token, {:error, :unavailable}}, state)
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.tasks, fn {_token, task} -> Process.exit(task.pid, :kill) end)
  end

  defp flush(%{pending: pending} = state) when map_size(pending) == 0, do: state

  defp flush(state) do
    batch = Map.values(state.pending)
    EngineCapacity.ingest_batch(batch)
    EngineCapacity.broadcast(batch)
    %{state | pending: %{}}
  end

  defp schedule_order(backend, state) do
    fingerprint = EngineCapacity.fingerprint(backend)

    case state.next[backend.id] do
      {^fingerprint, at} -> {1, at, backend.id}
      _ -> {0, 0, backend.id}
    end
  end

  defp cancel_obsolete_tasks(state, backends) do
    identities = Map.new(backends, &{&1.id, EngineCapacity.fingerprint(&1)})

    tasks =
      Map.filter(state.tasks, fn {_token, task} ->
        current? = identities[task.backend.id] == EngineCapacity.fingerprint(task.backend)

        if not current? do
          Process.exit(task.pid, :kill)
          Process.cancel_timer(task.timer)
          Process.demonitor(task.monitor, [:flush])
        end

        current?
      end)

    %{state | tasks: tasks}
  end

  defp schedule(backend, state) do
    now = System.monotonic_time(:millisecond)
    fingerprint = EngineCapacity.fingerprint(backend)

    due =
      case state.next[backend.id] do
        {^fingerprint, at} -> at <= now
        _ -> true
      end

    busy = Enum.any?(state.tasks, fn {_token, task} -> task.backend.id == backend.id end)

    if due and not busy and map_size(state.tasks) < @workers do
      parent = self()
      token = make_ref()

      {pid, monitor} =
        :erlang.spawn_opt(fn -> send(parent, {:sample, token, EngineAdapter.poll(backend)}) end, [
          :link,
          :monitor
        ])

      timeout = EngineCapacity.telemetry(backend, "timeout_ms", 2_000)
      # llama.cpp may read /slots after an unavailable /metrics endpoint.
      timer = Process.send_after(self(), {:timeout, token}, timeout * 2 + 500)

      task = %{
        pid: pid,
        monitor: monitor,
        timer: timer,
        backend: backend,
        sequence: state.sequence + 1
      }

      interval = EngineCapacity.telemetry(backend, "interval_ms", 1_000)

      %{
        state
        | tasks: Map.put(state.tasks, token, task),
          next:
            Map.put(state.next, backend.id, {fingerprint, now + interval + :rand.uniform(50)}),
          sequence: task.sequence
      }
    else
      state
    end
  end
end
