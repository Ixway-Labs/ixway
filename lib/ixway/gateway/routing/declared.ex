defmodule Ixway.Gateway.Routing.Declared do
  @moduledoc """
  The operator's declared candidate order, unchanged.

  Every intent defaults to this strategy, so it is both today's behaviour and
  the baseline every other strategy is evaluated against: an agreement rate
  or a cost delta is only meaningful against a named alternative, and this is
  the one that costs nothing to compute.

  It is deliberately not a no-op at the router — running it means an intent
  decision always carries a `strategy` record, so a `/sessions` decision
  reads the same shape whether or not the operator has configured a ranking.
  """

  @behaviour Ixway.Gateway.Routing.Strategy

  @impl true
  def rank(_context, candidates, _opts) do
    {:ranked, candidates,
     %{
       strategy: "declared",
       version: 1,
       feature_values: %{},
       scores: [],
       verdict: :declared_order,
       fallback: nil
     }}
  end
end
