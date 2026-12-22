defmodule Ixway.Bench.Regression.RouterStall do
  @moduledoc """
  The `:router_stall` seed: a routing strategy that stalls before it ranks.

  Every other `Ixway.Bench.Regression` seed is applied by
  `Ixway.Bench.Server` in front of the gateway plug. This one cannot be, and
  the difference is the point. What the `routed_*` ceiling gates is work
  inside the *routing decision* — a strategy that scans unbounded, calls out
  of process, or otherwise stops being the microseconds of arithmetic
  `Ixway.Gateway.Routing.Stage` promises — and a sleep in front of the plug
  would land on the routed arm and the unrouted control arm alike, proving
  nothing about which gate catches it. Declared on the routed intent instead,
  it is reached only by a request the router resolves *through that intent*,
  which is exactly one of the bench's five arms.

  It is a real strategy, not a stub: it sleeps and then delegates to
  `Ixway.Gateway.Routing.Stage` with the intent's own options, so the lane
  under the seed measures the shipped ranking plus the stall rather than a
  different ranking entirely. Its options are Stage's and are validated by
  Stage, so an intent that would have loaded clean still loads clean when the
  seed swaps the module in.

  50ms is the same figure `:shape_stall` uses and for the same reasons:
  large enough against a single-digit-millisecond ceiling that a red run is
  unambiguous, small enough that the stub never times out. Nothing here is
  reachable from `IxwayWeb.Endpoint` — the module lives in the bench layer
  and reaches the request path only because a bench run put its name on a
  bench intent.
  """

  @behaviour Ixway.Gateway.Routing.Strategy

  alias Ixway.Gateway.Routing.Stage

  @stall_ms 50

  @doc "How long the seed holds each routed request inside the strategy."
  @spec stall_ms() :: pos_integer()
  def stall_ms, do: @stall_ms

  @impl true
  @spec validate_opts(keyword()) :: :ok | {:error, String.t()}
  def validate_opts(opts), do: Stage.validate_opts(opts)

  @impl true
  def rank(context, candidates, opts) do
    Process.sleep(@stall_ms)
    Stage.rank(context, candidates, opts)
  end
end
