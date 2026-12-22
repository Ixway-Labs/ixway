defmodule Ixway.PromptCache.Sessions do
  @moduledoc false

  use GenServer

  @table :ixway_prompt_cache_sessions
  @default_ttl_ms :timer.hours(24)

  @doc "Starts the owner of the local session assignment table."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Reuses the recorded treatment, keeping the first concurrent decision that reached the table."
  @spec resolve(term(), (-> :discipline | :passthrough)) :: :discipline | :passthrough
  def resolve(session_id, decide) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@table, session_id) do
      [{^session_id, arm, _seen}] ->
        :ets.update_element(@table, session_id, {3, now})
        arm

      [] ->
        arm = decide.()
        :ets.insert_new(@table, {session_id, arm, now})

        case :ets.lookup(@table, session_id) do
          [{^session_id, recorded, _seen}] -> recorded
          [] -> arm
        end
    end
  rescue
    ArgumentError -> decide.()
  end

  @doc "Clears local assignments so subsequent requests choose their treatments again."
  @spec reset() :: :ok
  def reset do
    :ets.delete_all_objects(@table)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @impl true
  def init(opts) do
    :ets.new(@table, [
      :named_table,
      :set,
      :public,
      read_concurrency: true,
      write_concurrency: true
    ])

    state = %{
      ttl_ms: Keyword.get(opts, :ttl_ms, @default_ttl_ms),
      sweep_ms: Keyword.get(opts, :sweep_ms, :timer.minutes(5))
    }

    Process.send_after(self(), :sweep, state.sweep_ms)
    {:ok, state}
  end

  @impl true
  def handle_info(:sweep, state) do
    cutoff = System.monotonic_time(:millisecond) - state.ttl_ms
    :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:<, :"$1", cutoff}], [true]}])
    Process.send_after(self(), :sweep, state.sweep_ms)
    {:noreply, state}
  end
end
