defmodule Ixway.SharedRuntime.InferenceSlots do
  @moduledoc false
  use GenServer
  alias Ixway.SharedRuntime.{InferenceService, InferenceWorker}

  @doc "Starts the slot owner for a bounded number of tenants and in-flight requests per tenant."
  @spec start_link(limits :: {pos_integer(), pos_integer(), String.t()}) :: GenServer.on_start()
  def start_link(limits), do: GenServer.start_link(__MODULE__, limits, name: __MODULE__)

  @doc "Holds a monitored tenant slot for the callback or returns a capacity refusal."
  @spec within(tenant :: Ecto.UUID.t(), fun :: (reference() -> value)) ::
          value | {:error, :capacity}
        when value: var
  def within(tenant, fun) do
    case GenServer.call(__MODULE__, {:acquire, tenant}) do
      {:ok, ref} ->
        try do
          fun.(ref)
        after
          GenServer.call(__MODULE__, {:release, ref})
        end

      refusal ->
        refusal
    end
  end

  @doc "Transfers the caller’s slot to a supervised retry of the prepared settlement."
  @spec retain(ref :: reference(), settlement :: InferenceWorker.work()) ::
          :ok | {:error, :custody_unavailable}
  def retain(ref, settlement), do: GenServer.call(__MODULE__, {:retain, ref, settlement})

  @doc "Returns the storage lineage verified when the slot owner started."
  @spec lineage() :: String.t()
  def lineage do
    :ets.lookup_element(__MODULE__, :lineage, 2)
  end

  @impl true
  def init({assignments, slots, lineage}) do
    :ets.new(__MODULE__, [:set, :protected, :named_table, read_concurrency: true])
    :ets.insert(__MODULE__, {:lineage, lineage})
    {:ok, %{assignments: assignments, slots: slots, owners: %{}, tenants: %{}}}
  end

  @impl true
  def handle_call({:acquire, tenant}, {owner, _}, state) do
    held = Map.get(state.tenants, tenant, 0)

    if held < state.slots and (held > 0 or map_size(state.tenants) < state.assignments) do
      ref = Process.monitor(owner)

      {:reply, {:ok, ref},
       %{
         state
         | owners: Map.put(state.owners, ref, {tenant, owner}),
           tenants: Map.put(state.tenants, tenant, held + 1)
       }}
    else
      {:reply, {:error, :capacity}, state}
    end
  end

  # Transfer the original tenant slot before its HTTP owner returns. A failing
  # tenant can retain only its own bounded number of prepared outcomes.
  def handle_call({:retain, ref, settlement}, {owner, _}, state) do
    with {tenant, ^owner} <- Map.get(state.owners, ref),
         {:ok, pid} <-
           Task.Supervisor.start_child(InferenceService.Pending, fn ->
             InferenceWorker.retry(settlement)
           end) do
      replacement = Process.monitor(pid)
      Process.demonitor(ref, [:flush])
      owners = state.owners |> Map.delete(ref) |> Map.put(replacement, {tenant, pid})
      {:reply, :ok, %{state | owners: owners}}
    else
      _ -> {:reply, {:error, :custody_unavailable}, state}
    end
  end

  def handle_call({:release, ref}, _from, state) do
    Process.demonitor(ref, [:flush])
    {:reply, :ok, release(state, ref)}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, state), do: {:noreply, release(state, ref)}

  defp release(state, ref) do
    case Map.pop(state.owners, ref) do
      {nil, _} ->
        state

      {{tenant, _owner}, owners} ->
        tenants = Map.update!(state.tenants, tenant, &(&1 - 1))

        %{
          state
          | owners: owners,
            tenants: if(tenants[tenant] == 0, do: Map.delete(tenants, tenant), else: tenants)
        }
    end
  end
end
