defmodule Ixway.CloudAgents.SendFence do
  @moduledoc """
  Pauses the synchronous HTTP/1 transport immediately before its socket write.
  Connection setup and the response run outside the authority transaction.
  The transport task is stopped before the fence is released if it cannot
  confirm write completion within the short send window. The caller watches
  the same absolute deadline while authorization and transport run separately.
  """

  @state {__MODULE__, :transport}
  @writer {__MODULE__, :writer}
  @events [[:finch, :send, :start], [:finch, :send, :stop]]
  @total_ms 8_000
  @write_ms 250

  @typep permit :: (integer() -> {:ok, :written} | {:error, :local_transport})

  @doc "Waits for transport readiness and requires a fresh, time-limited authorization before the write."
  @spec run(
          request :: (-> response),
          authorize :: (permit() -> {:ok, :written} | {:error, atom()}),
          deadline :: integer() | nil
        ) :: response | {:error, atom()}
        when response: var
  def run(request, authorize, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + @total_ms
    parent = self()
    id = make_ref()

    task =
      Task.async(fn ->
        Process.put(@state, {parent, id})

        receive do
          ^id ->
            result = execute(request)
            send(parent, {id, :request_done})
            result
        end
      end)

    :ok = :telemetry.attach_many(id, @events, &__MODULE__.telemetry/4, task.pid)

    try do
      send(task.pid, id)
      await_transport(task, id, authorize, deadline)
    after
      Task.shutdown(task, :brutal_kill)
      :telemetry.detach(id)
      drain(id)
    end
  end

  @doc false
  @spec telemetry(event :: [atom()], measurements :: map(), metadata :: map(), pid :: pid()) ::
          :ok | pid() | nil
  def telemetry([:finch, :send, event], _, _, pid) when self() == pid,
    do: transport_event(event)

  def telemetry(_, _, _, _), do: :ok

  @doc false
  @spec transport_event(event :: :start | :stop) :: :ok | pid() | nil
  def transport_event(:start) do
    {owner, id} = Process.get(@state)
    send(owner, {id, :ready})

    # Refusal stops this task while it is still waiting. A stopped task
    # cannot fall through the synchronous callback and initiate the write.
    receive do
      {^id, :permit, writer, deadline} ->
        # Telemetry catches handler exceptions. Stay parked until the owner
        # stops the task so an expired grant cannot fall through to the send.
        if remaining(deadline) == 0, do: Process.sleep(:infinity)
        Process.put(@writer, writer)
    end
  end

  def transport_event(:stop) do
    {_, id} = Process.get(@state)
    send(Process.get(@writer), {id, :written})
    :ok
  end

  defp execute(request) do
    request.()
  rescue
    _ -> {:error, :local_transport}
  catch
    _, _ -> {:error, :local_transport}
  end

  defp await_transport(task, id, authorize, deadline) do
    receive do
      {^id, :ready} ->
        await_authority(task, id, authorize, deadline)

      {^id, :request_done} ->
        {:error, :local_transport}
    after
      remaining(deadline) -> {:error, :local_transport}
    end
  end

  defp await_authority(transport, id, authorize, deadline) do
    owner = self()
    gate = :atomics.new(1, [])
    permit = &send_under_fence(transport.pid, owner, id, gate, &1, deadline)

    authority =
      Task.async(fn ->
        result = execute(fn -> authorize.(permit) end)
        send(owner, {id, {:authority_result, result}})
      end)

    try do
      case authority_result(id, deadline) do
        {:ok, :written} ->
          await_response(transport, deadline)

        {:error, reason} ->
          close_gate(gate, reason)
      end
    after
      # Stop the transport before cancelling a possibly active transaction.
      Task.shutdown(transport, :brutal_kill)
      Task.shutdown(authority, :brutal_kill)
    end
  end

  defp close_gate(gate, reason) do
    # Close before stopping either task. Once granted, a failed checkout or
    # timeout can leave the provider outcome unknown.
    case :atomics.compare_exchange(gate, 1, 0, 2) do
      :ok -> {:error, reason}
      1 -> {:error, :unknown}
    end
  end

  defp authority_result(id, deadline) do
    receive do
      {^id, :stop_transport} ->
        {:error, :unknown}

      {^id, {:authority_result, {:ok, :written}}} ->
        {:ok, :written}

      {^id, {:authority_result, {:error, reason}}} ->
        {:error, reason}

      {^id, {:authority_result, _}} ->
        {:error, :local_transport}
    after
      remaining(deadline) -> {:error, :local_transport}
    end
  end

  defp send_under_fence(transport, owner, id, gate, proof_started, deadline) do
    # A delayed authority task cannot grant a fresh write window from stale proof.
    write_deadline = min(proof_started + @write_ms, deadline)

    case remaining(write_deadline) > 0 and :atomics.compare_exchange(gate, 1, 0, 1) == :ok do
      false ->
        {:error, :local_transport}

      true ->
        send(transport, {id, :permit, self(), write_deadline})

        receive do
          {^id, :written} ->
            {:ok, :written}
        after
          remaining(write_deadline) ->
            send(owner, {id, :stop_transport})
            # Keep the transaction open until the caller stops the socket.
            Process.sleep(:infinity)
        end
    end
  end

  defp await_response(task, deadline) do
    case Task.yield(task, remaining(deadline)) do
      {:ok, {:error, :local_transport}} -> {:error, :unknown}
      {:ok, response} -> response
      _ -> {:error, :unknown}
    end
  end

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp drain(id) do
    receive do
      {^id, _} -> drain(id)
    after
      0 -> :ok
    end
  end
end
