defmodule Ixway.Batches.Scheduler do
  @moduledoc """
  Durable, deadline-bounded future-window scheduling for explicitly addressed,
  enforced, unpinned Economic intents. Other routing modes execute normally.
  The body's model is never rewritten; normal gateway constraints still decide.

  Compare conservative all-candidate cost/finish envelopes across known price
  boundaries. Reserve projected time on EVERY candidate backend (not a promise
  of a concrete route), serializing concurrent placements in Postgres. This is
  bounded joint order search within each batch, not a global flow optimum. Running
  items are not moved. Pending decisions are revalidated at most a minute later;
  no billable claim occurs until ready. Missing facts fail open to execution.

  A five-second deadline margin and a 300-second service ceiling match the batch
  client's limits. Performance estimates are not completion guarantees. The
  24-hour horizon stays in the control plane; ETS still holds ten-minute plans.
  """
  import Ecto.Query
  alias Ixway.Batches.{Batch, Cipher, Item, Optimizer}
  alias Ixway.Gateway.{Backend, Dispatch, Fallback, Registry}
  alias Ixway.Gateway.Routing.Economic
  alias Ixway.Operator.Settings
  alias Ixway.Repo
  alias Ixway.Routing.{ControlState, Planner}

  @doc "Rechecks reservations and chooses the next execution window for a scheduled item."
  @spec prepare(Item.t(), Batch.t(), map(), DateTime.t()) :: :ready | {:snooze, pos_integer()}
  def prepare(item, batch, request, now \\ DateTime.utc_now(:second)) do
    {:ok, result} =
      ControlState.transact("batch:scheduling", fn state ->
        {state, prepare_current(item, Repo.get!(Batch, batch.id), request, now)}
      end)

    result
  end

  defp prepare_current(item, %{dispatch_now_at: at}, _request, now) when not is_nil(at) do
    persist(item, immediate(DateTime.to_unix(now), "operator_dispatch_now"), now)
    :ready
  end

  defp prepare_current(item, batch, request, now) do
    with true <- Settings.value!("routing.batch_scheduling"),
         true <- Map.get(request, "headers", %{}) == %{},
         {:ok, %{strategy: {Economic, _}, mode: :enforce, pin: false} = intent} <-
           Registry.intent(request["body"]["model"]) do
      decision = joint(item, batch, request, intent, now)

      delay = decision["start"] - DateTime.to_unix(now)
      if delay > 0, do: {:snooze, min(delay, 60)}, else: :ready
    else
      _ ->
        persist(item, immediate(DateTime.to_unix(now), "scheduling_not_applicable"), now)
        :ready
    end
  end

  defp joint(item, batch, request, intent, now) do
    {:ok, decision} =
      ControlState.transact("batch:scheduling", fn state ->
        # Bound joint work to this key-owned batch. Different batches remain
        # fixed reservations; running work is never moved.
        pending =
          Repo.all(
            from i in Item,
              where: i.batch_id == ^batch.id and i.state == "pending",
              order_by: i.position,
              limit: 8
          )

        pending = if Enum.any?(pending, &(&1.id == item.id)), do: pending, else: [item]
        plans = Planner.horizon(intent, now, batch.expires_at)

        jobs = Enum.flat_map(pending, &job(&1, plans, batch, request))

        decisions =
          Optimizer.choose(
            jobs,
            DateTime.to_unix(now),
            reservations(Enum.map(jobs, & &1.id), now),
            capacities(intent)
          )

        for sibling <- pending,
            decision = decisions[sibling.id],
            do: persist(sibling, decision, now)

        {state, decisions[item.id] || immediate(DateTime.to_unix(now), "item_changed")}
      end)

    decision
  end

  defp job(sibling, plans, batch, request) do
    with {:ok, payload} <- Cipher.open(sibling.payload, sibling.id <> ":payload"),
         true <- payload["body"]["model"] == request["body"]["model"],
         true <- Map.get(payload, "headers", %{}) == %{} do
      {input, output} = size(payload["body"])

      [
        %{
          id: sibling.id,
          plans: plans,
          input: input,
          output: output,
          deadline: DateTime.to_unix(batch.expires_at)
        }
      ]
    else
      _ -> []
    end
  end

  @doc "Pure deterministic window selection; reservations are non-prompt scheduling metadata."
  @spec choose([term()], integer(), integer(), integer(), integer(), [map()], map()) :: map()
  def choose(plans, input, output, now, deadline, reservations, capacities) do
    if plans == [] or length(reservations) > 10_000 or not Enum.all?(plans, &match?({:ok, _}, &1)) do
      immediate(now, "incomplete_horizon")
    else
      options =
        plans
        |> Enum.map(&elem(&1, 1))
        |> Enum.flat_map(&option(&1, input, output, now, deadline, reservations, capacities))

      case Enum.sort_by(options, &{&1["objective"], &1["start"], &1["generation"]}) do
        [best | _] -> best
        [] -> immediate(now, "no_feasible_window")
      end
    end
  end

  defp option(plan, input, output, now, deadline, reservations, capacities) do
    bucket =
      Enum.find(
        plan["buckets"],
        &(&1["priority"] == "batch" and &1["input"] >= input and &1["output"] >= output)
      )

    if bucket && Enum.all?(bucket["scores"], &Map.get(&1, "account_available", true)) do
      scores = bucket["scores"]
      duration = Enum.max(Enum.map(scores, &ceil(&1["latency_ms"] / 1000)))
      backends = Enum.map(scores, & &1["target"]["backend"]) |> Enum.uniq() |> Enum.sort()

      capacity_keys = capacity_keys(backends, plan["facts"], capacities)

      start =
        slot(max(now, plan["valid_from"]), duration, capacity_keys, reservations, capacities)

      cost = Enum.max(Enum.map(scores, & &1["cost_usd"]))
      weight = plan["latency_usd_per_second"]

      if duration <= 300 and start + duration <= min(plan["valid_until"], deadline - 5) do
        [
          %{
            "start" => start,
            "finish" => start + duration,
            "duration_seconds" => duration,
            "backends" => backends,
            "capacity_keys" => capacity_keys,
            "estimated_cost_usd" => cost,
            "objective" => cost + weight * (start - now + duration),
            "generation" => plan["generation"],
            "signature" => plan["signature"],
            "price_rows" =>
              Enum.map(
                plan["facts"],
                &Map.take(
                  &1,
                  ~w(target input_price_row output_price_row codex_account_id codex_revision subscription_backend subscription_revision account_reset_at quota_forecast cost_basis)
                )
              ),
            "reason" => if(start > now, do: "future_window", else: "execute_now"),
            "method" => "conservative_all_candidates_greedy"
          }
        ]
      else
        []
      end
    else
      []
    end
  end

  defp capacity_keys(backends, facts, capacities) do
    declared = Map.new(facts, &{&1["target"]["backend"], &1["capacity_key"]})
    current = Map.get(capacities, "__resource_keys__", %{})

    backends
    |> Enum.map(&(declared[&1] || Map.get(current, &1, &1)))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp slot(start, duration, backends, reservations, capacities) do
    conflicts =
      Enum.filter(reservations, &(&1["start"] < start + duration and &1["finish"] > start))

    full =
      Enum.any?(backends, fn backend ->
        Enum.count(conflicts, &(backend in reservation_keys(&1, capacities))) >=
          Map.get(capacities, backend, 1)
      end)

    if full and conflicts != [],
      do:
        slot(
          Enum.min(Enum.map(conflicts, & &1["finish"])),
          duration,
          backends,
          reservations,
          capacities
        ),
      else: start
  end

  defp reservation_keys(reservation, capacities) do
    current = Map.get(capacities, "__resource_keys__", %{})

    # Saved reservations retain the domain they were made against, while a
    # pending item will dispatch against today's domain. Reserve both until
    # the item is re-planned; a drained hardware move must not make its future
    # work disappear from either window.
    ((reservation["capacity_keys"] || []) ++
       Enum.map(reservation["backends"] || [], &Map.get(current, &1, &1)))
    |> Enum.uniq()
  end

  defp reservations(ids, now) do
    unix = DateTime.to_unix(now)

    Repo.all(
      from i in Item,
        join: b in Batch,
        on: b.id == i.batch_id,
        where:
          i.id not in ^ids and i.state in ["pending", "running"] and not is_nil(i.schedule) and
            b.expires_at > ^now and is_nil(b.cancelled_at) and
            fragment("(?->>'finish')::bigint > ?", i.schedule, ^unix),
        order_by: i.id,
        limit: 10_001,
        select: i.schedule
    )
  end

  defp capacities(intent) do
    entries =
      Enum.map(Fallback.primary_targets(intent), fn target ->
        capacity_key =
          case Registry.backend(target.backend) do
            {:ok, backend} -> Backend.capacity_key(backend)
            :error -> target.backend
          end

        policy = Dispatch.policy(capacity_key) || %{"limit" => 1}

        {target.backend, capacity_key,
         max(policy["limit"] - Map.get(policy, "foreground_reserved", 0), 1)}
      end)

    entries
    |> Map.new(fn {_backend, key, limit} -> {key, limit} end)
    |> Map.put(
      "__resource_keys__",
      # Reservations belong to every batch, including an intent using another
      # endpoint on the same GPU. Older records carry only backend IDs.
      Map.new(Registry.backends(), &{&1.id, Backend.capacity_key(&1)})
    )
  end

  defp size(body) do
    output =
      body["max_output_tokens"] || body["max_completion_tokens"] || body["max_tokens"] || 65_536

    # Deliberately conservative byte upper bound, not a measured token count.
    {byte_size(Jason.encode!(body)),
     if(is_integer(output) and output > 0, do: output, else: 65_536)}
  end

  defp persist(item, decision, now) do
    Repo.update_all(from(i in Item, where: i.id == ^item.id and i.state == "pending"),
      set: [
        scheduled_at: DateTime.from_unix!(decision["start"]),
        schedule: decision,
        updated_at: now
      ]
    )
  end

  defp immediate(now, reason), do: %{"start" => now, "reason" => reason}
end
