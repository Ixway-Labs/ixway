defmodule Ixway.Gateway.Dispatch do
  @moduledoc """
  Bounded priority dispatch. Standalone admission reads a scoped policy row.
  Immediate admission tests the limits and increments the counters in one ETS
  operation. Only waiters use the server.
  Leases belong to request processes and release once, including on a crash.

  `routing.dispatch` declares backend limits, foreground reserves, queue bounds
  and maximum waits. `node_limits` assigns disjoint static allowances to named
  gateway nodes; their sum may not exceed the backend limit. An unassigned node
  cannot consume an allowance. These are operator allocations, not inferred
  from eventually consistent fleet depth. Running work is never preempted.

  Aging wakes an old background waiter to borrow reserved capacity; FIFO breaks
  ties. Tables survive coordinator restarts via the application supervisor heir,
  so active leases do not disappear and reopen capacity while streams still run.
  Queue entries contain no prompts or credentials.
  A process monitor handles abandoned waiters; every wait also has a deadline.
  """
  use GenServer
  alias Ixway.Gateway.Registry
  alias Ixway.ManagedPolicy
  alias Ixway.Operator.{Settings, SettingsCache}

  @counts __MODULE__.Counts
  @leases __MODULE__.Leases
  @waits __MODULE__.Waits
  @setting "routing.dispatch"

  # Match variables for the two counters shared by static rows and dynamic grants.
  @active_slots :"$1"
  @batch_slots :"$2"
  @grant_revision :"$3"
  @grant_limit :"$4"
  @grant_deadline :"$5"
  @grant_policy :"$6"

  @doc "Starts the owner of dispatch leases and bounded priority queues."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Reads the current dispatch limits for this backend."
  @spec policy(String.t()) :: map() | nil
  def policy(backend), do: policy(backend, [])

  defp policy(backend, members) do
    if ManagedPolicy.setting_locked?(@setting) do
      policies = Settings.value!(@setting)

      policies[backend] ||
        if(Enum.any?(members, &Map.has_key?(policies, &1)), do: :member_configured)
    else
      SettingsCache.dispatch_policy(backend, members)
    end
  end

  @doc "Reserves capacity at the requested priority, subject to the backend's queue and wait limits."
  @spec acquire(String.t(), atom(), non_neg_integer() | nil) ::
          {:ok, reference() | nil, integer()} | {:error, atom()}
  def acquire(backend, priority, wait_ms \\ nil) do
    case policy(backend) do
      nil -> acquire_unconfigured(backend, priority, wait_ms)
      config -> acquire_configured(backend, priority, config, wait_ms)
    end
  end

  # Adding a resource group must not silently abandon a member's existing
  # admission policy. The membership index is derived off the request path.
  defp acquire_unconfigured(<<"resource:", _::binary>> = key, priority, wait_ms) do
    with members when is_list(members) <- Registry.resource_members(key),
         bounded when length(bounded) <= 64 <- Enum.take(members, 65) do
      case policy(key, bounded) do
        :member_configured -> {:error, :resource_policy_missing}
        nil -> {:ok, nil, 0}
        config -> acquire_configured(key, priority, config, wait_ms)
      end
    else
      _ -> {:error, :resource_policy_missing}
    end
  end

  defp acquire_unconfigured(_key, _priority, _wait_ms), do: {:ok, nil, 0}

  defp acquire_configured(backend, priority, config, wait_ms) do
    started = now()

    configured_wait =
      Map.get(
        config,
        if(priority == :batch, do: "batch_wait_ms", else: "wait_ms"),
        if(priority == :batch, do: 30_000, else: 1_000)
      )

    wait = if is_nil(wait_ms), do: configured_wait, else: min(wait_ms, configured_wait)

    case reserve(backend, priority, config, self(), false) do
      {:ok, lease} -> {:ok, lease, 0}
      :full -> capacity_wait(backend, priority, config, started, wait)
    end
  rescue
    ArgumentError -> {:error, :unavailable}
  catch
    :exit, {:timeout, _call} -> {:error, :queue_timeout}
    :exit, _reason -> {:error, :unavailable}
  end

  defp capacity_wait(backend, priority, config, started, wait) do
    # Retain immediate refusals as demand too: a zero-allowance node whose
    # callers use wait=0 must be able to request a share at the next heartbeat.
    if config["dynamic"] == true,
      do: :ets.update_counter(@waits, {backend, :demand}, {2, 1}, {{backend, :demand}, 0})

    if wait == 0, do: {:error, :capacity}, else: enqueue(backend, priority, config, started, wait)
  end

  defp enqueue(backend, priority, config, started, wait) do
    # Reserve the queue slot before messaging the coordinator: its mailbox is
    # part of the queue bound, not an unbounded waiting room ahead of it.
    count = :ets.update_counter(@waits, backend, {2, 1}, {backend, 0})

    if count <= Map.get(config, "queue_limit", 128) do
      remaining = max(started + wait - now(), 0)
      GenServer.call(__MODULE__, {:wait, backend, priority, started, wait}, remaining + 50)
    else
      release_wait(backend)
      {:error, :queue_full}
    end
  end

  defp release_wait(backend),
    do: :ets.update_counter(@waits, backend, {2, -1, 0, 0}, {backend, 0})

  @doc "Returns a dispatch lease and accepts nil when no reservation was required."
  @spec release(reference() | nil) :: :ok
  def release(nil), do: :ok

  def release(lease) do
    case :ets.take(@leases, lease) do
      [{^lease, backend, _pid, background}] ->
        :ets.update_counter(@counts, backend, [{2, -1}, {3, -background}])
        GenServer.cast(__MODULE__, {:released, lease, backend})

      [] ->
        :ok
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Reports current use and limits for this backend's local dispatch queue."
  @spec snapshot(String.t()) :: map()
  def snapshot(backend) do
    active =
      case :ets.lookup(@counts, backend) do
        [{_, count, background}] ->
          %{active: count, background: background}

        [{_, count, background, revision, limit, deadline, _}] ->
          %{
            active: count,
            background: background,
            grant_revision: revision,
            grant_limit: limit,
            grant_expires_in_ms: max(deadline - now(), 0)
          }

        [] ->
          %{active: 0, background: 0}
      end

    queued =
      case :ets.lookup(@waits, backend) do
        [{_, count}] -> count
        [] -> 0
      end

    Map.put(active, :queued, queued)
  rescue
    ArgumentError -> %{active: 0, background: 0, queued: 0}
  end

  defp reserve(backend, priority, config, pid, queued?) do
    background = if priority in [:batch, :aged_batch], do: 1, else: 0
    reserved = if priority == :batch, do: Map.get(config, "foreground_reserved", 0), else: 0
    :ets.insert_new(@counts, {backend, 0, 0})

    if (queued? or snapshot(backend).queued == 0) and
         reserve_slot(backend, config, background, reserved) do
      lease = make_ref()
      :ets.insert(@leases, {lease, backend, pid, background})
      GenServer.cast(__MODULE__, {:watch, lease, pid})
      {:ok, lease}
    else
      :full
    end
  end

  # Bind the counts inside the keyed replacement. A separate lookup followed
  # by a bounded CAS loop could report a full backend merely because other
  # callers had acquired or released a lease between those operations.
  defp reserve_slot(backend, %{"dynamic" => true} = config, background, reserved) do
    row =
      {backend, @active_slots, @batch_slots, @grant_revision, @grant_limit, @grant_deadline,
       @grant_policy}

    checks = [{:"=:=", @grant_policy, {:const, config}}, {:>, @grant_deadline, now()}]
    take_slot(row, @grant_limit, background, reserved, checks)
  end

  defp reserve_slot(backend, config, background, reserved) do
    take_slot({backend, @active_slots, @batch_slots}, allowance(config), background, reserved, [])
  end

  defp take_slot(row, limit, background, reserved, checks) do
    checks = [{:<, @active_slots, limit} | checks]

    # A local grant can be smaller than the entire foreground reserve.
    checks =
      if background == 1,
        do: [{:<, {:+, @batch_slots, reserved}, limit} | checks],
        else: checks

    next =
      row
      |> put_elem(1, {:+, @active_slots, 1})
      |> put_elem(2, {:+, @batch_slots, background})

    :ets.select_replace(@counts, [{row, checks, [{next}]}]) == 1
  end

  defp allowance(%{"node_limits" => nodes}) when map_size(nodes) > 0,
    do: Map.get(nodes, Atom.to_string(node()), 0)

  defp allowance(config), do: config["limit"]

  @doc "A fence and its active count are read from the SAME CAS row."
  @spec allocation_snapshot(String.t()) :: map()
  def allocation_snapshot(backend) do
    state =
      case :ets.lookup(@counts, backend) do
        [{_, active, _, revision, _, _, _}] ->
          Map.merge(snapshot(backend), %{active: active, revision: revision})

        _ ->
          Map.put(snapshot(backend), :revision, nil)
      end

    demand =
      case :ets.take(@waits, {backend, :demand}) do
        [{_, count}] -> count
        [] -> 0
      end

    Map.put(state, :demand, demand)
  end

  @doc "Installs a grant revision while preserving the active lease counts."
  @spec install_grant(String.t(), map(), non_neg_integer(), non_neg_integer(), integer()) :: :ok
  def install_grant(backend, config, revision, limit, deadline) do
    :ets.insert_new(@counts, {backend, 0, 0})
    install_fence(backend, config, revision, limit, deadline)
    GenServer.cast(__MODULE__, {:released, nil, backend})
    :ok
  end

  defp install_fence(backend, signature, revision, limit, deadline) do
    [old] = :ets.lookup(@counts, backend)
    stale = tuple_size(old) == 7 and elem(old, 3) > revision

    unless stale do
      next = {backend, elem(old, 1), elem(old, 2), revision, limit, deadline, signature}

      if :ets.select_replace(@counts, [{old, [], [{:const, next}]}]) == 0,
        do: install_fence(backend, signature, revision, limit, deadline)
    end
  end

  @impl true
  def init(_opts) do
    for table <- [@counts, @leases, @waits], :ets.whereis(table) == :undefined do
      :ets.new(table, [
        :named_table,
        :set,
        :public,
        {:heir, Process.whereis(Ixway.Supervisor), nil},
        read_concurrency: true,
        write_concurrency: true
      ])
    end

    :ets.delete_all_objects(@waits)

    for {lease, _backend, pid, _background} <- :ets.tab2list(@leases),
        do: GenServer.cast(self(), {:watch, lease, pid})

    {:ok, %{queues: %{}, monitors: %{}, leases: %{}}}
  end

  @impl true
  def handle_call({:wait, backend, priority, started, wait}, {pid, _tag} = from, state) do
    config = policy(backend)
    queue = Map.get(state.queues, backend, [])

    cond do
      config == nil ->
        release_wait(backend)
        {:reply, {:ok, nil, now() - started}, state}

      now() >= started + wait ->
        release_wait(backend)
        {:reply, {:error, :queue_timeout}, state}

      true ->
        ref = Process.monitor(pid)

        timer =
          Process.send_after(self(), {:expired, backend, ref}, max(started + wait - now(), 0))

        aging_timer =
          Process.send_after(self(), {:aged, backend}, Map.get(config, "aging_ms", 10_000))

        item = %{
          ref: ref,
          timer: timer,
          aging_timer: aging_timer,
          from: from,
          pid: pid,
          priority: priority,
          started: started,
          deadline: started + wait
        }

        state = put_queue(state, backend, [item | queue])
        {:noreply, drain(state, backend)}
    end
  end

  @impl true
  def handle_cast({:watch, lease, pid}, state) do
    if :ets.member(@leases, lease) do
      ref = Process.monitor(pid)

      {:noreply,
       %{
         state
         | monitors: Map.put(state.monitors, ref, lease),
           leases: Map.put(state.leases, lease, ref)
       }}
    else
      {:noreply, state}
    end
  end

  def handle_cast({:released, lease, backend}, state) do
    {ref, leases} = Map.pop(state.leases, lease)
    if ref, do: Process.demonitor(ref, [:flush])
    state = %{state | leases: leases, monitors: Map.delete(state.monitors, ref)}
    {:noreply, drain(state, backend)}
  end

  @impl true
  def handle_info({:aged, backend}, state), do: {:noreply, drain(state, backend)}

  def handle_info({:expired, backend, ref}, state) do
    {:noreply, state |> remove_waiter(backend, ref, true) |> drain(backend)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case state.monitors[ref] do
      nil ->
        state = Enum.reduce(Map.keys(state.queues), state, &remove_waiter(&2, &1, ref, false))
        {:noreply, state}

      lease ->
        release(lease)
        {:noreply, state}
    end
  end

  defp drain(state, backend) do
    config = policy(backend)
    current = now()

    queue =
      Map.get(state.queues, backend, [])
      |> Enum.sort_by(&{priority(&1, config, current), &1.started, &1.ref})

    {remaining, state} =
      Enum.reduce(queue, {[], state}, fn item, {remaining, state} ->
        result = admit_waiter(item, backend, config, current)

        case result do
          :full ->
            {[item | remaining], state}

          reply ->
            release_wait(backend)
            Process.cancel_timer(item.timer)
            Process.cancel_timer(item.aging_timer)
            Process.demonitor(item.ref, [:flush])
            GenServer.reply(item.from, reply)
            {remaining, state}
        end
      end)

    put_queue(state, backend, remaining)
  end

  defp admit_waiter(item, backend, config, current) do
    cond do
      current >= item.deadline ->
        {:error, :queue_timeout}

      config == nil ->
        {:ok, nil, current - item.started}

      true ->
        class =
          if item.priority == :batch and priority(item, config, current) < 0,
            do: :aged_batch,
            else: item.priority

        case reserve(backend, class, config, item.pid, true) do
          {:ok, lease} -> {:ok, lease, current - item.started}
          :full -> :full
        end
    end
  end

  defp priority(item, config, current) do
    age = Map.get(config || %{}, "aging_ms", 10_000)

    if current - item.started >= age do
      -1
    else
      case item.priority do
        :critical -> 0
        :batch -> 2
        _ -> 1
      end
    end
  end

  defp remove_waiter(state, backend, ref, reply?) do
    {removed, kept} = Enum.split_with(Map.get(state.queues, backend, []), &(&1.ref == ref))

    Enum.each(removed, fn item ->
      release_wait(backend)
      Process.cancel_timer(item.timer)
      Process.cancel_timer(item.aging_timer)
      Process.demonitor(item.ref, [:flush])
      if reply?, do: GenServer.reply(item.from, {:error, :queue_timeout})
    end)

    put_queue(state, backend, kept)
  end

  defp put_queue(state, backend, queue) do
    queues =
      if queue == [],
        do: Map.delete(state.queues, backend),
        else: Map.put(state.queues, backend, queue)

    %{state | queues: queues}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
