defmodule Ixway.Observe.DeriveInputReader do
  @moduledoc """
  Answers logical input reads from active Derive attempts.

  Each partition collects active readers for at most one timer interval before
  querying. The pending entries carry IDs and reply handles. The Oban workers
  still own retries, predecessor claims and all writes.
  """

  use GenServer

  alias Ixway.Metrics
  alias Ixway.Observe.Blocks.Sequence

  @wait_ms 1
  @read_timeout_ms 15_000

  @doc false
  @spec child_spec(term()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, type: :supervisor}
  end

  @doc false
  @spec start_link(term()) :: Supervisor.on_start() | :ignore
  def start_link(_opts) do
    case Application.get_env(:ixway, __MODULE__, 1) do
      1 ->
        :ignore

      size ->
        PartitionSupervisor.start_link(
          name: __MODULE__,
          partitions: 2,
          child_spec: %{id: __MODULE__, start: {GenServer, :start_link, [__MODULE__, size]}}
        )
    end
  end

  @doc "Reads logical input blocks for a request, sharing reads across active derivations."
  @spec input_blocks(Ecto.UUID.t()) :: [map()]
  def input_blocks(request_id) do
    if Process.whereis(__MODULE__) do
      GenServer.call(
        {:via, PartitionSupervisor, {__MODULE__, request_id}},
        {:read, request_id},
        @read_timeout_ms
      )
    else
      Sequence.input_blocks(request_id)
    end
  end

  @impl GenServer
  def init(size), do: {:ok, {size, [], nil}}

  @impl GenServer
  def handle_call({:read, request_id}, from, {size, pending, timer}) do
    pending = [{request_id, from} | pending]

    if length(pending) == size do
      Process.cancel_timer(timer)
      reply(pending)
      {:noreply, {size, [], nil}}
    else
      timer = timer || :erlang.start_timer(@wait_ms, self(), :read)
      {:noreply, {size, pending, timer}}
    end
  end

  @impl GenServer
  def handle_info({:timeout, timer, :read}, {size, pending, timer}) do
    reply(pending)
    {:noreply, {size, [], nil}}
  end

  def handle_info({:timeout, _obsolete, :read}, state), do: {:noreply, state}

  defp reply([{id, from}]) do
    GenServer.reply(from, Sequence.input_blocks(id))
    count(1)
  end

  defp reply(pending) do
    blocks = pending |> Enum.map(&elem(&1, 0)) |> Sequence.input_blocks_many()
    Enum.each(pending, fn {id, from} -> GenServer.reply(from, Map.get(blocks, id, [])) end)
    count(length(pending))
  end

  defp count(readers) do
    Metrics.inc("ixway_derive_input_batch_total", [unit: "read"], readers)
    Metrics.inc("ixway_derive_input_batch_total", unit: "query")
  end
end
