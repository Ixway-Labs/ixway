defmodule Ixway.TestSync do
  @moduledoc """
  Waits for a process transition without sleeping or polling.

  A temporary OTP debug hook wakes the caller after casts/info callbacks or
  a change to GenServer state. Read-only replies do not wake the caller.
  The predicate runs in the caller, so it may query the watched process.
  Hooks have unique references and are removed on success, timeout or error.
  Registered names may include a peer node for distributed tests.
  """

  import ExUnit.Assertions

  @spec await(GenServer.server(), (-> boolean()), pos_integer()) :: :ok
  def await(server, predicate, timeout \\ 1_000) do
    reference = make_ref()
    state = :sys.get_state(server)
    :ok = :sys.install(server, {reference, &__MODULE__.notify/3, {self(), reference, state}})
    deadline = System.monotonic_time(:millisecond) + timeout

    try do
      # Check after installing: an update can happen on either side of the
      # subscription without being lost between the read and the wait.
      wait(server, predicate, reference, deadline)
    after
      :sys.remove(server, reference)
      flush(reference)
    end
  end

  @doc false
  @spec notify({pid(), reference(), term()}, term(), term()) :: {pid(), reference(), term()}
  def notify({owner, reference, previous} = state, event, _name) do
    case event do
      {:noreply, new_state} ->
        send(owner, {reference, :changed})
        {owner, reference, new_state}

      # Ignore read-only replies, including the predicate's own queries.
      # Otherwise two waiters can wake each other forever by reading state.
      {:out, _reply, _from, new_state} when new_state !== previous ->
        send(owner, {reference, :changed})
        {owner, reference, new_state}

      _other ->
        state
    end
  end

  defp wait(server, predicate, reference, deadline) do
    if predicate.() do
      :ok
    else
      remaining = max(deadline - System.monotonic_time(:millisecond), 0)

      if remaining == 0, do: flunk("#{inspect(server)} did not reach the expected state")

      receive do
        {^reference, :changed} -> wait(server, predicate, reference, deadline)
      after
        remaining -> flunk("#{inspect(server)} did not reach the expected state")
      end
    end
  end

  defp flush(reference) do
    receive do
      {^reference, :changed} -> flush(reference)
    after
      0 -> :ok
    end
  end
end
