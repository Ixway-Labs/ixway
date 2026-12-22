defmodule Ixway.Demo.Observed.Store do
  @moduledoc "Native Lemieux JSONL with an fsync barrier after every transcript append."
  @behaviour Lemieux.Store
  alias Lemieux.Store.JSONL
  @spec new(Path.t()) :: Lemieux.Store.t()
  # Host-owned private transcript root; native tools receive only the actor root.
  # sobelow_skip ["Traversal.FileModule"]
  @doc "Opens the transcript store with a durability barrier on each append."
  def new(root) do
    File.mkdir_p!(root)
    File.chmod!(root, 0o700)
    {__MODULE__, %{dir: root}}
  end

  @impl true
  @spec append(map(), String.t(), [Lemieux.Entry.t()]) :: :ok | {:error, term()}
  def append(state, id, entries) do
    with :ok <- JSONL.append(state, id, entries),
         {:ok, io} <-
           :file.open(String.to_charlist(Path.join(state.dir, id <> ".jsonl")), [
             :read,
             :write,
             :raw,
             :binary
           ]) do
      try do
        :file.sync(io)
      after
        :file.close(io)
      end
    end
  end

  @impl true
  @spec read(map(), String.t()) :: {:ok, [Lemieux.Entry.t()]} | {:error, term()}
  def read(state, id), do: JSONL.read(state, id)
  @impl true
  @spec list_sessions(map()) :: {:ok, [String.t()]} | {:error, term()}
  def list_sessions(state), do: JSONL.list_sessions(state)
  @impl true
  @spec lock(map(), String.t()) :: {:ok, term()} | {:error, term()}
  def lock(state, id), do: JSONL.lock(state, id)
  @impl true
  @spec unlock(map(), String.t(), term()) :: :ok
  def unlock(state, id, lock), do: JSONL.unlock(state, id, lock)
end
