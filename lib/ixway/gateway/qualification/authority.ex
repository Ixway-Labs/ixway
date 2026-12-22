defmodule Ixway.Gateway.Qualification.Authority do
  @moduledoc """
  Expiring node-local authority published from successful primary-store reads.

  Requests read ETS only. Database work runs in one bounded background task;
  a failed refresh never renews permission. Grant deadlines are remembered for
  the whole runtime epoch so a clock rollback or older snapshot cannot renew
  an expired or withdrawn grant. Losing this process changes the boot identity;
  previously preallocated resource leases then require owner recovery.
  """
  use GenServer
  alias Ixway.Gateway.Qualification.Contract
  alias Ixway.LocalInference.{Control, Resource}

  @table __MODULE__.Snapshot
  @runtime_key {__MODULE__, :runtime_id}
  @fresh_ms 15_000
  @refresh_ms 5_000
  @history_limit 4_096

  @doc "Starts the node-local grant and work lease authority."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Returns the runtime identity retained for this VM, if initialized."
  @spec runtime_id() :: String.t() | nil
  def runtime_id, do: :persistent_term.get(@runtime_key, nil)

  @doc "Returns the current authority boot identity while its table exists."
  @spec boot_id() :: String.t() | nil
  def boot_id do
    case :ets.lookup(@table, :boot) do
      [{:boot, boot}] -> boot
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc "Reads a key grant only while both the snapshot and the grant remain valid."
  @spec lookup(key_id :: String.t()) :: {:ok, map()} | {:error, atom()}
  def lookup(key_id) do
    now = System.monotonic_time(:millisecond)

    with [{:current, table, expires}] <- :ets.lookup(@table, :current),
         true <- now < expires,
         [{^key_id, entry}] <- :ets.lookup(table, key_id),
         true <- now < entry.valid_until do
      {:ok, entry}
    else
      _ -> {:error, :qualification_authority_unavailable}
    end
  rescue
    ArgumentError -> {:error, :qualification_authority_unavailable}
  end

  @doc "Returns a permitted local resource only when its snapshot is fresh and outstanding work is known."
  @spec resource(String.t()) :: {:ok, map()} | {:error, atom()}
  def resource(key) do
    with [{:current, table, expires}] <- :ets.lookup(@table, :current),
         true <- System.monotonic_time(:millisecond) < expires,
         false <- :ets.member(@table, {:uncertain, key}),
         [{{:resource, ^key}, %{permitted: true, resource: resource}}] <-
           :ets.lookup(table, {:resource, key}) do
      {:ok, resource}
    else
      true -> {:error, :physical_work_uncertain}
      _ -> {:error, :physical_resource_unavailable}
    end
  rescue
    ArgumentError -> {:error, :physical_resource_unavailable}
  end

  @doc "Fresh bounded work counts for the single-owner assignment, never device utilization or peer estimates."
  @spec resource_summary(String.t()) :: {:ok, map()} | {:error, atom()}
  def resource_summary(key) do
    with [{:current, table, expires}] <- :ets.lookup(@table, :current),
         true <- System.monotonic_time(:millisecond) < expires,
         [{{:resource, ^key}, %{permitted: true, resource: resource}}] <-
           :ets.lookup(table, {:resource, key}) do
      work =
        case :ets.lookup(@table, {:held, key}) do
          [{{:held, ^key}, state}] -> state
          [] -> :idle
        end

      {:ok,
       %{
         resource_generation: resource.generation,
         scope: :single_owner_preallocation,
         active: if(work == :active, do: 1, else: 0),
         uncertain: if(work == :uncertain, do: 1, else: 0),
         remaining_work: :unknown,
         device_work: :unknown,
         peer_work_estimate: :not_qualified
       }}
    else
      _ -> {:error, :physical_resource_unavailable}
    end
  rescue
    ArgumentError -> {:error, :physical_resource_unavailable}
  end

  @type work_receipt :: %{
          lease: reference(),
          work_id: String.t(),
          resource_key: String.t(),
          resource_generation: integer()
        }
  @doc "Requests a work receipt for the specified resource generation and request."
  @spec acquire_work(String.t(), integer(), String.t(), map() | nil) ::
          {:ok, work_receipt()} | {:error, atom()}
  def acquire_work(key, generation, request_id, trial \\ nil),
    do: GenServer.call(__MODULE__, {:acquire_work, key, generation, request_id, trial})

  @doc "Reports the outcome of work associated with a lease or receipt."
  @spec finish_work(reference() | work_receipt(), atom()) :: :ok
  def finish_work(%{lease: lease}, result), do: finish_work(lease, result)
  def finish_work(lease, result), do: GenServer.call(__MODULE__, {:finish_work, lease, result})

  @doc "Closes admission for the specified resource generation."
  @spec close_resource(String.t(), integer()) :: :ok
  def close_resource(key, generation),
    do: GenServer.call(__MODULE__, {:close_resource, key, generation})

  @doc "Lists the work tracked by this node’s authority."
  @spec work_summary() :: [map()]
  def work_summary, do: GenServer.call(__MODULE__, :work_summary)

  @doc "Requests an asynchronous refresh of the local authority snapshot."
  @spec refresh() :: :ok
  def refresh, do: GenServer.cast(__MODULE__, :refresh)

  @doc "Administrative synchronization; inference never waits for this call."
  @spec refresh_sync() :: :ok | {:error, atom()}
  def refresh_sync, do: GenServer.call(__MODULE__, :refresh, 10_000)

  @doc "Bind a newly committed local grant to its original monotonic deadline."
  @spec register_issued(String.t(), String.t(), integer()) :: :ok | {:error, atom()}
  def register_issued(id, boot, deadline),
    do: GenServer.call(__MODULE__, {:issued, id, boot, deadline})

  @doc "Remember a committed withdrawal even when the grant was never published locally."
  @spec withdraw(String.t()) :: :ok
  def withdraw(id), do: GenServer.call(__MODULE__, {:withdraw, id})

  @doc "Native serial resource custody contract implemented by this gateway revision."
  @spec admission_contract() :: non_neg_integer()
  def admission_contract, do: 1

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :set, :protected, read_concurrency: true])
    if is_nil(runtime_id()), do: :persistent_term.put(@runtime_key, Ecto.UUID.generate())
    boot = Ecto.UUID.generate()
    :ets.insert(@table, {:boot, boot})
    if Application.get_env(:ixway, :warm_caches, true), do: send(self(), :refresh)

    {:ok,
     %{
       boot: boot,
       holds: %{},
       monitors: %{},
       resource_epochs: %{},
       resource_closed: %{},
       trial_consumed: MapSet.new(),
       pending: nil,
       refresh_again: false,
       timer: nil,
       waiters: [],
       deadlines: %{},
       closed: MapSet.new(),
       previous: MapSet.new()
     }}
  end

  @impl true
  def handle_call({:acquire_work, key, generation, request_id, trial}, {pid, _tag}, state) do
    case {resource(key), Map.get(state.holds, key)} do
      {{:ok, %{generation: ^generation}}, nil} ->
        if trial_permitted?(trial, state) do
          acquire_owned_work(state, key, generation, request_id, pid, trial)
        else
          {:reply, {:error, :trial_step_consumed}, state}
        end

      {{:error, :physical_work_uncertain}, _} ->
        {:reply, {:error, :physical_work_uncertain}, state}

      {{:ok, _}, %{state: :uncertain}} ->
        {:reply, {:error, :physical_work_uncertain}, state}

      {{:ok, _}, %{}} ->
        {:reply, {:error, :physical_resource_busy}, state}

      _ ->
        {:reply, {:error, :physical_resource_unavailable}, state}
    end
  end

  def handle_call({:finish_work, lease, result}, {pid, _tag}, state) do
    state =
      case Enum.find(state.holds, fn {_key, hold} -> hold.lease == lease and hold.pid == pid end) do
        {key, hold} when result in [:completed, :not_dispatched] ->
          :ets.delete(@table, {:uncertain, key})
          :ets.delete(@table, {:held, key})
          Process.demonitor(hold.monitor, [:flush])

          %{
            state
            | holds: Map.delete(state.holds, key),
              monitors: Map.delete(state.monitors, hold.monitor)
          }

        {key, hold} ->
          :ets.insert(@table, {{:uncertain, key}, true})
          :ets.insert(@table, {{:held, key}, :uncertain})
          %{state | holds: Map.put(state.holds, key, %{hold | state: :uncertain})}

        nil ->
          state
      end

    {:reply, :ok, state}
  end

  def handle_call({:close_resource, key, generation}, _from, state) do
    closed = Map.update(state.resource_closed, key, generation, &max(&1, generation))

    case :ets.lookup(@table, :current) do
      [{:current, table, _}] -> :ets.delete(table, {:resource, key})
      [] -> :ok
    end

    {:reply, :ok, %{state | resource_closed: closed}}
  end

  def handle_call(:work_summary, _from, state) do
    rows =
      Enum.map(state.holds, fn {key, hold} ->
        Map.take(hold, [:work_id, :generation, :request_id, :state])
        |> Map.put(:resource_key, key)
      end)

    {:reply, rows, state}
  end

  def handle_call({:issued, id, boot, deadline}, _from, state) do
    now = System.monotonic_time(:millisecond)

    if is_binary(id) and byte_size(id) == 36 and boot == state.boot and is_integer(deadline) and
         deadline > now and
         deadline <= now + 300_000 and map_size(state.deadlines) < @history_limit and
         not MapSet.member?(state.closed, id) do
      deadlines = Map.update(state.deadlines, id, deadline, &min(&1, deadline))
      {:reply, :ok, %{state | deadlines: deadlines}}
    else
      {:reply, {:error, :grant_activation_unavailable}, state}
    end
  end

  def handle_call({:withdraw, id}, _from, state) do
    case :ets.lookup(@table, :current) do
      [{:current, table, _expires}] ->
        for {key, %{grant: %{id: ^id}}} <- :ets.tab2list(table), do: :ets.delete(table, key)

      [] ->
        :ok
    end

    {:reply, :ok, %{state | closed: MapSet.put(state.closed, id)}}
  end

  def handle_call(:refresh, _from, %{waiters: waiters} = state) when length(waiters) >= 32,
    do: {:reply, {:error, :refresh_busy}, state}

  def handle_call(:refresh, from, state),
    do: {:noreply, start_refresh(%{state | waiters: [from | state.waiters]})}

  @impl true
  def handle_cast(:refresh, state), do: {:noreply, start_refresh(state)}

  @impl true
  def handle_info(:refresh, state), do: {:noreply, start_refresh(state)}

  def handle_info({ref, result}, %{pending: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {reply, state} = accept(result, %{state | pending: nil})
    finish_refresh(reply, state)
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{pending: %{ref: ref}} = state) do
    finish_refresh({:error, :qualification_authority_unavailable}, %{state | pending: nil})
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _} ->
        {:noreply, state}

      {key, monitors} ->
        :ets.insert(@table, {{:uncertain, key}, true})
        :ets.insert(@table, {{:held, key}, :uncertain})
        holds = Map.update!(state.holds, key, &%{&1 | state: :uncertain})
        {:noreply, %{state | holds: holds, monitors: monitors}}
    end
  end

  def handle_info({:retire, table}, state) do
    :ets.delete(table)
    {:noreply, state}
  end

  defp start_refresh(%{pending: nil} = state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    task = Task.Supervisor.async_nolink(Ixway.LocalInference.Tasks, &Control.snapshot/0)
    %{state | pending: task, timer: nil, refresh_again: false}
  end

  # A post-commit synchronization cannot join a read that began before that
  # commit. Coalesce those callers into one subsequent primary read, retaining
  # their bounded waiters until that read has completed.
  defp start_refresh(state), do: %{state | refresh_again: true}

  defp finish_refresh(_reply, %{refresh_again: true} = state),
    do: {:noreply, start_refresh(state)}

  defp finish_refresh(reply, state) do
    Enum.each(state.waiters, &GenServer.reply(&1, reply))
    {:noreply, schedule(%{state | waiters: []})}
  end

  defp schedule(state) do
    if state.timer, do: Process.cancel_timer(state.timer)

    timer =
      if Application.get_env(:ixway, :warm_caches, true),
        do: Process.send_after(self(), :refresh, @refresh_ms)

    %{state | timer: timer}
  end

  defp accept({:ok, snapshot}, state) do
    ids = MapSet.new(snapshot.grants ++ snapshot.runs, & &1.id)
    closed = MapSet.union(state.closed, MapSet.difference(state.previous, ids))
    state = %{state | closed: closed, previous: ids}

    if map_size(state.deadlines) + MapSet.size(closed) >= @history_limit do
      {{:error, :authority_history_full}, state}
    else
      publish(snapshot, state)
    end
  end

  defp accept({:error, _reason}, state),
    do: {{:error, :qualification_authority_unavailable}, state}

  defp publish(snapshot, state) do
    table = :ets.new(__MODULE__, [:set, :protected, read_concurrency: true])
    resources = Map.new(snapshot.resources, &{&1.key, &1})

    state = publish_resources(table, resources, state)
    keys = Map.new(snapshot.keys, fn {key, allowed} -> {key.id, {key, allowed}} end)
    grouped = Enum.group_by(snapshot.grants, & &1.key_id)

    deadlines = state.deadlines

    publish_grants(table, grouped, resources, keys, snapshot, state)

    publish_trials(table, snapshot, state, keys, resources)

    old =
      case :ets.lookup(@table, :current) do
        [{:current, old, _}] -> old
        [] -> nil
      end

    :ets.insert(@table, {:current, table, snapshot.observed_mono + @fresh_ms})
    if old, do: Process.send_after(self(), {:retire, old}, 1_000)
    {:ok, %{state | deadlines: deadlines}}
  end

  defp publish_resources(table, resources, state) do
    epochs =
      Enum.reduce(resources, state.resource_epochs, fn {key, resource}, epochs ->
        Map.update(epochs, key, resource.generation, &max(&1, resource.generation))
      end)

    closed =
      Enum.reduce(state.resource_epochs, state.resource_closed, fn {key, generation}, closed ->
        case Map.get(resources, key) do
          %{state: "leased", generation: current} when current >= generation -> closed
          _ -> Map.update(closed, key, generation, &max(&1, generation))
        end
      end)

    closed =
      Enum.reduce(resources, closed, fn {key, resource}, closed ->
        if owned_resource?(resource, state.boot),
          do: closed,
          else: Map.update(closed, key, resource.generation, &max(&1, resource.generation))
      end)

    for {key, resource} <- resources do
      permitted =
        owned_resource?(resource, state.boot) and resource.generation == epochs[key] and
          resource.generation > Map.get(closed, key, 0)

      :ets.insert(table, {{:resource, key}, %{permitted: permitted, resource: resource}})
    end

    %{state | resource_epochs: epochs, resource_closed: closed}
  end

  defp publish_grants(table, grouped, resources, keys, snapshot, state) do
    deadlines = state.deadlines

    for {_key_id, [grant]} <- grouped,
        not MapSet.member?(state.closed, grant.id),
        :ok == Contract.validate(grant.payload),
        deadline when is_integer(deadline) <- [deadlines[grant.id]],
        {key, true} <- [keys[grant.key_id]],
        key.status == "qualified" and key.project_id == grant.project_id,
        resource when not is_nil(resource) <- [resources[grant.resource_key]],
        resource.state == "leased" and resource.owner_node == Atom.to_string(node()),
        resource.boot_id == state.boot and resource.generation == grant.resource_generation,
        [{{:resource, _}, %{permitted: true}}] <- [:ets.lookup(table, {:resource, resource.key})] do
      :ets.insert(
        table,
        {grant.key_id,
         %{
           grant: grant,
           resource: resource,
           valid_until: min(deadlines[grant.id], snapshot.observed_mono + @fresh_ms)
         }}
      )
    end
  end

  defp publish_trials(table, snapshot, state, keys, resources) do
    steps = Map.new(snapshot.steps, &{&1.run_id, &1})

    for run <- snapshot.runs,
        not MapSet.member?(state.closed, run.id),
        deadline when is_integer(deadline) <- [state.deadlines[run.id]],
        {key, true} <- [keys[run.key_id]],
        key.status == "qualified" and key.role == "qualification" and
          key.project_id == run.project_id,
        resource when not is_nil(resource) <- [resources[run.resource_key]],
        resource.generation == run.resource_generation,
        [{{:resource, _}, %{permitted: true}}] <- [:ets.lookup(table, {:resource, resource.key})],
        step when not is_nil(step) <- [steps[run.id]] do
      payload =
        Map.merge(run.payload, %{
          "entrypoint" => run.payload["model"],
          "cohort" => run.payload["workflow_revision"],
          "version" => 1,
          "request_digests" => [step.request_digest],
          "dialects" => ["openai_chat"],
          "max_request_bytes" => resource.payload["max_request_bytes"],
          "context_tokens" => resource.payload["context_tokens"],
          "template_reserve_tokens" => resource.payload["template_reserve_tokens"],
          "resource_key" => resource.key
        })

      :ets.insert(
        table,
        {run.key_id,
         %{
           grant: %{id: run.id, project_id: run.project_id, payload: payload},
           resource: resource,
           trial: %{run_id: run.id, nonce: step.id},
           deadline: deadline,
           valid_until: min(deadline, snapshot.observed_mono + @fresh_ms)
         }}
      )
    end
  end

  defp owned_resource?(resource, boot) do
    resource.state == "leased" and resource.owner_node == Atom.to_string(node()) and
      resource.boot_id == boot and resource.payload["gateway_runtime_id"] == runtime_id() and
      resource.payload["direct_work"] in ["exclusive", "engine_cap"] and
      resource.payload["membership_fingerprint"] ==
        Resource.membership(resource.key)
  end

  defp acquire_owned_work(state, key, generation, request_id, pid, trial) do
    lease = make_ref()
    monitor = Process.monitor(pid)

    hold = %{
      lease: lease,
      monitor: monitor,
      pid: pid,
      work_id: Ecto.UUID.generate(),
      generation: generation,
      request_id: request_id,
      state: :active
    }

    :ets.insert(@table, {{:held, key}, :active})

    receipt = %{
      lease: lease,
      work_id: hold.work_id,
      resource_key: key,
      resource_generation: generation
    }

    {:reply, {:ok, receipt},
     %{
       state
       | holds: Map.put(state.holds, key, hold),
         trial_consumed:
           if(trial,
             do: MapSet.put(state.trial_consumed, {trial.run_id, trial.nonce}),
             else: state.trial_consumed
           ),
         monitors: Map.put(state.monitors, monitor, key)
     }}
  end

  defp trial_permitted?(nil, _state), do: true

  defp trial_permitted?(%{key_id: key_id, run_id: id, nonce: nonce, request_digest: hash}, state) do
    with {:ok, %{trial: %{run_id: ^id, nonce: ^nonce}} = entry} <- lookup(key_id),
         true <- hash in entry.grant.payload["request_digests"] do
      MapSet.size(state.trial_consumed) < 4096 and
        not MapSet.member?(state.trial_consumed, {id, nonce})
    else
      _ -> false
    end
  end
end
