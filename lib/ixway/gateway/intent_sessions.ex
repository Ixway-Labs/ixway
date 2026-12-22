defmodule Ixway.Gateway.IntentSessions do
  @moduledoc """
  Pins the first concrete target selected for an asserted session and intent.

  Pins are per node, bounded by idle TTL, and never silently rewritten when a
  cooldown or hard filter makes the target temporarily unavailable. The
  routing decision records that exceptional fallback and the original pin
  remains available when the target recovers.

  A pin may be scoped (`resolve/4`, `lookup/3`): a strategy that partitions a
  session by task names the scope, and the key gains it as a third element.
  A nil scope is the ordinary `{session, intent}` key, byte for byte, so an
  unscoped caller and an unlabelled request share one pin.
  """

  use GenServer

  @table :ixway_gateway_intent_sessions
  @default_ttl_ms :timer.hours(24)
  @default_sweep_ms :timer.minutes(5)

  @type target :: %{backend: String.t(), model: String.t()}

  @doc "Starts the local owner of session pins and their idle expiry timer."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Reuses or establishes a session pin for an intent without an additional scope."
  @spec resolve(String.t(), String.t(), (-> target())) :: {:new | :pinned, target()}
  def resolve(session_id, intent, decide), do: resolve(session_id, intent, nil, decide)

  @doc "Consults the decision callback on a miss and honors the first concurrent pin for this scope."
  @spec resolve(String.t(), String.t(), String.t() | nil, (-> target())) ::
          {:new | :pinned, target()}
  def resolve(session_id, intent, scope, decide)
      when is_binary(session_id) and is_binary(intent) and is_function(decide, 0) do
    now = System.monotonic_time(:millisecond)
    key = key(session_id, intent, scope)

    case :ets.lookup(@table, key) do
      [{^key, target, _seen}] ->
        :ets.update_element(@table, key, {3, now})
        {:pinned, target}

      [] ->
        target = decide.()

        if :ets.insert_new(@table, {key, target, now}) do
          {:new, target}
        else
          [{^key, winner, _seen}] = :ets.lookup(@table, key)
          {:pinned, winner}
        end
    end
  rescue
    ArgumentError -> {:new, decide.()}
  end

  @doc "Reads a session's unscoped intent pin without refreshing its idle timer."
  @spec lookup(String.t(), String.t()) :: {:ok, target()} | :none
  def lookup(session_id, intent), do: lookup(session_id, intent, nil)

  @doc "Reads a pin within the supplied scope without creating or touching it."
  @spec lookup(String.t(), String.t(), String.t() | nil) :: {:ok, target()} | :none
  def lookup(session_id, intent, scope) do
    key = key(session_id, intent, scope)

    case :ets.lookup(@table, key) do
      [{^key, target, _seen}] -> {:ok, target}
      [] -> :none
    end
  rescue
    ArgumentError -> :none
  end

  defp key(session_id, intent, nil), do: {session_id, intent}
  defp key(session_id, intent, scope) when is_binary(scope), do: {session_id, intent, scope}

  @doc "Discards all session pins on this node."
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
      sweep_ms: Keyword.get(opts, :sweep_ms, @default_sweep_ms)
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
