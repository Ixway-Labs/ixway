defmodule Ixway.Fleet.Snapshot do
  @moduledoc """
  Read-only fleet map projection. Runtime counts read existing ETS state.
  In-flight counts include fresh connected peers; dispatch waits are explicitly
  node-local. Neither is a measurement of an engine's private queue.

  Batch counts aggregate durable item metadata, without loading encrypted work
  or attributing an intent's candidate reservations to a concrete destination.
  The LiveView reads these asynchronously every five seconds, with at most one
  query task per viewer and a two-second query timeout. Expired/cancelled pending
  work is separated from eligible backlog; running claims remain visible until
  workers record their terminal outcome, including during cancellation.
  """
  import Ecto.Query

  alias Ixway.Batches.{Batch, Dequeue, Item}
  alias Ixway.Gateway.{Backend, Dispatch, EngineCapacity, FleetDepth, InFlight, Registry}
  alias Ixway.Operator.Settings
  alias Ixway.Repo

  @doc "Joins registered backends to current in-flight counts, dispatch state and resource transitions."
  @spec runtime() :: [map()]
  def runtime do
    available = not InFlight.unavailable?()
    dispatch_available = :ets.whereis(Ixway.Gateway.Dispatch.Counts) != :undefined

    backends = Registry.backends()
    resources = Enum.group_by(backends, &Backend.capacity_key/1)
    transitions = Registry.pending_resource_transitions()

    backends
    |> Enum.sort_by(&{not Backend.local?(&1), &1.id})
    |> Enum.map(fn backend ->
      resource_key = Backend.capacity_key(backend)
      members = resources[resource_key]
      limits = Enum.map(members, & &1.max_parallel) |> Enum.reject(&is_nil/1)
      policy = Dispatch.policy(resource_key)
      dispatch = if dispatch_available, do: Dispatch.snapshot(resource_key), else: %{}

      %{
        id: backend.id,
        engine: backend.engine,
        provider: backend.provider,
        kind: location_kind(backend),
        in_flight: known_depth(backend.id, available),
        queued: dispatch[:queued],
        dispatch_enabled: not is_nil(policy),
        dispatch: Map.merge(dispatch, reservation_policy(policy, dispatch)),
        parallel: backend.max_parallel,
        queue_limit: policy && Map.get(policy, "queue_limit", 128),
        lifecycle: Map.get(backend, :lifecycle, :ready),
        resource_key: resource_key,
        pending_transition:
          Enum.find(transitions, &(backend.id == &1.backend or resource_key in [&1.from, &1.to])),
        resource_in_flight: resource_depth(resource_key, available),
        resource_parallel: if(limits != [], do: Enum.min(limits)),
        resource_cost_model: effective_resource_cost_model(backend, resource_key),
        engine_capacity: EngineCapacity.status(backend),
        workload_scope: get_in(backend.telemetry || %{}, ["workload_scope"]) || "shared",
        observation_adapter:
          get_in(backend.telemetry || %{}, ["adapter"]) || to_string(backend.engine)
      }
    end)
  end

  defp effective_resource_cost_model(backend, key),
    do: backend.cost_model || Registry.resource_cost_model(key)

  defp known_depth(id, true), do: InFlight.depth(id) + FleetDepth.remote_depth(id)
  defp known_depth(_id, false), do: nil

  defp resource_depth(key, true) do
    case Registry.resource_members(key) do
      members when is_list(members) ->
        Enum.reduce(members, 0, fn id, count -> count + known_depth(id, true) end)

      :unknown ->
        nil
    end
  end

  defp resource_depth(_key, false), do: nil

  defp location_kind(%{location: :unknown}), do: :unknown
  defp location_kind(backend), do: if(Backend.local?(backend), do: :local, else: :cloud)

  defp reservation_policy(nil, _snapshot), do: %{}

  defp reservation_policy(policy, snapshot) do
    %{
      limit: policy["limit"],
      dynamic: policy["dynamic"] == true,
      scope: reservation_scope(policy),
      local_limit: local_allowance(policy, snapshot)
    }
  end

  defp reservation_scope(%{"dynamic" => true}), do: :cluster

  defp reservation_scope(%{"node_limits" => nodes}) when map_size(nodes) > 0,
    do: :cluster

  defp reservation_scope(_policy), do: :per_node

  defp local_allowance(%{"dynamic" => true}, %{grant_expires_in_ms: expires} = snapshot)
       when is_integer(expires) and expires > 0,
       do: snapshot[:grant_limit]

  defp local_allowance(%{"dynamic" => true}, _snapshot), do: nil

  defp local_allowance(%{"node_limits" => nodes}, _snapshot) when map_size(nodes) > 0,
    do: Map.get(nodes, to_string(node()), 0)

  defp local_allowance(policy, _snapshot), do: policy["limit"]

  @doc "Summarizes eligible, held, future and retiring batch work at the supplied instant."
  @spec batches(now :: DateTime.t()) :: map()
  def batches(now \\ DateTime.utc_now()) do
    orphaned =
      dynamic([i, b, j], is_nil(j.id) or j.state in ["cancelled", "completed", "discarded"])

    eligible = eligible_batches(now, orphaned)
    held = batch_holds()
    due = Dequeue.eligibility(now)
    future = future_batches(now, eligible, held)
    retiring = retiring_batches(now, orphaned)

    counts =
      Repo.one(
        from(i in Item,
          as: :item,
          join: b in Batch,
          as: :batch,
          on: b.id == i.batch_id,
          left_join: j in Oban.Job,
          as: :job,
          on: j.id == i.job_id,
          where: i.state in ["pending", "running"],
          select:
            ^%{
              ready: dynamic([i, b], filter(count(i.id), ^due)),
              scheduled: dynamic([i, b], filter(count(i.id), ^future)),
              paused: dynamic([i, b], filter(count(i.id), ^eligible and not is_nil(b.paused_at))),
              collecting:
                dynamic(
                  [i, b],
                  filter(
                    count(i.id),
                    ^eligible and is_nil(b.paused_at) and
                      not is_nil(b.collect_until) and is_nil(b.released_at)
                  )
                ),
              running: dynamic([i, b], filter(count(i.id), i.state == "running")),
              retiring: dynamic([i, b], filter(count(i.id), ^retiring)),
              oldest: dynamic([i, b], filter(min(i.inserted_at), ^eligible))
            }
        ),
        timeout: 2_000
      )

    Map.merge(counts, %{
      enabled: Settings.value!("routing.batches_enabled"),
      concurrency: Settings.value!("jobs.inference_batch_concurrency"),
      sampled_at: now,
      oldest_ms: counts.oldest && max(0, DateTime.diff(now, counts.oldest, :millisecond))
    })
  end

  defp eligible_batches(now, orphaned) do
    dynamic(
      [i, b],
      i.state == "pending" and is_nil(b.cancelled_at) and b.expires_at > ^now and not (^orphaned)
    )
  end

  defp batch_holds do
    dynamic(
      [i, b],
      not is_nil(b.paused_at) or
        (not is_nil(b.collect_until) and is_nil(b.released_at))
    )
  end

  defp future_batches(now, eligible, held) do
    dynamic(
      [i, b, j],
      ^eligible and not (^held) and
        (i.scheduled_at > ^now or
           (j.state in ["scheduled", "retryable"] and j.scheduled_at > ^now))
    )
  end

  defp retiring_batches(now, orphaned) do
    dynamic(
      [i, b],
      i.state == "pending" and
        (not is_nil(b.cancelled_at) or b.expires_at <= ^now or ^orphaned)
    )
  end
end
