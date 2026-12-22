defmodule Ixway.Drain do
  @moduledoc """
  The phase a stopping node spends finishing what it already started
  (ADR-0176).

  This process does nothing while the node runs. Its work is all in
  `terminate/2`, and its place in the supervision tree is what makes that work
  useful: `Ixway.Application` starts it immediately **after**
  `IxwayWeb.Endpoint`, children stop in reverse start order, so on SIGTERM it
  is stopped — and blocks — while the endpoint is still listening and every
  request process is still alive. In that window it:

    1. **Marks the node draining.** `draining?/0` turns true and stays true, so
       `GET /readyz` answers 503 `draining` and a load balancer stops sending
       new work. Liveness (`/healthz`) is untouched: failing it would have the
       orchestrator restart a node that is finishing on purpose. Nothing is
       refused — a request that still arrives while the ingress catches up is
       served, because refusing it is worse than serving it.
    2. **Stops starting background work here.** The node's own Oban queues are
       paused (`local_only`), so a labeling or batch job cannot keep opening
       loopback gateway requests and hold the drain open to its deadline, and
       Oban's own shutdown finds little left running. A replacement node, or
       this one after a restart, takes the queued jobs.
    3. **Waits for in-flight gateway requests** to reach zero, or for the
       deadline (`config :ixway, :drain_timeout_ms`, `IXWAY_DRAIN_TIMEOUT_MS`).
       The count is `Ixway.Gateway.Admission.in_flight/0`, not
       `Ixway.Gateway.InFlight`'s leases: a lease covers one attempt against
       one backend, from dispatch to the end of the relay, and so misses the
       body read, routing, the bounded `Dispatch` queue wait, the gap between
       a failed attempt and the next, and — the one that matters most here —
       the settlement emitted *after* the lease is checked in. An Admission
       slot is held from before the body is read until after the envelope is
       emitted, on both egress paths and for the whole of a streamed relay.
    4. **Flushes the observation plane** with `Ixway.Observe.sync/1`, while the
       pipeline, the writer and the repo are all still running, so every
       accepted work is processed before anything below the endpoint begins
       to stop. Failures also count as processed; this is not durable storage
       proof (use the separately result-bearing pre-stop lifecycle). The flush gets what is left of the deadline,
       and never less than a small floor capped by the deadline itself.

  A deadline of `0` disables steps 2–4: the node is still marked draining, and
  stops at once.

  ## The deadline: ended in-band, then settled

  The deadline is the operator's statement of how long a stream may outlive a
  deploy, and a request still running near it is ended rather than killed
  (ADR-0196). A short grace before the deadline (`min(3s, deadline / 5)`) the
  drain asks every process holding an Admission slot to stop
  (`Ixway.Egress.Pump.cut/2`). Each ends its turn the way the client can read:

    * a response already streaming gets the dialect's in-band
      `overloaded_error` at the next event boundary, which clients retry;
    * one with nothing sent yet is refused with a retryable 503/529 (in-band
      if a keepalive committed it), and does not fail over;

  and each then settles as `gateway_error`, interrupted, so the ledger has its
  row. The drain then waits out the rest of the deadline for them.

  What can still be killed without a row is a request that does not reach a
  pumped read inside that grace — one waiting in a dispatch queue, say — and
  the deadline log line names those requests' ids (the dispatched ones). The
  endpoint itself gives them no further grace on purpose: Thousand
  Island stops its acceptors one at a time, each waiting its full
  `shutdown_timeout` for its own busy connections, so a per-connection grace
  there costs that timeout once *per acceptor holding a request* (measured:
  three streams kept a stopping release alive for 37 s past a 15 s timeout).
  """

  use GenServer

  require Logger

  alias Ixway.Egress.Pump
  alias Ixway.Gateway.{Admission, InFlight}
  alias Ixway.Observe.Progress

  @default_timeout_ms 25_000
  @default_poll_ms 100
  # What the flush is guaranteed when the wait spent the whole deadline.
  @flush_floor_ms 2_000
  # The supervisor's kill is a backstop, never the mechanism: it fires only if
  # the flush overruns the budget this process already enforces on itself.
  @shutdown_slack_ms 1_000
  # A deadline log line names at most this many cut requests.
  @named_requests 20
  # How long before the deadline in-flight requests are asked to end in-band.
  @cut_grace_ms 3_000

  @flag_key {__MODULE__, :flag}

  @typedoc """
  Options. Every one but `:timeout_ms` exists so a test can stand in for the
  node it drains.

    * `:timeout_ms` — the drain deadline; defaults to
      `config :ixway, :drain_timeout_ms` (25s).
    * `:in_flight` — the count waited on; defaults to
      `Ixway.Gateway.Admission.in_flight/0`.
    * `:flush` — called with a budget in milliseconds once the wait ends;
      defaults to `Ixway.Observe.sync/1`.
    * `:on_drain` — zero-arity functions run when the drain starts; defaults
      to pausing this node's Oban queues.
    * `:cut` — called with a reason near the deadline; asks every in-flight
      request to end in-band and returns how many it asked. Defaults to
      cutting each process holding an Admission slot.
    * `:poll_ms` — how often the count is read.
    * `:name` — the registered name; `nil` registers none.
  """
  @type option ::
          {:timeout_ms, non_neg_integer()}
          | {:in_flight, (-> non_neg_integer())}
          | {:flush, (non_neg_integer() -> :ok | :timeout)}
          | {:on_drain, [(-> term())]}
          | {:cut, (term() -> non_neg_integer())}
          | {:poll_ms, pos_integer()}
          | {:name, GenServer.name() | nil}

  @doc """
  The child spec, with a `shutdown` that outlasts the drain deadline plus the
  flush, so the supervisor waits for the drain rather than killing it.
  """
  @spec child_spec(opts :: [option()]) :: Supervisor.child_spec()
  def child_spec(opts) do
    opts = Keyword.put_new_lazy(opts, :timeout_ms, &configured_timeout_ms/0)

    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      shutdown: shutdown_ms(Keyword.fetch!(opts, :timeout_ms))
    }
  end

  @doc false
  @spec start_link(opts :: [option()]) :: GenServer.on_start()
  def start_link(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc """
  Whether this node has begun stopping.

  One `:persistent_term` read and one atomic read — cheap enough for a probe
  that runs every few seconds, and it never touches Postgres. Once true it
  stays true for the life of the node.
  """
  @spec draining?() :: boolean()
  def draining? do
    case :persistent_term.get(@flag_key, nil) do
      nil -> false
      flag -> :atomics.get(flag, 1) > 0
    end
  end

  @doc "Closes new gateway admission for an explicit pre-stop command; never resumes this boot."
  @spec close_admission() :: :ok
  def close_admission, do: :atomics.put(flag(), 1, 2)

  @doc "Whether an explicit pre-stop command closed admission, independently of shutdown readiness."
  @spec admission_closed?() :: boolean()
  def admission_closed? do
    case :persistent_term.get(@flag_key, nil) do
      nil -> false
      flag -> :atomics.get(flag, 1) == 2
    end
  end

  @doc false
  # Tests only: a drained test instance would otherwise leave `/readyz`
  # answering 503 for the rest of the suite.
  @spec reset() :: :ok
  def reset, do: :atomics.put(flag(), 1, 0)

  @doc false
  @spec shutdown_ms(timeout_ms :: non_neg_integer()) :: pos_integer()
  def shutdown_ms(timeout_ms), do: timeout_ms + flush_floor(timeout_ms) + @shutdown_slack_ms

  defp configured_timeout_ms,
    do: Application.get_env(:ixway, :drain_timeout_ms, @default_timeout_ms)

  # The flag is an atomics array published once, so flipping it at shutdown —
  # and back, in a test — never replaces a persistent term and never triggers
  # the node-wide scan that replacing one costs.
  defp flag do
    case :persistent_term.get(@flag_key, nil) do
      nil ->
        flag = :atomics.new(1, signed: false)
        :persistent_term.put(@flag_key, flag)
        flag

      flag ->
        flag
    end
  end

  @impl true
  def init(opts) do
    # Without trapping exits the supervisor's shutdown signal would kill this
    # process outright and `terminate/2` — the whole point — would never run.
    Process.flag(:trap_exit, true)
    _ = flag()

    {:ok,
     %{
       timeout_ms: Keyword.get_lazy(opts, :timeout_ms, &configured_timeout_ms/0),
       in_flight: Keyword.get(opts, :in_flight, &Admission.in_flight/0),
       flush: Keyword.get(opts, :flush, &flush_observations/1),
       on_drain: Keyword.get(opts, :on_drain, [&pause_local_jobs/0]),
       cut: Keyword.get(opts, :cut, &cut_in_flight/1),
       poll_ms: Keyword.get(opts, :poll_ms, @default_poll_ms)
     }}
  end

  @impl true
  def terminate(_reason, state) do
    # Preserve the stronger pre-stop admission fence during ordinary shutdown.
    if not admission_closed?(), do: :atomics.put(flag(), 1, 1)
    drain(state)
  end

  defp drain(%{timeout_ms: 0}), do: :ok

  defp drain(state) do
    started = now()
    deadline = started + state.timeout_ms
    Enum.each(state.on_drain, &run_hook/1)

    Logger.info(
      "draining: #{state.in_flight.()} gateway requests in flight, " <>
        "deadline #{state.timeout_ms}ms"
    )

    case await_idle(state, deadline - cut_grace(state.timeout_ms)) do
      :drained ->
        Logger.info("drained: no gateway requests in flight after #{now() - started}ms")

      {:deadline, remaining} ->
        asked = state.cut.(:drain_deadline)

        Logger.warning(
          "drain: #{remaining} gateway requests still in flight near the deadline; " <>
            "asked #{asked} to end in-band and settle (ADR-0196)"
        )

        await_cut(state, deadline, started)
    end

    flush(state, max(deadline - now(), flush_floor(state.timeout_ms)))
  end

  defp await_cut(state, deadline, started) do
    case await_idle(state, deadline) do
      :drained ->
        Logger.info("drained: the cut requests ended and settled after #{now() - started}ms")

      {:deadline, remaining} ->
        Logger.warning(
          "drain deadline (#{state.timeout_ms}ms) passed with #{remaining} requests in flight; " <>
            "they are cut when the endpoint stops, without a ledger row#{cut_ids()}"
        )
    end
  end

  defp cut_grace(timeout_ms), do: min(@cut_grace_ms, div(timeout_ms, 5))

  # Every process holding an Admission slot is a request in the chat path.
  # One that has finished since the read just finds the message in a mailbox
  # Bandit ignores.
  defp cut_in_flight(reason) do
    pids = Admission.pids()
    Enum.each(pids, &Pump.cut(&1, reason))
    length(pids)
  catch
    :exit, _not_running -> 0
  end

  defp await_idle(state, deadline) do
    case state.in_flight.() do
      0 ->
        :drained

      remaining ->
        left = deadline - now()

        if left <= 0 do
          {:deadline, remaining}
        else
          Process.sleep(min(state.poll_ms, left))
          await_idle(state, deadline)
        end
    end
  end

  defp flush(state, budget) do
    started = now()

    case state.flush.(budget) do
      :ok ->
        Logger.info("observations flushed in #{now() - started}ms")

      _timeout ->
        Logger.warning(
          "observation flush did not finish within #{budget}ms; " <>
            "#{Progress.pending()} settlements still in the pipeline"
        )
    end

    :ok
  end

  defp flush_observations(budget) do
    Ixway.Observe.sync(budget)
  catch
    # A timeout, or a writer that is not running: either way the flush is
    # over, and the caller says how much it left behind.
    :exit, _reason -> :timeout
  end

  # Oban may be off, or started with no queues on this node; a stopping node
  # must not fail to drain because of it.
  defp pause_local_jobs, do: Oban.pause_all_queues(Oban, local_only: true)

  defp run_hook(hook) do
    hook.()
  rescue
    exception ->
      Logger.warning("drain: a start hook raised: #{Exception.message(exception)}")
  catch
    :exit, reason ->
      Logger.warning("drain: a start hook exited: #{Exception.format_exit(reason)}")
  end

  defp cut_ids do
    case InFlight.list() do
      [] ->
        ""

      entries ->
        ids = entries |> Enum.take(@named_requests) |> Enum.map_join(", ", & &1.request_id)
        " (dispatched: #{ids})"
    end
  end

  defp flush_floor(timeout_ms), do: min(@flush_floor_ms, timeout_ms)

  defp now, do: System.monotonic_time(:millisecond)
end
