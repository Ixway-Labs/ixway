defmodule Ixway.Gateway.LatencyFeatures do
  @moduledoc """
  Captures the llm-d latency feature schema from request-path memory.

  The open-loop signals available on every backend are populated now. Engine
  metrics that are not yet collected remain `nil`, not zero; the
  learned model has a missing-value branch for exactly that reason.
  """

  alias Ixway.Gateway.{FleetDepth, InFlight}

  @doc "Combines input demand with local queue and engine observations, preserving missing measurements."
  @spec capture(String.t(), non_neg_integer() | nil) :: map()
  def capture(backend_id, input_tokens) do
    local_depth = InFlight.depth(backend_id)

    %{
      "kv_usage" => nil,
      "input_tokens" => input_tokens,
      "queue_depth" => local_depth + FleetDepth.remote_depth(backend_id),
      "running_requests" => local_depth,
      "prefix_cache_match" => nil,
      "in_flight_input_tokens" => InFlight.input_tokens(backend_id)
    }
  end
end
