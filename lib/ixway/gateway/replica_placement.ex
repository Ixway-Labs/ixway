defmodule Ixway.Gateway.ReplicaPlacement do
  @moduledoc """
  Places an already-qualified request within explicitly equivalent replicas.

  Placement is an intent's separate `:off`, `:shadow` or `:enforce` decision.
  It never changes model identity or crosses a quality class to balance load.
  Replicas share an explicit group, model, deployment revision, artifact
  revision, quantization and context limit. Their performance rates may differ.
  A permutation fills only that group's original positions in the strategy's
  order, so placement cannot undo a model or quality decision.

  Declared prefill/decode profiles and cached gateway/engine work produce a
  conservative estimate, not a completion guarantee. Full-lease input work
  remains counted until completion; it is not labelled uncached prefill work.
  Missing rates, stale enabled telemetry, peer work with unknown size and
  unbounded running output preserve the group's original order. Hard capacity
  remains Dispatch-owned and session pins remain Router-owned.
  """

  alias Ixway.Fleet.{Calibration, CalibrationV2}
  alias Ixway.Gateway.{Backend, Capability, Registry}

  @version 1

  @doc "Evaluates placement only within equivalent replicas and applies it in enforcement mode."
  @spec apply(map(), map() | nil, map()) :: map()
  def apply(decision, nil, _request), do: decision

  def apply(decision, intent, request) do
    case Map.get(intent, :placement, :off) do
      :off -> decision
      mode -> place(decision, intent, request, mode)
    end
  end

  defp place(decision, intent, request, mode) do
    preferred = local_first(decision.candidates, Map.get(intent, :local_first, false))
    states = Map.new(decision.candidate_states, &{{&1["backend"], &1["model"]}, &1})
    groups = Enum.group_by(preferred, &equivalence/1)

    {orders, evidence} =
      groups
      |> Enum.reject(fn {key, targets} -> is_nil(key) or length(targets) < 2 end)
      |> Enum.sort_by(fn {key, _targets} -> key end)
      |> Enum.map_reduce([], fn group, records ->
        {order, record} = rank_group(group, states, request, intent)
        {order, [record | records]}
      end)

    queues = Map.new(orders)

    {ranked, _queues} =
      Enum.map_reduce(preferred, queues, &fill_position/2)

    record = %{
      "version" => @version,
      "mode" => to_string(mode),
      "local_first" => Map.get(intent, :local_first, false),
      "declared" => decision.candidates,
      "ranked" => ranked,
      "groups" => Enum.reverse(evidence),
      "pin_overrode" => false,
      "fallback" => if(map_size(queues) == 0, do: "no_equivalent_replica_group", else: nil)
    }

    decision = %{
      decision
      | feature_values: Map.put(decision.feature_values, :replica_placement, record)
    }

    if mode == :enforce and ranked != decision.candidates,
      do: %{decision | candidates: ranked, reason: :replica_placement},
      else: decision
  end

  defp rank_group({key, targets}, states, request, intent) do
    facts = Enum.map(targets, &score(&1, states[{&1.backend, &1.model}], request))
    usable = Enum.all?(facts, &is_number(&1["predicted_ttft_ms"]))
    pairs = Enum.zip(targets, facts)

    ranked =
      if usable,
        do: Enum.sort_by(pairs, fn {_target, fact} -> rank(fact, intent) end),
        else: pairs

    order = Enum.map(ranked, &elem(&1, 0))

    record = %{
      "replica_group" => elem(key, 0),
      "model" => elem(key, 1),
      "deployment_revision" => elem(key, 2),
      "facts" => facts,
      "fallback" => if(usable, do: nil, else: "incomplete_work_or_performance"),
      "ranked" => order
    }

    {{key, order}, record}
  end

  defp fill_position(target, remaining) do
    key = equivalence(target)

    case Map.get(remaining, key) do
      [head | tail] -> {head, Map.put(remaining, key, tail)}
      _ -> {target, remaining}
    end
  end

  defp local_first(candidates, false), do: candidates

  defp local_first(candidates, true) do
    candidates
    |> Enum.chunk_by(fn target -> Capability.describe(target.backend, target.model).class end)
    |> Enum.flat_map(fn band ->
      {local, other} = Enum.split_with(band, &local_target?/1)
      local ++ other
    end)
  end

  defp local_target?(target) do
    case Registry.backend(target.backend) do
      {:ok, backend} -> Backend.local?(backend)
      :error -> false
    end
  end

  defp equivalence(target) do
    with {:ok, backend} <- Registry.backend(target.backend),
         group when is_binary(group) and group != "" <- Map.get(backend, :replica_group),
         revision when is_binary(revision) and revision != "" <-
           Map.get(backend, :deployment_revision),
         profile when is_map(profile) <- Backend.model_profile(backend, target.model),
         artifact when is_binary(artifact) and artifact != "" <- value(profile, :revision),
         quantization when is_binary(quantization) and quantization != "" <-
           value(profile, :quantization),
         context when is_integer(context) and context > 0 <- value(profile, :context_tokens),
         class when not is_nil(class) <- Capability.describe(target.backend, target.model).class do
      {group, target.model, revision, artifact, quantization, context, class}
    else
      _ -> nil
    end
  end

  defp score(target, nil, _request), do: %{"target" => target, "predicted_ttft_ms" => nil}

  defp score(target, state, request) do
    case Registry.backend(target.backend) do
      {:ok, backend} -> score_backend(target, state, request, backend)
      :error -> %{"target" => target, "predicted_ttft_ms" => nil, "fallback" => "backend_removed"}
    end
  end

  defp score_backend(target, state, request, backend) do
    profile = Backend.model_profile(backend, target.model)
    calibration = Calibration.status(profile, backend, target.model)
    prefill = value(profile, :prefill_tps)
    decode = value(profile, :decode_tps)
    input = Map.get(request, :input_tokens)
    work = default(state["gateway_work"], %{})
    capacity = default(state["engine_capacity"], %{})
    remote = default(state["remote_inflight"], 0)
    total = default(state["total_inflight"], 0)
    resource_total = default(state["resource_total_inflight"], total)
    declared_parallel = state["max_parallel"]
    engine_parallel = capacity["max_running_requests"]
    dispatch_parallel = get_in(state, ["dispatch", "global_limit"])
    parallel = effective_parallel(engine_parallel, declared_parallel, dispatch_parallel)
    queued = capacity["queued_requests"]
    gateway_queue = default(get_in(state, ["dispatch", "queued"]), 0)
    engine_running = capacity["running_requests"]
    active = max(total, default(engine_running, 0) + default(queued, 0))
    waiting_tokens = capacity["waiting_uncached_tokens"]
    warm_models = capacity["warm_models"]
    warm = model_warm?(warm_models, target.model)
    load_ms = value(profile, :load_ms)
    load_bound = if(warm == true, do: 0, else: load_ms)

    domain = %{
      "input_tokens" => input,
      "output_tokens" => request[:max_output_tokens],
      "concurrency" => active + 1,
      "state" =>
        case warm do
          true -> "warm"
          false -> "cold"
          _ -> nil
        end
    }

    calibration =
      if calibration[:schema_version] == 2,
        do:
          Map.put(
            calibration,
            :request_domain,
            CalibrationV2.domain_state(calibration.domain, domain)
          ),
        else: calibration

    known =
      Enum.all?([
        performance_known?(prefill, decode, input, parallel, load_bound),
        calibration_usable?(calibration),
        accounting_known?(state, capacity, work, remote, resource_total),
        queue_work_known?(gateway_queue, queued, waiting_tokens)
      ])

    inputs = %{
      input: input,
      prefill: prefill,
      decode: decode,
      work: work,
      parallel: parallel,
      queued: queued,
      gateway_queue: gateway_queue,
      waiting_tokens: waiting_tokens,
      active: active,
      total: total,
      load_bound: load_bound
    }

    predicted = estimate_finish(known, inputs)

    %{
      "target" => target,
      "predicted_ttft_ms" => predicted,
      "profile_source" =>
        if(is_nil(profile["calibration"]),
          do: "operator_declared_performance",
          else: "operator_imported_engine_measurements"
        ),
      "calibration" => calibration,
      "prefill_tps" => prefill,
      "decode_tps" => decode,
      "load_ms" => load_ms,
      "warm" => warm,
      "local" => Backend.local?(backend),
      "local_inflight" => state["inflight"],
      "remote_inflight" => remote,
      "total_inflight" => state["total_inflight"],
      "resource_total_inflight" => resource_total,
      "resource_local_inflight" => state["resource_local_inflight"],
      "resource_remote_inflight" => state["resource_remote_inflight"],
      "gateway_work" => work,
      "engine_capacity" => capacity,
      "engine_workload_scope" => state["engine_workload_scope"] || "shared",
      "external_work_accounting" => engine_work_basis(state, capacity),
      "capacity_key" => state["capacity_key"],
      "dispatch" => state["dispatch"],
      "effective_parallelism" => parallel,
      "declared_max_parallel" => declared_parallel,
      "engine_max_running_requests" => engine_parallel,
      "dispatch_global_limit" => dispatch_parallel,
      "dispatch_per_node_limit" => get_in(state, ["dispatch", "per_node_limit"]),
      "dispatch_policy_scope" => get_in(state, ["dispatch", "policy_scope"]),
      "kv_usage" => capacity["kv_usage"],
      "work_basis" => "full_lease_input_and_output_bounds; peer_work_unknown",
      "fallback" => profile_fallback(predicted, calibration)
    }
  end

  defp profile_fallback(predicted, _calibration) when is_number(predicted), do: nil

  defp profile_fallback(_predicted, %{schema_version: 2, request_domain: domain}) do
    case domain do
      :outside -> "calibration_outside_envelope"
      :unknown -> "calibration_workload_unknown"
      :insufficient -> "calibration_incomplete_coverage"
      :supported -> "unknown_work_or_performance"
    end
  end

  defp profile_fallback(_predicted, %{state: :current, warnings: [_ | _]}),
    do: "calibration_incomplete_coverage"

  defp profile_fallback(_predicted, %{reason: reason})
       when reason not in [:manual_declaration, :matching_evidence],
       do: "calibration_" <> to_string(reason)

  defp profile_fallback(_predicted, _calibration), do: "unknown_work_or_performance"

  defp calibration_usable?(%{schema_version: 2, state: :current, request_domain: :supported}),
    do: true

  defp calibration_usable?(%{schema_version: 2}), do: false
  defp calibration_usable?(%{reason: :manual_declaration}), do: true
  defp calibration_usable?(%{state: :current, warnings: []}), do: true
  defp calibration_usable?(_calibration), do: false

  defp performance_known?(prefill, decode, input, parallel, load_bound) do
    positive(prefill) && positive(decode) && is_integer(input) && input >= 0 &&
      parallel && is_number(load_bound)
  end

  defp accounting_known?(state, capacity, work, remote, resource_total) do
    capacity["status"] in ["ok", "disabled"] and state["accounting_available"] == true and
      remote == 0 and work["complete"] == true and resource_work_known?(state, resource_total) and
      engine_work_known?(state, capacity) and dispatch_work_known?(state)
  end

  defp dispatch_work_known?(state) do
    active = default(get_in(state, ["dispatch", "active"]), 0)
    accounted = default(state["resource_local_inflight"], default(state["inflight"], 0))
    active <= accounted
  end

  defp engine_work_known?(state, capacity),
    do: engine_work_basis(state, capacity) != "unknown_external_work"

  defp engine_work_basis(_state, %{"status" => "disabled"}),
    do: "gateway_estimate_without_engine_observation"

  defp engine_work_basis(%{"engine_workload_scope" => "gateway_only"}, _capacity),
    do: "operator_asserted_gateway_only_resource"

  defp engine_work_basis(_state, capacity) do
    if is_integer(capacity["queued_requests"]) and is_integer(capacity["running_requests"]),
      do: "observed_engine_request_counts",
      else: "unknown_external_work"
  end

  defp resource_work_known?(state, resource_total) do
    resource_total <= default(state["total_inflight"], 0) and
      state["resource_accounting_available"] != false
  end

  defp queue_work_known?(gateway_queue, queued, waiting_tokens) do
    gateway_queue == 0 and (not is_integer(queued) or queued == 0 or is_number(waiting_tokens))
  end

  defp estimate_finish(false, _inputs), do: nil

  defp estimate_finish(true, inputs) do
    # A declared running count beyond gateway leases has unknown output work.
    if inputs.active > inputs.total, do: nil, else: predict_work(inputs)
  end

  defp predict_work(inputs) do
    own_prefill = inputs.input / inputs.prefill * 1_000
    existing_prefill = default(inputs.work["input_tokens"], 0) / inputs.prefill * 1_000
    existing_decode = default(inputs.work["output_token_bound"], 0) / inputs.decode * 1_000
    serialized_work = (existing_prefill + existing_decode) / inputs.parallel
    own_prefill + serialized_work + queue_prefill(inputs, own_prefill) + inputs.load_bound
  end

  defp queue_prefill(%{waiting_tokens: tokens, prefill: rate}, _own) when is_number(tokens),
    do: tokens / rate * 1_000

  defp queue_prefill(inputs, own) do
    requests =
      if is_integer(inputs.queued),
        do: max(inputs.queued, inputs.gateway_queue),
        else: inputs.gateway_queue

    requests * own
  end

  defp model_warm?(models, model) when is_list(models), do: model in models
  defp model_warm?(_models, _model), do: nil
  defp default(value, fallback), do: value || fallback

  defp rank(fact, intent) do
    pressure = fact["kv_usage"]

    {Map.get(intent, :local_first, false) and not fact["local"],
     is_number(pressure) and pressure >= 0.95, fact["predicted_ttft_ms"]}
  end

  defp value(map, field), do: Map.get(map, field, Map.get(map, Atom.to_string(field)))
  defp positive(value) when is_number(value) and value > 0, do: value
  defp positive(_), do: nil

  # A declaration cannot overrule a smaller observed engine ceiling, and a
  # resource's global admission ceiling bounds the work that can overlap.
  # Local node grants are allocations, not engine throughput. A Dispatch
  # limit alone does not establish an otherwise unknown engine concurrency.
  defp effective_parallel(engine, declared, dispatch) do
    case Enum.filter([engine, declared], &positive/1) do
      [] -> nil
      capacities -> Enum.min(capacities ++ Enum.filter([dispatch], &positive/1))
    end
  end

  @doc "Records a head change caused by the pin step, after cooldown filtering."
  @spec record_pin(map(), [map()]) :: map()
  def record_pin(%{candidates: []} = decision, _previous_candidates), do: decision
  def record_pin(decision, []), do: decision

  def record_pin(decision, [previous_head | _]) do
    case Map.get(decision.feature_values, :replica_placement) do
      %{"mode" => "enforce", "ranked" => [_ | _]} = record ->
        updated = Map.put(record, "pin_overrode", hd(decision.candidates) != previous_head)

        %{
          decision
          | feature_values: Map.put(decision.feature_values, :replica_placement, updated)
        }

      _ ->
        decision
    end
  end
end
