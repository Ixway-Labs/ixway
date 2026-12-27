defmodule Ixway.Bench.Regression do
  @moduledoc """
  Deliberate performance regressions, armed per bench run, for proving the
  gates can fail.

  The rule is that *a gate must be able to fail*: prove the sustained lane
  catches a seeded regression before trusting it, and record the red run.
  A ceiling nobody has ever seen exceeded is indistinguishable from a
  ceiling that is not wired up, and this repo has already shipped exactly
  that failure once (the bench detached a stale telemetry handler id,
  ignored the `{:error, :not_found}`, and measured the wrong system).

  These live in the **bench harness**, not in the request path. Most are
  applied by `Ixway.Bench.Server` immediately before it calls the gateway
  plug, in the request's own process, which is a faithful stand-in for work
  that has leaked back onto the hot path: same process, same moment, same
  per-request cost. Nothing here is reachable from `IxwayWeb.Endpoint`, and
  nothing arms itself — a run is clean unless `--regression` says otherwise.

  `:router_stall` is the one exception to *where* a seed is applied, and the
  exception is deliberate: it is a routing strategy the routed intent
  declares (`routed_strategy/2`), so it stalls inside
  `Ixway.Gateway.Router.route/2` and only for the one arm that routes through
  an intent. In front of the plug it would stall the routed arm and its own
  unrouted control equally, which would prove nothing about which gate
  catches routing cost.

  `:external_stall` is the second exception, and it is a third place again:
  it lives in the **stub upstream**. `switchyard_latency_ms/1` takes
  `Ixway.Bench.Switchyard`'s decision hop from its 2ms constant to 50ms, and
  that is the entire seed. What `routed_external_ttft_added_p50_ms` gates is
  a synchronous HTTP hop inside `rank/3` (ADR-0082 decision 7), so the honest
  way to redden it is to make the hop slow — a stall in the plug or in the
  strategy would prove a gate on a *different* thing can fail.

  `:classifier_stall` is the third, and it is the same argument one more
  time. What `classified_ttft_added_p50_ms` gates is a synchronous **judge
  call** inside `rank/3` (ADR-0089 decision 5), so the seed lives in the
  deterministic judge response served by `Ixway.Bench.StubProvider`.
  `classifier_sleep_ms/1` takes that response from 2ms to 50ms while the
  shipped Loopback client, internal authentication, gateway dispatch, intent,
  documents and outer plug remain unchanged. It reaches the classified lane
  alone because only its explicit judge model selects that response.

  Ten seeds, each aimed at a different gate:

  | Seed | What it does | Which gate caught it, measured |
  |---|---|---|
  | `:postgres_touch` | one `SELECT 1` per request | the *paired* TTFT ratchet (ADR-0004's iron rule); the sustained lane stayed green at this pool size |
  | `:leak` | retains a megabyte per request, never freed | `sustained_peak_rss_mb` and `sustained_rss_growth_mb`, by two orders of magnitude |
  | `:starve` | serializes every request through one process | `sustained_failure_rate` — 45% success — and the concurrent ratio |
  | `:shape_stall` | sleeps out a shaping deadline on every request that asks for shaping, and only those | the `shaped_*` ratchet; the passthrough lanes stay green |
  | `:trace_stall` | stalls requests carrying the bench's W3C context | the paired TTFT ratchet covering ADR-0051 capture |
  | `:economic_admission_stall` | stalls every gateway request after it enters the harness | the paired TTFT ratchet covering bounded economic admission |
  | `:router_stall` | stalls **inside the strategy** on every request routed through the bench intent | `routed_ttft_added_p50_ms` (ADR-0081); every other lane stays green |
  | `:external_stall` | takes the **stub Switchyard's** decision hop from 2ms to 50ms | `routed_external_ttft_added_p50_ms` (ADR-0082 decision 7); every other lane, the Stage-routed one included, stays green |
  | `:classifier_stall` | takes the StubProvider's explicit **judge-model response** from 2ms to 50ms | `classified_ttft_added_p50_ms` (ADR-0089 decision 5); every other lane, both other routed ones included, stays green |
  | `:stored_stall` | stalls every Responses request, and only those | the `stored_*` ratchet; every other lane stays green |

  One result did **not** go the way the design predicted: a leak large
  enough to matter also costs CPU to allocate, so it disturbs the paired TTFT
  ratchet too — the RSS gates' contribution is margin and a name for the
  failure, not exclusive detection.
  """

  alias Ixway.Bench.Regression.RouterStall
  alias Ixway.Bench.Rig
  alias Ixway.Bench.Switchyard

  @leak_table :ixway_bench_leak
  @starve_name Ixway.Bench.Regression.Starve

  @type seed ::
          :postgres_touch
          | :leak
          | :starve
          | :shape_stall
          | :trace_stall
          | :economic_admission_stall
          | :router_stall
          | :external_stall
          | :classifier_stall
          | :stored_stall

  @doc "The seeds `--regression` accepts."
  @spec seeds() :: [seed()]
  def seeds,
    do: [
      :postgres_touch,
      :leak,
      :starve,
      :shape_stall,
      :trace_stall,
      :economic_admission_stall,
      :router_stall,
      :external_stall,
      :classifier_stall,
      :stored_stall
    ]

  @doc "Parses a CLI value into a seed, or `:error`."
  @spec parse(String.t() | nil) :: {:ok, seed() | nil} | :error
  def parse(nil), do: {:ok, nil}

  def parse(value) do
    case Enum.find(seeds(), &(to_string(&1) == value)) do
      nil -> :error
      seed -> {:ok, seed}
    end
  end

  @doc """
  The strategy the routed lane's intent declares under a seed.

  `:router_stall` swaps `Ixway.Gateway.Routing.Stage` for
  `Ixway.Bench.Regression.RouterStall`, which stalls and then delegates back
  to Stage with the same options — so the seeded lane measures the shipped
  ranking *plus* the stall rather than a different ranking whose red run
  would prove nothing about this gate. Every other seed, and no seed at all,
  leaves the intent's declaration exactly as `Ixway.Bench.Rig` wrote it.
  """
  @spec routed_strategy(seed() | nil, {module(), keyword()}) :: {module(), keyword()}
  def routed_strategy(:router_stall, {_module, opts}), do: {RouterStall, opts}
  def routed_strategy(_seed, strategy), do: strategy

  @doc """
  How long the stub Switchyard holds each decision under a seed.

  `:external_stall` is the only seed that reaches it, and it reaches nothing
  else: the strategy, the intent and the plug are all untouched, so a red
  `routed_external_ttft_added_p50_ms` on this seed is a slow *hop* and cannot
  be anything else. Every other seed, and no seed at all, gets the clean
  run's constant.
  """
  @spec switchyard_latency_ms(seed() | nil) :: pos_integer()
  def switchyard_latency_ms(:external_stall), do: Switchyard.stall_latency_ms()
  def switchyard_latency_ms(_seed), do: Switchyard.decision_latency_ms()

  @doc """
  How long StubProvider takes to answer the explicit judge model under a seed.

  `:classifier_stall` is the only seed that reaches it, and it reaches
  nothing else: the classified intent, its strategy options, its two
  documents and the plug are all untouched, so a red
  `classified_ttft_added_p50_ms` on this seed is a slow *judge* and cannot be
  anything else. Every other seed, and no seed at all, gets the clean run's
  constant.

  It is the exact analogue of `switchyard_latency_ms/1`, one layer further
  out: there the thing being priced is a hop ixway makes, here it is a model
  call ixway makes, and in both cases the honest way to redden the gate is to
  make the thing itself slow.
  """
  @spec classifier_sleep_ms(seed() | nil) :: pos_integer()
  def classifier_sleep_ms(:classifier_stall), do: Rig.judge_stall_ms()
  def classifier_sleep_ms(_seed), do: Rig.judge_latency_ms()

  @doc "Prepares any process or table a seed needs. Safe to call twice."
  @spec arm(seed() | nil) :: :ok
  def arm(nil), do: :ok

  def arm(:leak) do
    if :ets.whereis(@leak_table) == :undefined do
      :ets.new(@leak_table, [:named_table, :public, :duplicate_bag, write_concurrency: true])
    end

    :ok
  end

  def arm(:starve) do
    case Agent.start_link(fn -> 0 end, name: @starve_name) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end
  end

  def arm(seed)
      when seed in [
             :postgres_touch,
             :shape_stall,
             :trace_stall,
             :economic_admission_stall,
             :router_stall,
             :external_stall,
             :classifier_stall,
             :stored_stall
           ],
      do: :ok

  @doc "Releases whatever `arm/1` set up, so a bench run leaves no residue."
  @spec disarm(seed() | nil) :: :ok
  def disarm(:leak) do
    if :ets.whereis(@leak_table) != :undefined, do: :ets.delete(@leak_table)
    :ok
  end

  def disarm(:starve) do
    case Process.whereis(@starve_name) do
      nil -> :ok
      pid -> Agent.stop(pid)
    end
  end

  def disarm(_seed), do: :ok

  @doc """
  Applies the seeded regression for one request, in the caller's process.

  Takes the request so a seed can target one arm of a paired lane: the
  `:shape_stall` seed reads the shaping policy header and leaves every other
  request alone.
  """
  @spec apply_to_request(seed() | nil, Plug.Conn.t()) :: :ok
  def apply_to_request(nil, _conn), do: :ok

  # The one seed the server does not apply: it is declared on the routed
  # intent instead (`routed_strategy/2`) so it stalls inside the routing
  # decision, which is the thing `routed_ttft_added_p50_ms` gates. Stalling
  # here would also stall the lane's own unrouted control arm, and the
  # difference between them is the measurement.
  def apply_to_request(:router_stall, _conn), do: :ok

  # The second seed the server does not apply, for a sharper version of the
  # same reason: it lives in `Ixway.Bench.Switchyard`'s own sleep
  # (`switchyard_latency_ms/1`), which only a request that reaches inline
  # mode ever pays.
  def apply_to_request(:external_stall, _conn), do: :ok

  # The third, and the same reason once more: it lives in StubProvider's
  # explicit judge-model response (`classifier_sleep_ms/1`), which only a
  # blocking classification on a session's first turn ever pays.
  def apply_to_request(:classifier_stall, _conn), do: :ok

  # ADR-0004's iron rule, violated on purpose. One trivially cheap query,
  # which is exactly the shape of the mistake worth catching: nobody ever
  # puts a slow query on the hot path deliberately, they put a fast one there
  # and the pool runs out at rate.
  def apply_to_request(:postgres_touch, _conn) do
    Ixway.Repo.query!("SELECT 1")
    :ok
  end

  # A megabyte of unshared binary per request, retained forever. Binaries
  # this size are refcounted off-heap, so no per-process GC will reclaim them
  # while the table holds a reference — which is what makes this a *leak*
  # rather than garbage.
  @leak_bytes 1_048_576

  def apply_to_request(:leak, _conn) do
    :ets.insert(@leak_table, {System.unique_integer(), :binary.copy(<<0>>, @leak_bytes)})
    :ok
  end

  # One process every request must pass through. The BEAM's answer to
  # concurrency is that there is no such process; introducing one converts a
  # concurrent gateway into a serial one without changing any single
  # request's cost, which is precisely the regression a sequential p50 cannot
  # see.
  #
  # 20ms is calibrated against the default lane: it caps the whole gateway at
  # 50 requests per second, so a 100rps offer builds a backlog that crosses
  # the `Agent` call timeout partway through the run and starts failing
  # requests. A seed that merely made things slower would prove nothing about
  # a gate on success rate.
  @starve_ms 20

  def apply_to_request(:starve, _conn) do
    Agent.get_and_update(@starve_name, fn count ->
      Process.sleep(@starve_ms)
      {count, count + 1}
    end)

    :ok
  end

  # A shaper that burns its whole deadline on every request — the request
  # shaping fail-open design's worst legal case, where `Task.await` kills the worker
  # and the original bytes go up, and every shaped request has paid the
  # deadline for nothing. Applied only to requests that *ask* for shaping
  # (the bench's shaped arm carries `x-ixway-policy`, see `Rig`), because the
  # thing under proof is that the `shaped_*` ceilings catch a shaping cost
  # the passthrough ceilings never see: a seed that stalled every request
  # would fail the passthrough lanes too and prove nothing about the new
  # gates.
  #
  # 50ms is large against the shaped ceilings and small against anything an
  # upstream does, so a red run is unambiguous and the stub never times out.
  @shape_stall_ms 50

  def apply_to_request(:shape_stall, conn) do
    if Plug.Conn.get_req_header(conn, "x-ixway-policy") == [Rig.shaped_policy()] do
      Process.sleep(@shape_stall_ms)
    end

    :ok
  end

  @stored_stall_ms 50

  # Nothing else in the bench sends Responses, so this reddens the `stored_*`
  # ceilings alone.
  def apply_to_request(:stored_stall, conn) do
    if conn.request_path == "/v1/responses", do: Process.sleep(@stored_stall_ms)
    :ok
  end

  @trace_stall_ms 25

  def apply_to_request(:trace_stall, conn) do
    if Plug.Conn.get_req_header(conn, "traceparent") != [] do
      Process.sleep(@trace_stall_ms)
    end

    :ok
  end

  @economic_admission_stall_ms 50

  def apply_to_request(:economic_admission_stall, _conn) do
    Process.sleep(@economic_admission_stall_ms)
    :ok
  end

  @doc "How long the traced-request seed stalls each proxied bench request."
  @spec trace_stall_ms() :: pos_integer()
  def trace_stall_ms, do: @trace_stall_ms

  @doc "How long `:shape_stall` holds each shaped request, for the seed's test."
  @spec shape_stall_ms() :: pos_integer()
  def shape_stall_ms, do: @shape_stall_ms
end
