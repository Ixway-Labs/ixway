defmodule Ixway.Egress.Pump do
  @moduledoc """
  Runs an upstream read in a linked process and hands its items to the
  calling process one at a time, so the caller can wait on the upstream with
  a timeout (ADR-0175).

  Both egress paths read the upstream by blocking: `Finch.stream_while/5`
  receives inside the calling process, and a ReqLLM event stream blocks in a
  `GenServer.call`. While blocked, the process that owns the client
  connection cannot write to it — and Bandit refuses a write from any other
  process (`validate_calling_process!/1`). So the read moves here and the
  owner keeps the socket: it `receive`s the next item with a deadline, and a
  deadline that passes is its chance to write a keepalive.

  Flow control is one item in flight. The producer does not read the next
  frame until the owner acknowledges the last, which keeps the relay's
  end-to-end backpressure: a slow client still slows the upstream
  read rather than filling a mailbox.

  The owner can also be asked to stop. `cut/2` sends the owning process a
  message that `next/2` returns as `{:cut, reason}` — a stopping node's drain
  uses it to end the requests still running at its deadline in-band rather
  than letting the endpoint kill them (ADR-0196). The message waits in the
  mailbox until the owner next reads its pump, so a request between attempts
  is cut at its next one.

  The producer's own failures come back as its result, not as an exit: it
  runs the caller's function inside `try`, so an exception that the inline
  read would have raised in the owner is re-raised there by `await_done/1`'s
  caller, unchanged. `stop/1` unlinks before it kills, so abandoning a read
  (the client left during silence) does not take the owner with it; a killed
  producer's pool checkout is released by the pool's own monitor, which
  closes the upstream connection and stops the generation.
  """

  defstruct [:pid, :ref]

  @type t :: %__MODULE__{pid: pid(), ref: reference()}
  @type emit :: (term() -> :cont | :halt)
  @type next :: {:item, term()} | {:done, term()} | {:cut, term()} | :timeout

  @cut :ixway_pump_cut
  @scope {__MODULE__, :request_scope}
  @watchers {__MODULE__, :request_watchers}

  @doc """
  Starts `producer`, which receives an `emit` function. `emit.(item)` blocks
  until the owner acknowledges the item and returns `:cont` or `:halt`. The
  producer's return value is delivered as `{:done, value}`.
  """
  @spec start((emit() -> term())) :: t()
  def start(producer) when is_function(producer, 1) do
    owner = self()
    ref = make_ref()
    callers = [owner | Process.get(:"$callers", [])]
    metadata = Logger.metadata()

    pid =
      spawn_link(fn ->
        # The sandbox and Logger read these; the producer acts for the owner.
        Process.put(:"$callers", callers)
        Logger.metadata(metadata)

        emit = fn item ->
          send(owner, {ref, :item, item})

          receive do
            {^ref, :ack, decision} -> decision
          end
        end

        send(owner, {ref, :done, run(producer, emit)})
      end)

    %__MODULE__{pid: pid, ref: ref}
  end

  defp run(producer, emit) do
    {:ok, producer.(emit)}
  catch
    kind, reason -> {:raised, kind, reason, __STACKTRACE__}
  end

  @doc """
  The next item, the producer's result, a cut the owner was sent, or
  `:timeout` after `timeout_ms`.
  """
  @spec next(t(), timeout_ms :: non_neg_integer() | :infinity) :: next()
  def next(%__MODULE__{ref: ref} = pump, timeout_ms) do
    case Process.get(@scope) do
      nil ->
        receive do
          {^ref, :item, item} -> {:item, item}
          {^ref, :done, result} -> {:done, unwrap(result)}
          {@cut, reason} -> {:cut, reason}
          {@cut, _old_scope, _reason} -> next(pump, timeout_ms)
        after
          timeout_ms -> :timeout
        end

      scope ->
        scoped_next(ref, scope, timeout_ms)
    end
  end

  defp scoped_next(ref, scope, timeout_ms) do
    deadline =
      if timeout_ms == :infinity,
        do: :infinity,
        else: System.monotonic_time(:millisecond) + timeout_ms

    receive_next(ref, scope, deadline, Process.get(@watchers, {nil, nil}))
  end

  defp receive_next(ref, scope, deadline, {authority, registry} = watchers) do
    remaining =
      if deadline == :infinity,
        do: :infinity,
        else: max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {^ref, :item, item} ->
        {:item, item}

      {^ref, :done, result} ->
        {:done, unwrap(result)}

      {@cut, reason} ->
        {:cut, reason}

      {@cut, ^scope, reason} when not is_nil(scope) ->
        {:cut, reason}

      {@cut, _old_scope, _reason} ->
        receive_next(ref, scope, deadline, watchers)

      {:DOWN, watch, :process, _, _} when watch == authority or watch == registry ->
        {:cut, :authority_unavailable}
    after
      remaining -> :timeout
    end
  end

  @doc """
  Asks the process that owns a pump to stop reading it: its next `next/2`
  returns `{:cut, reason}`.
  """
  @spec cut(owner :: pid(), reason :: term()) :: :ok
  def cut(owner, reason) when is_pid(owner) do
    send(owner, {@cut, reason})
    :ok
  end

  @doc "A scoped cut cannot terminate the next request on a reused connection process."
  @spec cut(owner :: pid(), scope :: reference(), reason :: term()) :: :ok
  def cut(owner, scope, reason) when is_pid(owner) and is_reference(scope) do
    send(owner, {@cut, scope, reason})
    :ok
  end

  @doc "Scopes cancellation and monitor messages to this request and restores the enclosing scope on exit."
  @spec with_scope(
          scope :: reference(),
          fun :: (-> result),
          watchers :: {reference() | nil, reference() | nil}
        ) :: result
        when result: term()
  def with_scope(scope, fun, watchers \\ {nil, nil}) do
    previous = Process.put(@scope, scope)
    previous_watchers = Process.put(@watchers, watchers)

    try do
      fun.()
    after
      Process.put(@scope, previous)
      Process.put(@watchers, previous_watchers)
      flush_scope(scope)
    end
  end

  defp flush_scope(scope) do
    receive do
      {@cut, ^scope, _} -> flush_scope(scope)
    after
      0 -> :ok
    end
  end

  @doc """
  Runs one blocking call in a pump and waits for it, unless the owner is cut
  first: `{:ok, value}` or `{:cut, reason}`. A cut abandons the call, killing
  the process that made it.
  """
  @spec run((-> value)) :: {:ok, value} | {:cut, term()} when value: term()
  def run(fun) when is_function(fun, 0) do
    pump = start(fn emit -> emit.({:value, fun.()}) end)

    case next(pump, :infinity) do
      {:item, {:value, value}} ->
        ack(pump, :cont)
        await_done(pump)
        {:ok, value}

      {:cut, reason} ->
        stop(pump)
        {:cut, reason}
    end
  end

  @doc "Answers the item `next/2` returned: keep reading, or stop."
  @spec ack(t(), :cont | :halt) :: :ok
  def ack(%__MODULE__{pid: pid, ref: ref}, decision) when decision in [:cont, :halt] do
    send(pid, {ref, :ack, decision})
    :ok
  end

  @doc """
  Waits for the producer's result after a `:halt`, discarding any item still
  in flight (each is answered `:halt`).
  """
  @spec await_done(t()) :: term()
  def await_done(%__MODULE__{} = pump) do
    case next(pump, :infinity) do
      {:item, _item} ->
        ack(pump, :halt)
        await_done(pump)

      # Already stopping; a cut has nothing left to end.
      {:cut, _reason} ->
        await_done(pump)

      {:done, result} ->
        result
    end
  end

  @doc """
  Abandons the read: the producer is killed without taking the owner with
  it, and nothing it already sent stays in the owner's mailbox.
  """
  @spec stop(t()) :: :ok
  def stop(%__MODULE__{pid: pid, ref: ref}) do
    Process.unlink(pid)
    Process.exit(pid, :kill)
    flush(ref)
  end

  defp flush(ref) do
    receive do
      {^ref, _kind, _payload} -> flush(ref)
    after
      0 -> :ok
    end
  end

  defp unwrap({:ok, value}), do: value

  defp unwrap({:raised, kind, reason, stacktrace}),
    do: :erlang.raise(kind, reason, stacktrace)
end
