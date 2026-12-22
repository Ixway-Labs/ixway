defmodule Ixway.LocalInference.Status do
  @moduledoc "Owner-only bounded joins for Model specs; no prompt bodies or delegated fleet view."
  import Ecto.Query
  alias Ixway.Gateway.{Backend, Key, Registry}
  alias Ixway.Gateway.Qualification.Authority
  alias Ixway.LocalInference.{Control, Grant, Resource, Run, Step, TaskEconomics}
  alias Ixway.Observe.RequestRecord
  alias Ixway.Repo

  @doc "Returns the owner’s recent local qualification status, optionally limited to one target."
  @spec latest(term(), {String.t(), String.t()} | nil) :: map()
  def latest(scope, target \\ nil) do
    backends =
      Enum.filter(Registry.backends(), fn backend ->
        Backend.local?(backend) and (is_nil(target) or backend.id == elem(target, 0))
      end)

    if Control.owner(scope) == :ok and backends != [], do: read(backends, target), else: %{}
  rescue
    _ in [Postgrex.Error, DBConnection.ConnectionError, DBConnection.OwnershipError] -> %{}
  catch
    :exit, _ -> %{}
  end

  defp read(backends, target) do
    backend_ids = Enum.map(backends, & &1.id)
    resource_keys = Enum.map(backends, &Backend.capacity_key/1)

    runs =
      from(r in Run,
        where: r.payload["backend"] in ^backend_ids,
        order_by: [desc: r.inserted_at],
        limit: 128
      )
      |> target_query(target)
      |> Repo.all()

    grants =
      from(g in Grant,
        where: g.payload["backend"] in ^backend_ids,
        order_by: [desc: g.inserted_at],
        limit: 128
      )
      |> target_query(target)
      |> Repo.all()

    resources =
      Repo.all(from r in Resource, where: r.key in ^resource_keys, limit: 128)
      |> Map.new(&{&1.key, &1})

    ids = Enum.map(runs, & &1.id)
    steps = Repo.all(from s in Step, where: s.run_id in ^ids, limit: 512)
    economics = economics(runs, steps)
    keys = Repo.all(from k in Key, where: k.status == "qualified" and is_nil(k.role), limit: 128)
    holds = Authority.work_summary()
    now = DateTime.utc_now()

    for backend <- backends,
        model <- if(target, do: [elem(target, 1)], else: backend.models),
        is_binary(model),
        into: %{} do
      target_runs =
        Enum.filter(runs, &(&1.payload["backend"] == backend.id and &1.payload["model"] == model))

      resource_key = Backend.capacity_key(backend)

      {{backend.id, model},
       %{
         protected: backend.resource_authority == :qualified_v1,
         resource_key: resource_key,
         resource: resources[resource_key],
         admitted: match?({:ok, _}, Authority.resource(resource_key)),
         work_summary: Authority.resource_summary(resource_key),
         holds: Enum.filter(holds, &(&1.resource_key == resource_key)),
         runs: target_runs,
         economics: economics,
         grants:
           Enum.filter(
             grants,
             &(&1.payload["backend"] == backend.id and &1.payload["model"] == model)
           ),
         requests:
           steps
           |> Enum.filter(&(&1.run_id in Enum.map(target_runs, fn run -> run.id end)))
           |> Enum.map(& &1.gateway_request_id)
           |> Enum.reject(&is_nil/1),
         keys: keys,
         profiles: Registry.intents() |> Enum.map(& &1.name),
         sampled_at: now,
         coverage:
           "Latest 128 runs and grants, at most 512 trial requests; owner view, this node only."
       }}
    end
  end

  defp target_query(query, nil), do: query

  defp target_query(query, {_backend, model}),
    do: where(query, [row], row.payload["model"] == ^model)

  defp economics(runs, steps) do
    request_ids = Enum.map(steps, & &1.gateway_request_id) |> Enum.reject(&is_nil/1)

    charges =
      Repo.all(
        from r in RequestRecord,
          where: r.id in ^request_ids,
          select: map(r, [:id, :cost_usd, :cost_basis, :unpriced, :status, :interrupted])
      )

    Map.new(runs, fn run ->
      run_steps = Enum.filter(steps, &(&1.run_id == run.id))
      ids = Enum.map(run_steps, & &1.gateway_request_id)

      {run.id,
       TaskEconomics.summarize(run, Enum.filter(charges, &(&1.id in ids)), length(run_steps))}
    end)
  end

  @doc "Seven-day local settlement milestones, with UNPRICED accepted as a settled outcome."
  @spec milestones(term()) :: map()
  def milestones(scope) do
    local = Registry.backends() |> Enum.filter(&Backend.local?/1) |> Enum.map(& &1.id)

    if Control.owner(scope) == :ok and local != [] do
      since = DateTime.add(DateTime.utc_now(), -7, :day)

      rows =
        Repo.all(
          from r in RequestRecord,
            where: r.requested_at >= ^since and r.backend_id in ^local,
            group_by: [r.status, r.unpriced],
            select: {r.status, r.unpriced, count(r.id)},
            limit: 64
        )

      %{
        window_days: 7,
        rows: rows,
        qualified_grants:
          Repo.aggregate(
            from(g in Grant,
              where: is_nil(g.withdrawn_at) and g.expires_at > ^DateTime.utc_now()
            ),
            :count
          )
      }
    else
      %{}
    end
  end
end
