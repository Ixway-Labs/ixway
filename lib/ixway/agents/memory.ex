defmodule Ixway.Agents.Memory do
  @moduledoc """
  Invocation-scoped Lemieux transcript storage. Entries stay in memory and
  disappear with their owner; existing feature records remain the durable audit.
  """
  @behaviour Lemieux.Store

  @impl true
  def append(table, id, entries) do
    previous =
      case :ets.lookup(table, id) do
        [{^id, stored}] -> stored
        [] -> []
      end

    :ets.insert(table, {id, previous ++ entries})
    :ok
  end

  @impl true
  def read(table, id) do
    case :ets.lookup(table, id) do
      [{^id, entries}] -> {:ok, entries}
      [] -> {:error, :not_found}
    end
  end

  @impl true
  def list_sessions(table), do: {:ok, :ets.select(table, [{{:"$1", :_}, [], [:"$1"]}])}
end
