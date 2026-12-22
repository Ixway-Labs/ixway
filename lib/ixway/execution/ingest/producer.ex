defmodule Ixway.Execution.Ingest.Producer do
  @moduledoc "A bounded, per-project-admitted GenStage producer for untrusted telemetry."

  use GenStage

  alias Ixway.Execution.Ingest.Progress
  alias Ixway.Operator.Settings
  alias Ixway.RateLimiter

  @name_key {__MODULE__, :registered_name}

  @doc "Checks available queue capacity before admitting a project’s span batch."
  @spec enqueue(map(), [map()], non_neg_integer()) :: :ok | {:error, atom()}
  def enqueue(project, spans, bytes) do
    case whereis() do
      nil -> {:error, :unavailable}
      pid -> enqueue_and_await(pid, project, spans, bytes)
    end
  end

  @doc "Returns the current queued workload for the telemetry producer."
  @spec queued() :: non_neg_integer()
  def queued do
    case whereis() do
      nil -> 0
      pid -> GenStage.call(pid, :queued)
    end
  end

  @impl true
  def init(_opts) do
    publish_name()
    Progress.setup()

    {:producer,
     %{
       queue: :queue.new(),
       size: 0,
       bytes: 0,
       demand: 0,
       rate_table: :ets.new(__MODULE__, [:set, :private]),
       rate_second: System.monotonic_time(:second)
     }}
  end

  @impl true
  def handle_call({:enqueue, project, spans, bytes, reply_to}, _from, state) do
    count = length(spans)
    state = roll_rate_window(state)

    cond do
      bytes > project.max_batch_bytes ->
        telemetry(:batch_too_large)
        {:reply, {:error, :batch_too_large}, [], state}

      count > project.max_spans_per_batch ->
        telemetry(:too_many_spans)
        {:reply, {:error, :too_many_spans}, [], state}

      state.size >= max_batches() or state.bytes + bytes > max_bytes() ->
        telemetry(:queue_full)
        {:reply, {:error, :queue_full}, [], state}

      not reserve_rate(project, count, state) ->
        telemetry(:rate_limited)
        {:reply, {:error, :rate_limited}, [], state}

      true ->
        Progress.accept()
        telemetry(:accepted)
        event = %{project: project, spans: spans, bytes: bytes, reply_to: reply_to}

        state = %{
          state
          | queue: :queue.in(event, state.queue),
            size: state.size + 1,
            bytes: state.bytes + bytes
        }

        {events, state} = take(state)
        {:reply, :ok, events, state}
    end
  end

  def handle_call(:queued, _from, state), do: {:reply, state.size, [], state}

  @impl true
  def handle_demand(demand, state) do
    {events, state} = take(%{state | demand: state.demand + demand})
    {:noreply, events, state}
  end

  @doc false
  @spec transform(term(), keyword()) :: Broadway.Message.t()
  def transform(event, _opts) do
    %Broadway.Message{data: event, acknowledger: Broadway.NoopAcknowledger.init()}
  end

  defp take(state) do
    count = min(state.demand, state.size)
    {events, bytes, queue} = take(state.queue, count, [], 0)

    {Enum.reverse(events),
     %{
       state
       | queue: queue,
         size: state.size - count,
         bytes: state.bytes - bytes,
         demand: state.demand - count
     }}
  end

  defp take(queue, 0, events, bytes), do: {events, bytes, queue}

  defp take(queue, count, events, bytes) do
    {{:value, event}, queue} = :queue.out(queue)
    take(queue, count - 1, [event | events], bytes + event.bytes)
  end

  defp reserve_rate(project, count, state) do
    RateLimiter.reserve_in(
      state.rate_table,
      project.id,
      state.rate_second,
      (state.rate_second + 1) * 1_000,
      project.spans_per_second,
      count
    )
  end

  defp roll_rate_window(state) do
    second = System.monotonic_time(:second)

    if second == state.rate_second do
      state
    else
      :ets.delete_all_objects(state.rate_table)
      %{state | rate_second: second}
    end
  end

  defp enqueue_and_await(pid, project, spans, bytes) do
    reference = make_ref()

    try do
      case GenStage.call(
             pid,
             {:enqueue, project, spans, bytes, {self(), reference}},
             admission_timeout()
           ) do
        :ok -> await_persistence(reference)
        {:error, _reason} = error -> error
      end
    catch
      :exit, _unavailable -> {:error, :unavailable}
    end
  end

  defp await_persistence(reference) do
    receive do
      {:ixway_execution_ingest, ^reference, result} -> result
    after
      persist_timeout() -> {:error, :persistence_timeout}
    end
  end

  defp publish_name do
    case Process.info(self(), :registered_name) do
      {:registered_name, name} when is_atom(name) -> :persistent_term.put(@name_key, name)
      _unregistered -> :ok
    end
  end

  defp whereis do
    case :persistent_term.get(@name_key, nil) do
      nil -> nil
      name -> Process.whereis(name)
    end
  end

  defp max_batches, do: Settings.value!("execution.max_queue_batches")
  defp max_bytes, do: Settings.value!("execution.max_queue_bytes")
  defp admission_timeout, do: Settings.value!("execution.admission_timeout_ms")
  defp persist_timeout, do: Settings.value!("execution.persist_timeout_ms")

  defp telemetry(outcome),
    do: :telemetry.execute([:ixway, :execution, :ingest], %{count: 1}, %{outcome: outcome})
end
