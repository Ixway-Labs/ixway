defmodule Ixway.Execution.Ingest.Progress do
  @moduledoc false

  @key {__MODULE__, :counters}

  @doc "Initializes the node-local progress counters for the ingest lane."
  @spec setup() :: :ok
  def setup do
    unless :persistent_term.get(@key, nil) do
      :persistent_term.put(@key, :counters.new(2, [:write_concurrency]))
    end

    :ok
  end

  @doc "Counts one newly accepted batch."
  @spec accept() :: :ok
  def accept, do: bump(1, 1)

  @doc "Advances the settled count for completed batch work."
  @spec settle(pos_integer()) :: :ok
  def settle(count), do: bump(2, count)

  @doc "Returns the total accepted count used to establish a drain target."
  @spec accepted() :: non_neg_integer()
  def accepted, do: read(1)

  @doc "Returns the total settled count used to check the drain target."
  @spec settled() :: non_neg_integer()
  def settled, do: read(2)

  defp bump(index, count) do
    case :persistent_term.get(@key, nil) do
      nil -> :ok
      counters -> :counters.add(counters, index, count)
    end
  end

  defp read(index) do
    case :persistent_term.get(@key, nil) do
      nil -> 0
      counters -> :counters.get(counters, index)
    end
  end
end
