defmodule Ixway.GlobalState do
  @moduledoc """
  Leaving no residue in the application's node-global singletons.

  Most of this suite is isolated by the Ecto sandbox, which the application's
  ETS tables and long-lived GenServers know nothing about. `InFlight`,
  `FleetDepth`, `LatencyPredictor`, `TailDigest`, `Overview`, and
  `Ixway.Metrics` are one instance per node, shared by every test that runs
  against the booted application, and what one module leaves behind the next
  module reads.

  This has now bitten twice, in both directions, which is why it is a module
  and not a third bespoke `on_exit`:

  1. `RequestLiveModeTest` asserts an empty live tail, and seeds its count from
     `InFlight.list/0`. Several modules reset `InFlight` on entry and not on
     exit, so "empty" was a claim about whichever module happened to run
     before it. It survived on module ordering alone until new test files
     reshuffled the deck.
  2. `TailDigestTest` broadcasts to the real raw topics deliberately — that
     wiring is half its contract — so the application's global digest buffers
     those events too. It is `async: false`, which stops a *concurrent*
     LiveView test from seeing them and does nothing about the 250ms
     coalescing timer: a LiveView mounted by the *next* module inside that
     window received them and crashed on fixtures too minimal to render.

  ## Two operations, and picking the wrong one does nothing

  **`drain/0` is non-destructive** and belongs to the *producer*. It forces
  the coalescing broadcasters to publish what they are holding, so buffered
  work cannot surface during someone else's test. It creates no traffic that
  was not already going to be sent — it only makes the timing deterministic
  and moves it to a moment when nobody is subscribed. Safe anywhere, which is
  why `Ixway.DataCase` and `Ixway.ConnCase` register it automatically.

  **`reset/0` is destructive** and belongs to the *consumer*, or to a producer
  cleaning up after itself. It empties the node-global accumulators. It is
  opt-in because a module may legitimately seed global state in `setup_all`
  and expect it to survive between its own tests.

  A module whose failure mode is "the previous module left something here"
  wants `reset`. A module whose failure mode is "I left something for the next
  module" wants `drain`. A module that both reads and writes global state
  wants `isolate/0`, which does both ends.

  ## The setup helpers are for `setup`, and only for `setup`

      setup do
        Ixway.GlobalState.isolate()
      end

  `isolate/0` and `drain_on_exit/0` register an `on_exit`, so they must run in
  the test process. Calling one from inside an `on_exit` callback, or from a
  helper that an `on_exit` calls, raises `on_exit/2 callback can only be
  invoked from the test process` — from there, call `reset/0` or `drain/0`.

  Nothing here is imported anywhere. Every call site names this module, so
  which of the four you are getting is visible where you are reading, and two
  very generic names stay out of every test module in the suite.

  ## Deliberately not included

  `Ixway.Gateway.Registry.reload/0` is configuration, not residue: it rebuilds
  ETS from `Application.get_env`, so a module that changed the env must reload
  and a module that did not has nothing to undo. Folding it in here would hide
  which tests depend on which backend topology.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Ixway.Fleet.EnginePoller
  alias Ixway.Gateway.{ClusterDeltas, EngineCapacity, FleetDepth, InFlight, LatencyPredictor}
  alias Ixway.Metrics
  alias Ixway.Observe.{Overview, TailDigest}
  alias Ixway.PlatformAnalytics.Buffer
  alias Ixway.Pricing.ResourceWindow
  alias Ixway.Shape.{Breaker, Cache, Originals, Sessions}

  # The processes that hold work on a timer. These are the leak vector: an ETS
  # table can only be read by someone who looks, but a coalescer *delivers*.
  @coalescers [TailDigest, Overview, ClusterDeltas]

  # The node-global tables that accumulate. A shaping test whose families time out
  # would otherwise leave the node latched to passthrough for the next one.
  @accumulators [
    Buffer,
    InFlight,
    FleetDepth,
    # Cancel passive polling workers and pending batches before emptying the
    # observations they publish. Tests must restore topology before cleanup:
    # reset cancels old work, while ordinary polling remains enabled.
    EnginePoller,
    EngineCapacity,
    ResourceWindow,
    Ixway.Gateway.IntentSessions,
    Ixway.Gateway.StoredResponses,
    Ixway.Gateway.Routing.External.Cache,
    Ixway.Gateway.Routing.Classifier.Cache,
    Ixway.Gateway.Routing.Escalation.Cache,
    Ixway.Gateway.Routing.SystemOne.Cache,
    # ADR-0287: blocking task-judge flights, failure memory, local admission.
    Ixway.Gateway.Routing.TaskIntent.Judge,
    Ixway.Observe.Routing.Handoff,
    Ixway.Gateway.Routing.CacheEvidence,
    # The classifier's judge double. Unlike the `External` client stub beside
    # it — process-local, and excluded from the inventory for that reason —
    # this one is configured through the application environment, because it
    # also has to answer an Oban worker and the bench rig, neither of which
    # runs in the test's own process. That makes it node-global state a module
    # can leave behind, so it drains here like any other accumulator.
    Ixway.Gateway.Routing.Classifier.Client.Stub,
    Ixway.Gateway.RoutingScorer,
    Ixway.Gateway.Routing.PlanCache,
    # ADR-0084's graded capability projection. Unlike `Gateway.Capability`
    # beside it — excluded because its descriptors are seeded per module —
    # this one is safe to empty globally: it is warmed wholesale from
    # `capability_current`, so clearing it can only cost a re-warm, and a
    # score one module left behind is exactly the residue that would make the
    # next module's `Routing.Capability` rank where it should have declined.
    Ixway.Gateway.CapabilityScores,
    # ADR-0086's routing-policy projection, safe to empty for the same reason:
    # it is warmed wholesale from the org model, so clearing it can only cost
    # a re-warm, and an entry one module left behind is exactly the residue
    # that would route the next module's plain model name through an intent
    # nobody set.
    Ixway.Gateway.RoutingPolicy,
    Ixway.Gateway.EconomicAdmission,
    # ADR-0176's draining flag. A test that stops a drain instance sets it,
    # and left set it has `/readyz` answer 503 `draining` in every later
    # module.
    Ixway.Drain,
    LatencyPredictor,
    Metrics,
    Breaker,
    Cache,
    Sessions,
    Ixway.PromptCache.Sessions,
    Ixway.SemanticCache,
    Originals
  ]

  @doc "The coalescing broadcasters `drain/0` flushes. Asserted by `Ixway.GlobalStateTest`."
  @spec coalescers() :: [module()]
  def coalescers, do: @coalescers

  @doc "The node-global tables `reset/0` empties. Asserted by `Ixway.GlobalStateTest`."
  @spec accumulators() :: [module()]
  def accumulators, do: @accumulators

  @doc """
  Publishes whatever the coalescing broadcasters are holding.

  Call from the producer's `on_exit`, so its traffic is delivered while
  nothing is subscribed rather than into the next module's LiveView.
  """
  @spec drain() :: :ok
  def drain do
    Enum.each(@coalescers, &call(&1, :flush))
  end

  @doc """
  Empties the node-global accumulators: in-flight leases and their counters,
  mirrored peer depths, and the metrics registry.
  """
  @spec reset() :: :ok
  def reset do
    Enum.each(@accumulators, &call(&1, :reset))
  end

  @doc """
  Registers `drain/0` as an `on_exit`. Call from `setup`.

  For a module that *writes* global state. Redundant under `DataCase` and
  `ConnCase`, which already register it; use it in plain `ExUnit.Case`
  modules, which is exactly where the second leak came from.
  """
  @spec drain_on_exit(map()) :: :ok
  def drain_on_exit(_context \\ %{}) do
    on_exit(&__MODULE__.drain/0)
  end

  @doc """
  Resets now and registers a drain-then-reset `on_exit`. Call from `setup`.

  Both ends on purpose. Resetting only on entry protects this module from the
  last one and leaves the next one to fend for itself, which is precisely the
  asymmetry that produced leak 1.
  """
  @spec isolate(map()) :: :ok
  def isolate(_context \\ %{}) do
    # Drain *and* reset at entry, not reset alone. Resetting empties the
    # accumulators but leaves anything a previous module buffered still
    # queued behind the coalescing timer, where it fires a couple of hundred
    # milliseconds later — after this test has mounted whatever it is about
    # to assert on. Entry-drain is what makes this helper protect a consumer
    # whose producer never opted in, which is the only kind of protection
    # that survives someone adding a module without reading this file.
    drain()
    reset()

    on_exit(fn ->
      __MODULE__.drain()
      __MODULE__.reset()
    end)
  end

  # Tolerant of a singleton that is not running: a plain `ExUnit.Case` module
  # may boot no application at all, and `on_exit` runs in its own process
  # after the test, where an exit would fail a test that had already passed.
  # This is a genuine boundary — the helper cannot know which parts of the
  # tree its caller started.
  # The breaker exposes a node-local ETS latch and has no registered process
  # of its own. Reset the latch directly.
  defp call(Breaker, :reset), do: Breaker.reset()

  # Cross-node counter deltas queue in an ETS outbox that `KeyCache` flushes
  # on a timer; there is no process of its own to look up. A flush delivers to
  # the topic now, while nothing is subscribed, rather than into the next
  # module's assertions on it.
  defp call(ClusterDeltas, :flush) do
    ClusterDeltas.flush()
    :ok
  end

  # The shaping memo is a public ETS table plus a `:counters` total; like the
  # breaker it has no process to be missing, and it is an accelerator, so
  # emptying it between tests can only cost a recompute.
  defp call(Cache, :reset), do: Cache.reset()

  defp call(module, message) do
    if Process.whereis(module), do: quietly(module, message), else: :ok
  end

  defp quietly(module, :flush) do
    module.flush()
    :ok
  catch
    # Died between `whereis` and the call, or is shutting down with the
    # application. Either way there is nothing left to drain.
    :exit, _reason -> :ok
  end

  defp quietly(module, :reset) do
    module.reset()
    :ok
  catch
    :exit, _reason -> :ok
  end
end
