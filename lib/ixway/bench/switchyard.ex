defmodule Ixway.Bench.Switchyard do
  @moduledoc """
  A stub Switchyard decision server for the `routed_external_*` bench lane
  (ADR-0082 decision 7): Bandit on an ephemeral loopback port answering
  `POST /v1/decision` with one valid decision body, after a **fixed,
  documented sleep**.

  It is the sibling of `Ixway.Bench.StubProvider` — the same "start a real
  socket in-process so the measurement crosses a real transport" trick — and
  it exists for the reason decision 7 states outright: inline mode is a
  synchronous network hop inside `rank/3`, and CI cannot depend on a live
  Switchyard.

  ## The latency is deterministic, not realistic

  `Process.sleep(latency_ms)` with `latency_ms` fixed at
  `decision_latency_ms/0` (2ms) for a clean run. That number is **not** a
  claim about what a real Switchyard costs — it is a constant chosen so the
  lane measures a decision *hop* (a request encode, a socket round trip, a
  response decode, a target-key join) with a stable, nameable component
  rather than whatever a router happened to do that second. A real
  deployment's cost is operator-measured; this gate never claims it.

  `Ixway.Bench.Regression`'s `:external_stall` seed swaps the constant for
  `stall_latency_ms/0` (50ms), which is the whole seed: it is the one
  regression that lives in a *stub upstream* rather than in the plug or in a
  strategy, because the thing `routed_external_ttft_added_p50_ms` gates is
  the hop, and the honest way to redden a hop is to make the hop slow.

  ## The body is valid, and its `selected.target` is a real join

  `Ixway.Gateway.Routing.External` never trusts a decision's `model` string:
  it matches `selected.target` (and then each of `fallbacks[].target`)
  against `Ixway.Gateway.Routing.External.TargetKey.slug/2` computed from
  each of ixway's own filtered candidates (ADR-0082 decision 2). So a stub
  answering with a *plausible* target key would make the lane measure the
  `:no_candidate_matched` fallback path — the same class of
  under-measurement the shaped lane once spent time in — and every number
  would still print. `Ixway.Bench.Rig` therefore hands this module the exact
  slug of the intent's frontier candidate, and
  `Ixway.Bench.RigTest` asserts the enforced ranking actually moved the
  dispatched head onto it.

  The `llm_client.base_url` in the answer is deliberately a dead address:
  ixway dispatches to the candidate *it* declared and admitted, never to a
  URL a decision named, and a lane that could accidentally dial Switchyard's
  suggestion would be measuring a rule ADR-0053 forbids.

  ## Proving it was hit

  A run that fell back — a wrong port, an unconfigured `base_url`, a
  malformed body — would still fill the table, so the lane counts. The
  counter is an `:atomics`-backed `:counters` reference created in
  `start!/1` and read by `hits/0`; the run prints the total beside the
  strategy's verdict.
  """

  @behaviour Plug

  import Plug.Conn

  alias Ixway.Gateway.Routing.External.TargetKey

  # A clean run's decision hop. Small enough that the lane's number is
  # dominated by what ixway does either side of the socket (encode, redact,
  # decode, join) rather than by an arbitrary sleep, and large enough to be
  # a nameable constant in the budget file's arithmetic.
  @decision_latency_ms 2

  # The `:external_stall` seed. The same 50ms every other stall seed uses,
  # and for the same reasons: unambiguous against a single-digit-millisecond
  # ceiling, and far under the client's 2,000ms inline timeout, so a red run
  # measures a slow router rather than a client error's fallback path.
  @stall_latency_ms 50

  @hits_key {__MODULE__, :hits}

  @doc "The fixed added latency of a clean run's decision hop, in milliseconds."
  @spec decision_latency_ms() :: pos_integer()
  def decision_latency_ms, do: @decision_latency_ms

  @doc "The `:external_stall` seed's latency, in milliseconds."
  @spec stall_latency_ms() :: pos_integer()
  def stall_latency_ms, do: @stall_latency_ms

  @doc """
  Starts the stub on an ephemeral loopback port; returns `{pid, base_url}`.

  Options, all required by the caller even though each has a shape this
  module could guess, because a guessed target key is exactly the failure
  the moduledoc describes:

    * `latency_ms` — the fixed sleep before every answer.
    * `selected` / `fallback` — `{backend_id, model}` pairs. Their
      `TargetKey.slug/2` is what goes on the wire, computed here so the
      producer and the consumer of the join read the same function.

  Resets the hit counter, so `hits/0` counts one run.
  """
  @spec start!(keyword()) :: {pid(), String.t()}
  def start!(opts) do
    hits = :counters.new(1, [:write_concurrency])
    :persistent_term.put(@hits_key, hits)

    plug_opts = Keyword.put(opts, :hits, hits)

    {:ok, pid} =
      Bandit.start_link(plug: {__MODULE__, plug_opts}, scheme: :http, ip: :loopback, port: 0)

    {:ok, {_address, port}} = ThousandIsland.listener_info(pid)
    {pid, "http://127.0.0.1:#{port}"}
  end

  @doc "How many decisions this stub has answered since `start!/1`."
  @spec hits() :: non_neg_integer()
  def hits do
    case :persistent_term.get(@hits_key, nil) do
      nil -> 0
      counter -> :counters.get(counter, 1)
    end
  end

  @impl true
  def init(opts) do
    config = Map.new(opts)

    # Encoded once, at start. The stub's own per-request cost is then the
    # sleep and the socket and nothing else — a `Jason.encode!` per answer
    # would put the stub's JSON work inside the number the ceiling gates.
    Map.put(config, :body, Jason.encode!(decision_body(config)))
  end

  @impl true
  def call(%Plug.Conn{method: "POST", request_path: "/v1/decision"} = conn, config) do
    {:ok, _body, conn} = read_body(conn, length: 50_000_000)

    :counters.add(config.hits, 1, 1)

    # Simulated router latency, not test synchronization — the same carve-out
    # `Ixway.Bench.StubProvider`'s profile sleeps carry.
    Process.sleep(config.latency_ms)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, config.body)
  end

  def call(conn, _config), do: send_resp(conn, 404, "not a switchyard path")

  # The literal shape ADR-0082 verified against Switchyard's own
  # `DecisionResponse` at commit cf958179dd1d2f7237beca938db3010d02f2427a,
  # and the shape `Ixway.Gateway.Routing.External.Codec.decode/1` fails
  # closed on anything but.
  defp decision_body(config) do
    %{
      "selected" => target(config.selected),
      "fallbacks" => [target(config.fallback)]
    }
  end

  defp target({backend, model}) do
    %{
      "target" => TargetKey.slug(backend, model),
      "model" => model,
      # Never dialed. ixway dispatches to the candidate it declared and
      # admitted; a decision's own `base_url` is information, not an
      # instruction (ADR-0053, ADR-0082 decision 2).
      "llm_client" => %{"format" => "anthropic_messages", "base_url" => "http://127.0.0.1:1"},
      "extra_body" => %{}
    }
  end
end
