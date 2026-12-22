defmodule Ixway.Gateway.Routing.PlanCache do
  @moduledoc """
  Immutable economic generations with an atomic publication pointer. Ordered ETS
  finds the current interval without copying every future interval into the
  request heap. Publication and cleanup are serialized off-path. Readers copy
  only a small pointer and their selected segment; stale/absent entries decline.
  The preceding generation survives one publication to protect concurrent reads.
  """
  use GenServer

  @table __MODULE__

  @doc "Starts the owner of the ordered economic plan segments."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :ordered_set, :public, read_concurrency: true])
    {:ok, %{}}
  end

  @doc "Publishes the new generation after installing all of its intervals."
  @spec put(String.t(), map()) :: :ok
  def put(intent, plan), do: GenServer.call(__MODULE__, {:put, intent, plan})

  @impl true
  def handle_call({:put, intent, plan}, _from, state) do
    previous =
      case :ets.lookup(@table, intent) do
        [{_, {generation, _, _}}] -> generation
        [] -> nil
      end

    generation = System.unique_integer([:positive, :monotonic])
    segments = Map.get(plan, "segments", [plan])
    :ets.insert(@table, Enum.map(segments, &{{intent, generation, &1["valid_from"]}, &1}))
    :ets.insert(@table, {intent, {generation, plan["valid_from"], plan["valid_until"]}})

    :ets.select_delete(@table, [
      {{{intent, :"$1", :_}, :_}, [{:"/=", :"$1", generation}, {:"/=", :"$1", previous}], [true]}
    ])

    {:reply, :ok, state}
  end

  @doc "Reads the segment valid at the supplied Unix second or returns an error."
  @spec get(String.t(), integer()) :: {:ok, map()} | :error
  def get(intent, now \\ System.system_time(:second)) do
    with [{^intent, {generation, start, stop}}] <- :ets.lookup(@table, intent),
         true <- start <= now and now < stop,
         {^intent, ^generation, _left} = key <- :ets.prev(@table, {intent, generation, now + 1}),
         [{^key, segment}] <- :ets.lookup(@table, key),
         true <- segment["valid_from"] <= now and now < segment["valid_until"] do
      {:ok, segment}
    else
      _ -> :error
    end
  rescue
    ArgumentError -> :error
  end

  @doc "Clears all generations and publication pointers from the local table."
  @spec reset() :: :ok
  def reset do
    :ets.delete_all_objects(@table)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Withdraws the published plan for an intent."
  @spec delete(String.t()) :: :ok
  def delete(intent) do
    :ets.delete(@table, intent)
    :ets.select_delete(@table, [{{{intent, :_, :_}, :_}, [], [true]}])
    :ok
  rescue
    ArgumentError -> :ok
  end
end
