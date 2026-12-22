defmodule Ixway.SystemOne.Admission do
  @moduledoc "Bounded, monitored per-node concurrency for public typed inference. No queue or retry."
  use GenServer
  @doc "Starts the node's concurrency monitor for typed inference profiles."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Reserves a monitored profile slot when capacity is available."
  @spec acquire(profile :: String.t(), limit :: pos_integer()) ::
          {:ok, reference()} | {:error, atom()}
  def acquire(profile, limit), do: GenServer.call(__MODULE__, {:acquire, profile, limit})

  @doc "Returns a reserved slot when the caller finishes its attempt."
  @spec release(reference()) :: :ok
  def release(ref), do: GenServer.call(__MODULE__, {:release, ref})
  @impl true
  def init(_), do: {:ok, %{}}
  @impl true
  def handle_call({:acquire, profile, limit}, {pid, _}, state) do
    if Enum.count(state, fn {_, name} -> name == profile end) < limit and map_size(state) < 1024 do
      ref = Process.monitor(pid)
      {:reply, {:ok, ref}, Map.put(state, ref, profile)}
    else
      {:reply, {:error, :capacity}, state}
    end
  end

  def handle_call({:release, ref}, _, state) do
    Process.demonitor(ref, [:flush])
    {:reply, :ok, Map.delete(state, ref)}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, state), do: {:noreply, Map.delete(state, ref)}
end
