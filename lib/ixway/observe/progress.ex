defmodule Ixway.Observe.Progress do
  @moduledoc """
  Aggregate accepted/processed counters for backlog and bounded processing waits.

  The original buffer got this for free: one process, one mailbox, so a
  `GenServer.call` that did nothing but reply proved every prior cast had
  already been handled. A Broadway pipeline has no such barrier — messages sit
  in a producer queue, fan out across processors, and regroup in a batcher, so
  there is no single mailbox whose position means anything.

  `accepted` is bumped once per envelope as it enters, `settled` once
  per envelope as it leaves — **including** envelopes that failed, which is the
  part that is easy to get wrong. A failure path that skips the counter turns
  `Observe.sync/0` into a hang, and the hang shows up in a test suite long
  after the change that caused it.

  Later envelopes can finish before earlier ones. These aggregate counts are
  neither a prefix barrier nor persistence evidence. Strong durability checks
  require closed admission, a fixed accepted cohort and independent SQL evidence.
  Atomics keep the counters sequentially consistent without a process hop on
  the request path. Their identity also fences counter replacement.
  """

  @key {__MODULE__, :atomic_counters}

  @accepted 1
  @settled 2
  @emitted 3

  @doc "Allocates the counters. Idempotent — safe across supervisor restarts."
  @spec setup() :: :ok
  def setup do
    unless :persistent_term.get(@key, nil) do
      :persistent_term.put(@key, :atomics.new(3, []))
    end

    :ok
  end

  @doc "One envelope entered the pipeline."
  @spec accept() :: :ok
  def accept, do: bump(@accepted, 1)

  @doc "An emission was attempted, including while the telemetry consumer was absent."
  @spec emit() :: :ok
  def emit, do: bump(@emitted, 1)

  @doc "How many emissions were attempted in this counter generation."
  @spec emitted() :: non_neg_integer()
  def emitted, do: read(@emitted)

  @doc "`count` envelopes left it, successfully or not."
  @spec settle(count :: pos_integer()) :: :ok
  def settle(count), do: bump(@settled, count)

  @doc "How many envelopes have entered."
  @spec accepted() :: non_neg_integer()
  def accepted, do: read(@accepted)

  @doc "How many have left."
  @spec settled() :: non_neg_integer()
  def settled, do: read(@settled)

  @doc """
  How many envelopes are inside the pipeline right now (queued or in flight).

  Two atomic reads, no process hop — cheap enough for the request path, where
  `Ixway.Gateway.Admission` uses it as the observe-backlog shed signal. The
  reads are not a snapshot, so the value can transiently read one high or low;
  a shed valve tolerates that, an exact accounting must not use this.
  """
  @spec pending() :: non_neg_integer()
  def pending, do: max(accepted() - settled(), 0)

  @doc false
  @spec identity() :: reference() | nil
  def identity, do: :persistent_term.get(@key, nil)

  defp bump(index, count) do
    case :persistent_term.get(@key, nil) do
      nil -> :ok
      ref -> :atomics.add(ref, index, count)
    end
  end

  defp read(index) do
    case :persistent_term.get(@key, nil) do
      nil -> 0
      ref -> :atomics.get(ref, index)
    end
  end
end
