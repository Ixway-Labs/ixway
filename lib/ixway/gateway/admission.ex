defmodule Ixway.Gateway.Admission do
  @moduledoc """
  A node-wide resource-overload shed valve. This protects memory and the
  observation pipeline; `Ixway.Gateway.EconomicAdmission` separately makes
  evidence-gated displacement decisions after parsing, defaulting to admit
  without an accepted artifact. Saturation guides routing, not this valve.

  The resource valve refuses
  *before* the body is read, with a 529 + Retry-After that clients already
  retry with backoff. Two O(1) signals, checked per request:

    * **node in-flight ceiling** — an ETS counter of requests currently
      inside the chat path, monitor-backed so a killed handler process can
      never leak a slot.
    * **observe backlog** — `Ixway.Observe.Progress.pending/0`, two atomic
      counter reads. Shedding new work beats dropping settled observations,
      so this trips well before the producer queue's own drop watermark.

  Limits live under `config :ixway, Ixway.Gateway.Admission`; `:infinity`
  disables a signal.
  """

  use GenServer

  alias Ixway.Observe.Progress
  alias Ixway.Operator.Settings

  @table :ixway_admission
  @count_key :in_flight

  @doc "Starts the node's admission controller for bounding concurrent gateway work."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Claims an in-flight slot, or says why the request must be shed.

  Callers must pair `:ok` with `leave/0` (an `after` clause); the monitor is
  the backstop for handler processes that die without one.
  """
  @spec enter() :: :ok | {:shed, :node_saturated | :observe_backlog | :gateway_draining}
  def enter do
    limits = limits()
    count = :ets.update_counter(@table, @count_key, 1, {@count_key, 0})

    cond do
      Ixway.Drain.admission_closed?() ->
        release_slot()
        shed(:gateway_draining)

      limits.max_in_flight != :infinity and count > limits.max_in_flight ->
        release_slot()
        shed(:node_saturated)

      limits.max_observe_pending != :infinity and
          Progress.pending() > limits.max_observe_pending ->
        release_slot()
        shed(:observe_backlog)

      true ->
        GenServer.cast(__MODULE__, {:watch, self()})
        :ok
    end
  end

  @doc "Releases the slot claimed by `enter/0`."
  @spec leave() :: :ok
  def leave, do: GenServer.cast(__MODULE__, {:leave, self()})

  @doc "Requests currently inside the chat path on this node."
  @spec in_flight() :: non_neg_integer()
  def in_flight do
    case :ets.lookup(@table, @count_key) do
      [{@count_key, count}] -> max(count, 0)
      [] -> 0
    end
  end

  @doc """
  The processes holding a slot right now. Read once, by a stopping node's
  drain at its deadline (ADR-0196), so it is a call to the server rather
  than another table: the request path never pays for it.
  """
  @spec pids() :: [pid()]
  def pids, do: GenServer.call(__MODULE__, :pids)

  ## Server

  @impl true
  def init(_opts) do
    :ets.new(@table, [
      :named_table,
      :set,
      :public,
      read_concurrency: true,
      write_concurrency: true
    ])

    :ets.insert(@table, {@count_key, 0})
    {:ok, %{}}
  end

  @impl true
  def handle_call(:pids, _from, refs), do: {:reply, Map.keys(refs), refs}

  @impl true
  def handle_cast({:watch, pid}, refs) do
    # Monitoring an already-dead pid delivers :DOWN immediately, so a caller
    # that died between its counter bump and this cast still gets released.
    {:noreply, Map.put(refs, pid, Process.monitor(pid))}
  end

  def handle_cast({:leave, pid}, refs) do
    case Map.pop(refs, pid) do
      {nil, refs} ->
        # Already released by :DOWN.
        {:noreply, refs}

      {ref, refs} ->
        Process.demonitor(ref, [:flush])
        release_slot()
        {:noreply, refs}
    end
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, refs) do
    case Map.pop(refs, pid) do
      {nil, refs} ->
        {:noreply, refs}

      {_ref, refs} ->
        release_slot()
        {:noreply, refs}
    end
  end

  defp release_slot do
    :ets.update_counter(@table, @count_key, -1, {@count_key, 0})
  end

  defp shed(reason) do
    :telemetry.execute([:ixway, :gateway, :shed], %{count: 1}, %{reason: reason})
    {:shed, reason}
  end

  defp limits do
    %{
      max_in_flight: Settings.value!("gateway.admission.max_in_flight"),
      max_observe_pending: Settings.value!("gateway.admission.max_observe_pending")
    }
  end
end
