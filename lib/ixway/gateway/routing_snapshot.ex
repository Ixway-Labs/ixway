defmodule Ixway.Gateway.RoutingSnapshot do
  @moduledoc """
  What every candidate looked like at the moment the router chose between them.

  ## Why the existing record is not enough

  The decision already stores its candidate list, its exclusions, and what it
  tried. That replays **what happened**. The goal is something stronger —
  *replay fidelity*, meaning enough recorded state to evaluate an alternative
  policy retroactively, without a holdout — and the difference is exactly this
  module.

  "Backend A was chosen" cannot answer "would a latency-first policy have
  chosen B?", because the answer depends on how loaded B was, what its
  predicted wait was, and what SLO was in force — none of which survive the
  request. Those are ephemeral ETS values, gone within seconds. If they are not
  captured at the decision point they are not recoverable at any price, which
  is the same argument that applies to `inflight_at_dispatch`.

  ## Why this is safe on the hot path

  Every value here is an ETS read the router either already performs or can
  perform in well under a microsecond. Nothing here queries Postgres, allocates
  a large structure, or calls a backend.

  One rule is load-bearing: **the snapshot never calls
  `Ixway.Gateway.Saturation.check/2`.** That function advances the hysteresis
  latch, and observing a system must not change it — a snapshot that flipped a
  backend into diversion would be measurement causing the effect it measures.
  `diverting?/1` is the read-only companion, and the authoritative verdict for
  the candidate actually evaluated is recorded separately by the loop.
  """

  alias Ixway.Gateway.{
    Backend,
    Capability,
    Dispatch,
    EngineCapacity,
    FleetDepth,
    InFlight,
    LatencyFeatures,
    LatencyPredictor
  }

  alias Ixway.Gateway.{Registry, Saturation, WaitEstimate}

  @type t :: map()

  @doc """
  Snapshots the fleet state behind a candidate list.

  `required` is the capability set the request needs, so a replay can tell a
  backend that *could not* have served the request from one that merely was not
  chosen.
  """
  @spec capture(candidates :: [map()], required :: [atom()], slo_ms :: pos_integer() | nil) ::
          [t()]
  def capture(candidates, required, slo_ms), do: capture(candidates, required, slo_ms, [])

  @doc "Records the decision-time evidence for each candidate without advancing the saturation latch."
  @spec capture(
          candidates :: [map()],
          required :: [atom()],
          slo_ms :: pos_integer() | nil,
          opts :: keyword()
        ) :: [t()]
  def capture(candidates, required, slo_ms, opts) do
    input_tokens = Keyword.get(opts, :input_tokens)
    placement = Keyword.get(opts, :placement, false)
    resources = if placement, do: resource_depths(candidates), else: %{}

    Enum.map(
      candidates,
      &candidate_state(&1, required, slo_ms, input_tokens, placement, resources)
    )
  end

  defp candidate_state(target, required, slo_ms, input_tokens, placement, resources) do
    case Registry.dispatch_backend(target.backend) do
      {:ok, backend} ->
        state(backend, target, required, slo_ms, input_tokens, placement, resources)

      :error ->
        %{"backend" => target.backend, "model" => target.model, "known" => false}
    end
  end

  defp state(%Backend{} = backend, target, required, slo_ms, input_tokens, placement, resources) do
    descriptor = Capability.describe(backend.id, target.model)
    depth = InFlight.depth(backend.id)
    remote_depth = FleetDepth.remote_depth(backend.id)
    features = LatencyFeatures.capture(backend.id, input_tokens)
    analytic = WaitEstimate.predict_ms(backend.id)
    {predicted, prediction_source} = LatencyPredictor.predict_ms(backend.id, features, analytic)

    snapshot = %{
      "backend" => backend.id,
      "model" => target.model,
      # Backend config can change after this decision is recorded. Preserve
      # both the logical catalog identity and the wire executor so a replay
      # does not have to guess which provider priced or encoded the attempt.
      "provider" => atom_string(Backend.logical_provider(backend)),
      "transport_provider" => req_llm_provider(backend),
      "dialect" => atom_string(backend.dialect),
      "engine" => to_string(backend.engine),
      "priority" => backend.priority,
      # The saturation inputs, which are the whole reason a latency-first
      # policy would have decided differently.
      "inflight" => depth,
      "remote_inflight" => remote_depth,
      "total_inflight" => depth + remote_depth,
      "max_parallel" => backend.max_parallel,
      # Read-only: check/2 would advance the hysteresis latch.
      "diverting" => Saturation.diverting?(backend.id),
      "predicted_wait_ms" => estimate(predicted),
      "analytic_wait_ms" => estimate(analytic),
      "prediction_source" => to_string(prediction_source),
      "latency_features" => features,
      "mean_duration_ms" => estimate(WaitEstimate.mean_duration_ms(backend.id)),
      "slo_ms" => slo_ms,
      # `unknown` is not `cannot`: an unprobed pair permits everything,
      # and a replay has to be able to tell the two apart.
      "missing_capability" => missing(backend.id, target.model, required),
      # The declared tier, which a class-ranking strategy partitions on
      # (`Ixway.Gateway.Routing.Stage`) and a replay needs to tell "ranked
      # below the frontier tier" from "was never in it". `nil` where the pair
      # is described but unclassed, which is a different fact from unknown
      # provenance and is why both are recorded.
      "capability_class" => atom_string(descriptor.class),
      "capability_provenance" => to_string(descriptor.provenance),
      "cost_basis" => if(backend.cost_model, do: "amortized", else: "catalog"),
      "known" => true
    }

    if placement do
      resource_key = Backend.capacity_key(backend)
      resource = Map.get(resources, resource_key, %{local: depth, remote: remote_depth})

      Map.merge(snapshot, %{
        "location" => if(Backend.local?(backend), do: "local", else: "cloud_or_unknown"),
        "lifecycle" => to_string(Map.get(backend, :lifecycle, :ready)),
        "deployment_revision" => Map.get(backend, :deployment_revision),
        "capacity_key" => resource_key,
        "resource_accounting_available" => Map.has_key?(resources, resource_key),
        "resource_local_inflight" => resource.local,
        "resource_remote_inflight" => resource.remote,
        "resource_total_inflight" => resource.local + resource.remote,
        "dispatch" => dispatch_state(resource_key),
        "accounting_available" => not InFlight.unavailable?(),
        "gateway_work" => InFlight.work_summary(backend.id),
        "engine_workload_scope" => workload_scope(backend),
        "engine_capacity" => engine_capacity(backend)
      })
    else
      snapshot
    end
  end

  defp workload_scope(backend) do
    telemetry = Map.get(backend, :telemetry) || %{}
    Map.get(telemetry, "workload_scope", Map.get(telemetry, :workload_scope, "shared"))
  end

  defp dispatch_state(resource_key) do
    Dispatch.snapshot(resource_key)
    |> json_value()
    |> Map.merge(dispatch_policy_limits(Dispatch.policy(resource_key)))
  end

  defp dispatch_policy_limits(%{"dynamic" => true, "limit" => limit}),
    do: %{
      "global_limit" => limit,
      "per_node_limit" => nil,
      "policy_scope" => "dynamic_cluster"
    }

  defp dispatch_policy_limits(%{"node_limits" => nodes, "limit" => limit})
       when is_map(nodes) and map_size(nodes) > 0,
       do: %{
         "global_limit" => limit,
         "per_node_limit" => Map.get(nodes, Atom.to_string(node()), 0),
         "policy_scope" => "static_cluster"
       }

  defp dispatch_policy_limits(%{"limit" => limit}),
    do: %{
      "global_limit" => nil,
      "per_node_limit" => limit,
      "policy_scope" => "per_node"
    }

  defp dispatch_policy_limits(_unconfigured),
    do: %{
      "global_limit" => nil,
      "per_node_limit" => nil,
      "policy_scope" => "unconfigured"
    }

  defp resource_depths(candidates) do
    candidates
    |> Enum.reduce(MapSet.new(), &candidate_resource_key/2)
    |> Enum.reduce(%{}, &put_resource_depth/2)
  end

  defp candidate_resource_key(target, keys) do
    case Registry.dispatch_backend(target.backend) do
      {:ok, backend} -> MapSet.put(keys, Backend.capacity_key(backend))
      :error -> keys
    end
  end

  defp put_resource_depth(key, resources) do
    case indexed_resource_depth(key) do
      {:ok, depth} -> Map.put(resources, key, depth)
      :unknown -> resources
    end
  end

  defp indexed_resource_depth(key) do
    with members when is_list(members) <- Registry.resource_members(key),
         bounded = Enum.take(members, 65),
         true <- bounded != [] and length(bounded) <= 64 do
      {:ok, Enum.reduce(bounded, %{local: 0, remote: 0}, &add_member_depth/2)}
    else
      _ -> :unknown
    end
  end

  defp add_member_depth(id, previous) do
    %{
      local: previous.local + InFlight.depth(id),
      remote: previous.remote + FleetDepth.remote_depth(id)
    }
  end

  defp engine_capacity(backend) do
    case EngineCapacity.lookup(backend) do
      {:ok, snapshot} -> snapshot |> json_value() |> Map.put("status", "ok")
      {:unknown, reason} -> %{"status" => to_string(reason)}
    end
  end

  defp json_value(%DateTime{} = at), do: DateTime.to_iso8601(at)

  defp json_value(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), json_value(value)} end)

  defp json_value(values) when is_list(values), do: Enum.map(values, &json_value/1)
  defp json_value(value) when is_tuple(value), do: inspect(value)

  defp json_value(value) when is_atom(value) and value not in [true, false, nil],
    do: to_string(value)

  defp json_value(value), do: value

  defp missing(backend_id, model, required) do
    case Enum.find(required, &(not Capability.supports?(backend_id, model, &1))) do
      nil -> nil
      capability -> to_string(capability)
    end
  end

  defp estimate(:unknown), do: nil
  defp estimate(value) when is_number(value), do: value

  defp req_llm_provider(backend) do
    case Backend.req_llm_provider(backend) do
      {:ok, provider} -> Atom.to_string(provider)
      {:error, :no_req_llm_provider} -> nil
    end
  end

  defp atom_string(nil), do: nil
  defp atom_string(value) when is_atom(value), do: Atom.to_string(value)
end
