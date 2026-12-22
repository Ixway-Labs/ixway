defmodule Ixway.Demo.Observed.Journal do
  @moduledoc """
  Single-writer, fsynced event journal outside all actor workspaces.

  Each event carries the previous line's digest. Corrupt or torn journals refuse
  startup; the original bytes remain available for operator reconciliation.
  Transactions serialize reservations and lifecycle changes before side effects.
  """
  use GenServer
  alias Lemieux.Store.JSONL

  @doc "Acquires the run journal's writer lock and restores the last durable state."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Returns the private directory holding this run's journal."
  @spec root(GenServer.server()) :: Path.t()
  def root(server), do: GenServer.call(server, :root)

  @doc "Returns the current serialized state of the run."
  @spec snapshot(GenServer.server()) :: map()
  def snapshot(server), do: GenServer.call(server, :snapshot)

  @doc "Applies one state transition and persists it before acknowledging success."
  @spec transaction(GenServer.server(), (map() -> {:ok, term(), map()} | {:error, term()})) ::
          term()
  def transaction(server, fun), do: GenServer.call(server, {:transaction, fun}, 30_000)

  @doc "Appends a timestamped event using the journal's single writer."
  @spec record(GenServer.server(), String.t(), map()) :: :ok
  def record(server, kind, data) do
    transaction(server, fn state ->
      event = %{"kind" => kind, "at" => DateTime.to_iso8601(DateTime.utc_now()), "data" => data}
      {:ok, :ok, Map.update(state, "events", [event], &(&1 ++ [event]))}
    end)
  end

  @impl true
  # Operator-selected private journal root; no request/model parameter reaches it.
  # sobelow_skip ["Traversal.FileModule"]
  def init(opts) do
    dir = opts |> Keyword.fetch!(:root) |> Path.expand()
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    {JSONL, store} = JSONL.new(dir)

    with {:ok, lock} <- JSONL.lock(store, "journal"),
         {:ok, data, hash} <- read(Path.join(dir, "journal.jsonl")) do
      {:ok, %{dir: dir, store: store, lock: lock, data: data, hash: hash}}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call(:root, _from, state), do: {:reply, state.dir, state}

  def handle_call(:snapshot, _from, state), do: {:reply, state.data, state}

  # The filename is fixed under the private root established by init/1.
  # sobelow_skip ["Traversal.FileModule"]
  def handle_call({:transaction, fun}, _from, state) do
    case fun.(state.data) do
      {:ok, reply, data} ->
        payload = Jason.encode!(%{previous: state.hash, state: data})
        hash = :crypto.hash(:sha256, payload) |> Base.encode16(case: :lower)
        path = Path.join(state.dir, "journal.jsonl")
        {:ok, io} = :file.open(String.to_charlist(path), [:append, :binary, :raw])

        try do
          File.chmod!(path, 0o600)
          :ok = :file.write(io, payload <> "\n")
          :ok = :file.sync(io)
        after
          :file.close(io)
        end

        {:reply, reply, %{state | data: data, hash: hash}}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  @impl true
  def terminate(_reason, state), do: JSONL.unlock(state.store, "journal", state.lock)

  # Called only for init/1's fixed journal filename, never an actor file path.
  # sobelow_skip ["Traversal.FileModule"]
  defp read(path) do
    case File.read(path) do
      {:error, :enoent} -> {:ok, %{}, nil}
      {:ok, bytes} -> replay(bytes)
      error -> error
    end
  end

  defp replay(bytes) do
    if String.ends_with?(bytes, "\n") do
      bytes
      |> String.split("\n", trim: true)
      |> Enum.reduce_while({:ok, %{}, nil}, &replay_line/2)
    else
      {:error, :torn_journal_requires_reconciliation}
    end
  end

  defp replay_line(line, {:ok, _, previous}) do
    case Jason.decode(line) do
      {:ok, %{"previous" => ^previous, "state" => data}} ->
        {:cont, {:ok, data, :crypto.hash(:sha256, line) |> Base.encode16(case: :lower)}}

      _ ->
        {:halt, {:error, :corrupt_journal}}
    end
  end
end
