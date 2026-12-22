defmodule Ixway.Fleet.PlacementExplanation do
  @moduledoc """
  Operator explanations of recorded replica-placement decisions.

  `explain/2` and `summarize/1` read the evidence saved at resolution, never
  today's Registry, engine state or model declarations. Unknown fields and
  older decisions stay unknown. A relayed attempt means bytes were served;
  neither a selected target nor a prediction proves successful completion.

  `recent/1` is an off-path, metadata-only dashboard read: at most 100 routed
  settlements from the last fifteen minutes, with a two-second query timeout.
  Summaries describe that bounded sample, not all fleet traffic. A different
  proposed head in shadow is a proposal, not measured latency or savings.
  Prompt bodies, captures and arbitrary error details are never projected.
  """
  import Ecto.Query

  alias Ixway.Observe.RequestRecord
  alias Ixway.Repo

  @limit 100
  @details_limit 24

  @doc "Recent recorded decisions and their bounded sample summary."
  @spec recent(DateTime.t()) :: map()
  def recent(now \\ DateTime.utc_now()) do
    since = DateTime.add(now, -15 * 60, :second)

    rows =
      Repo.all(
        from(r in RequestRecord,
          where:
            r.requested_at >= ^since and r.requested_at <= ^now and
              not is_nil(r.routing_decision),
          order_by: [desc: r.requested_at, desc: r.id],
          limit: @limit,
          select: %{
            id: r.id,
            requested_at: r.requested_at,
            status: r.status,
            interrupted: r.interrupted,
            upstream_started_at: r.upstream_started_at,
            first_byte_at: r.first_byte_at,
            routing_decision: r.routing_decision
          }
        ),
        timeout: 2_000
      )

    %{
      rows: Enum.map(rows, &project_row/1),
      summary: summarize(Enum.map(rows, & &1.routing_decision)),
      sampled_at: now,
      since: since,
      limit: @limit
    }
  end

  defp project_row(row) do
    row
    |> Map.delete(:routing_decision)
    |> Map.put(:ttft_ms, elapsed_ms(row.requested_at, row.first_byte_at))
    |> Map.put(:upstream_ttft_ms, elapsed_ms(row.upstream_started_at, row.first_byte_at))
    |> Map.put(:explanation, explain(row.routing_decision, row.requested_at))
  end

  defp elapsed_ms(%DateTime{} = start, %DateTime{} = finish) do
    case DateTime.diff(finish, start, :microsecond) do
      elapsed when elapsed >= 0 -> elapsed / 1_000
      _ -> nil
    end
  end

  defp elapsed_ms(_, _), do: nil

  @doc "Explain recorded evidence without consulting current serving state."
  @spec explain(term(), DateTime.t() | nil) :: map()
  def explain(decision, at \\ nil) do
    placement =
      decision |> field(:feature_values) |> field(:replica_placement) |> placement_record()

    groups = placement |> field(:groups) |> bounded_list()
    states = decision |> field(:candidate_states) |> bounded_list()
    attempts = decision |> field(:attempts) |> bounded_list()
    relayed = Enum.find(attempts, &(outcome_kind(field(&1, :outcome)) == "relayed"))
    selected = target(field(decision, :selected))
    proposed = placement |> field(:ranked) |> first_target()
    declared = placement |> field(:declared) |> first_target()

    facts =
      Enum.flat_map(groups, &(field(&1, :facts) |> bounded_list())) |> Enum.take(@details_limit)

    reasons = placement_reasons(placement, groups, facts)
    delivered = target(field(relayed, :target))
    pin = field(placement, :pin_overrode) == true
    pin_record = decision |> field(:feature_values) |> field(:intent_pin)

    %{
      recorded: is_map(placement),
      mode: mode(placement),
      intent: display_text(field(decision, :intent)),
      headline: headline(placement, declared, proposed, pin),
      selected: selected,
      relayed: delivered,
      relay_label: relay_label(delivered, selected),
      declared: declared,
      proposed: proposed,
      changed: changed?(declared, proposed),
      comparable: not is_nil(declared) and not is_nil(proposed),
      pin_overrode: pin,
      pin_target: target(field(pin_record, :target)),
      local_first: field(placement, :local_first) == true,
      declined: reasons != [],
      reasons: Enum.map(reasons, &reason_label/1),
      constraints: constraints(decision),
      attempts: Enum.map(attempts, &attempt(&1, states)),
      exclusions: decision |> field(:excluded) |> bounded_list() |> Enum.map(&exclusion/1),
      groups: Enum.map(groups, &group_identity/1),
      facts: Enum.map(facts, &fact(&1, states, at)),
      next_steps: next_steps(reasons, attempts, pin),
      cloud_fallback: cloud_fallback?(attempts, states, delivered)
    }
  end

  defp group_identity(group) do
    %{
      replica_group: display_text(field(group, :replica_group)),
      model: display_text(field(group, :model)),
      deployment_revision: display_text(field(group, :deployment_revision))
    }
  end

  @doc "Count proposals and declines in at most 100 recorded decisions."
  @spec summarize(term()) :: map()
  def summarize(decisions) do
    explanations = decisions |> list() |> Enum.take(@limit) |> Enum.map(&explain/1)
    shadow = Enum.filter(explanations, &(&1.mode == "shadow"))

    %{
      sampled: length(explanations),
      recorded: Enum.count(explanations, & &1.recorded),
      shadow: length(shadow),
      shadow_comparable: Enum.count(shadow, & &1.comparable),
      shadow_changed: Enum.count(shadow, & &1.changed),
      enforced: Enum.count(explanations, &(&1.mode == "enforce")),
      declined: Enum.count(explanations, &(&1.recorded and &1.declined)),
      pin_overrides: Enum.count(explanations, & &1.pin_overrode),
      cloud_fallbacks: Enum.count(explanations, & &1.cloud_fallback)
    }
  end

  defp headline(nil, _declared, _proposed, _pin),
    do: "Replica placement was off or was not recorded on this older decision."

  defp headline(_placement, _declared, _proposed, true),
    do: "The session pin took precedence over the placement proposal."

  defp headline(_placement, nil, _proposed, false),
    do: "Placement was recorded without a complete before-placement order."

  defp headline(_placement, _declared, nil, false),
    do: "Placement was recorded without a complete proposed order."

  defp headline(placement, declared, proposed, false) do
    case {mode(placement), field(placement, :fallback), changed?(declared, proposed)} do
      {_, "no_equivalent_replica_group", _} ->
        "No reviewed equivalent replica group was available for performance ranking."

      {"shadow", _, true} ->
        "Shadow placement proposed a different first target; the proposal was not enforced."

      {"shadow", _, false} ->
        "Shadow placement kept the first target in the pre-placement order."

      {"enforce", _, true} ->
        "Enforced placement reordered eligible targets before admission and fallback."

      {"enforce", _, false} ->
        "Placement retained the first target in the pre-placement order."

      _ ->
        "A placement record exists, but its mode or order is incomplete."
    end
  end

  defp relay_label(nil, nil), do: "No relayed attempt or selected target was recorded."

  defp relay_label(nil, selected),
    do: "Last selected target: #{selected.label}; no relay was recorded."

  defp relay_label(relayed, _selected), do: "Relayed via #{relayed.label}."

  defp mode(placement) do
    case text(field(placement, :mode)) do
      value when value in ["shadow", "enforce"] -> value
      _ -> "unrecorded"
    end
  end

  defp placement_reasons(placement, groups, facts) do
    ([field(placement, :fallback)] ++
       Enum.map(groups, &field(&1, :fallback)) ++
       Enum.map(facts, &field(&1, :fallback)))
    |> Enum.map(&text/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.take(@details_limit)
  end

  defp reason_label("no_equivalent_replica_group"),
    do:
      "No equivalent replicas with matching reviewed model, artifact, quantization, context and deployment identities."

  defp reason_label(reason)
       when reason in ["incomplete_work_or_performance", "unknown_work_or_performance"],
       do:
         "At least one replica had incomplete performance or active-work evidence; its group retained its original order."

  defp reason_label("backend_removed"), do: "A candidate deployment was no longer configured."

  defp reason_label("calibration_expired"),
    do: "Imported performance measurements had expired at this decision."

  defp reason_label("calibration_deployment_changed"),
    do: "The deployment identity changed after performance measurements were imported."

  defp reason_label("calibration_profile_changed"),
    do: "The performance profile or its source changed after calibration."

  defp reason_label("calibration_incomplete_coverage"),
    do: "Imported measurements did not cover the required workload strata."

  defp reason_label("calibration_invalid_evidence"),
    do: "Imported performance evidence was invalid and could not authorize placement."

  defp reason_label("calibration_future_measurement"),
    do: "Performance evidence contained a measurement later than the decision clock."

  defp reason_label(_), do: "The record carries an additional placement decline reason."

  defp constraints(decision) do
    constraints = field(decision, :constraints)

    [
      constraint(:residency, field(constraints, :residency)),
      constraint(:capability, field(constraints, :capability)),
      constraint(:slo_ms, field(constraints, :slo_ms)),
      constraint(:max_cost_per_mtok, field(constraints, :max_cost_per_mtok))
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp constraint(:residency, value) when value in [:local_only, "local_only"],
    do: "Local-only residency: cloud is ineligible."

  defp constraint(:capability, value) do
    if text(value) in ~w(frontier standard light),
      do: "Reviewed model floor: #{text(value)}.",
      else: nil
  end

  defp constraint(:slo_ms, value) when is_number(value) and value > 0,
    do: "Recorded first-byte target: #{value} ms."

  defp constraint(:max_cost_per_mtok, value) when is_number(value) and value >= 0,
    do: "Recorded token-price ceiling: $#{value} per million tokens."

  defp constraint(_, _), do: nil

  defp fact(record, states, at) do
    target = target(field(record, :target))
    state = state_for(states, target)
    capacity = field(record, :engine_capacity) || field(state, :engine_capacity)
    work = field(record, :gateway_work)
    dispatch = field(record, :dispatch)

    %{
      target: target,
      resource: display_text(field(record, :capacity_key)),
      profile_source: profile_source(field(record, :profile_source)),
      calibration: calibration_fact(field(record, :calibration)),
      predicted_ms: number(field(record, :predicted_ttft_ms)),
      prefill_tps: number(field(record, :prefill_tps)),
      decode_tps: number(field(record, :decode_tps)),
      load_ms: number(field(record, :load_ms)),
      warm: warmth(field(record, :warm)),
      telemetry: telemetry_label(text(field(capacity, :status))),
      observation_age_ms: observation_age(capacity, at),
      engine_queue: number(field(capacity, :queued_requests)),
      engine_running: number(field(capacity, :running_requests)),
      gateway_queue: number(field(dispatch, :queued)),
      resource_inflight: number(field(record, :resource_total_inflight)),
      effective_parallelism: number(field(record, :effective_parallelism)),
      global_limit: number(field(record, :dispatch_global_limit)),
      per_node_limit: number(field(record, :dispatch_per_node_limit)),
      work_complete: field(work, :complete) == true,
      scope: workload_scope(field(record, :engine_workload_scope)),
      limits: fact_limits(record, capacity, work, dispatch)
    }
  end

  defp calibration_fact(calibration) do
    %{
      label: calibration_label(text(field(calibration, :reason))),
      samples: number(field(calibration, :sample_count)),
      expires_at: timestamp(field(calibration, :expires_at)),
      coverage_warnings: calibration |> field(:warnings) |> bounded_list() |> length()
    }
  end

  defp calibration_label("matching_evidence"), do: "Current imported evidence at decision"

  defp calibration_label("manual_declaration"),
    do: "Manual declaration; measurements not verified"

  defp calibration_label("expired"), do: "Expired at decision"
  defp calibration_label("deployment_changed"), do: "Deployment drift at decision"
  defp calibration_label("profile_changed"), do: "Performance profile drift at decision"
  defp calibration_label("invalid_evidence"), do: "Invalid imported evidence"
  defp calibration_label("future_measurement"), do: "Measurement clock was ahead of decision"
  defp calibration_label(_), do: "Calibration evidence not recorded or unknown"

  defp profile_source(value)
       when value in [
              :operator_imported_engine_measurements,
              "operator_imported_engine_measurements"
            ],
       do: "Operator-imported engine measurements"

  defp profile_source(value)
       when value in [:operator_declared_performance, "operator_declared_performance"],
       do: "Operator-declared performance"

  defp profile_source(_), do: "Performance provenance not recorded"

  defp timestamp(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> DateTime.to_iso8601(at)
      _ -> nil
    end
  end

  defp timestamp(_), do: nil

  defp fact_limits(record, capacity, work, dispatch) do
    [
      missing_rates(record),
      telemetry_limit(capacity),
      work_limit(work),
      peer_limit(record),
      queue_limit(capacity, dispatch),
      external_work_limit(record),
      performance_limit(record),
      shared_resource_limit(record)
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp shared_resource_limit(record) do
    resource = number(field(record, :resource_total_inflight))
    target = number(field(record, :total_inflight))

    if is_number(resource) and is_number(target) and resource > target,
      do: "Other deployments shared this resource; their work could not be sized for this model.",
      else: nil
  end

  defp missing_rates(record) do
    if is_nil(number(field(record, :prefill_tps))) or is_nil(number(field(record, :decode_tps))),
      do: "A declared prefill or decode rate is missing.",
      else: nil
  end

  defp telemetry_limit(capacity) do
    if text(field(capacity, :status)) in ["ok", "disabled"],
      do: nil,
      else: "Usable engine telemetry was unavailable at this decision."
  end

  defp work_limit(work) do
    if field(work, :complete) != true,
      do: "Gateway work lacked complete input and remaining-output bounds.",
      else: nil
  end

  defp peer_limit(record) do
    if (number(field(record, :remote_inflight)) || 0) > 0 or
         (number(field(record, :resource_remote_inflight)) || 0) > 0,
       do: "Connected-peer work had unknown remaining sizes.",
       else: nil
  end

  defp queue_limit(capacity, dispatch) do
    if (number(field(dispatch, :queued)) || 0) > 0 or
         ((number(field(capacity, :queued_requests)) || 0) > 0 and
            is_nil(number(field(capacity, :waiting_uncached_tokens)))),
       do: "Queued work could not be completely sized for placement.",
       else: nil
  end

  defp external_work_limit(record) do
    if text(field(record, :external_work_accounting)) == "unknown_external_work",
      do:
        "Shared-engine external work was not observed; do not assert gateway-only unless all resource traffic enters Ixway.",
      else: nil
  end

  defp performance_limit(record) do
    cond do
      is_nil(number(field(record, :effective_parallelism))) ->
        "Effective engine parallelism was unknown."

      field(record, :warm) != true and is_nil(number(field(record, :load_ms))) ->
        "Cold-load time was unknown for a model not confirmed loaded."

      true ->
        nil
    end
  end

  defp attempt(record, states) do
    target = target(field(record, :target))
    kind = outcome_kind(field(record, :outcome))

    %{
      target: target,
      kind: kind,
      label: attempt_label(kind),
      detail: attempt_detail(field(record, :outcome)),
      location: location(state_for(states, target))
    }
  end

  defp attempt_detail(outcome) do
    case {outcome_kind(outcome), text(field(outcome, :reason))} do
      {"capacity", "queue_full"} ->
        "The resource wait queue was full."

      {"capacity", "queue_timeout"} ->
        "No resource permit became available before the wait expired."

      {"capacity", "deployment_changed"} ->
        "The deployment changed while this request waited."

      {"capacity", "authorization_changed"} ->
        "Current key, intent or budget authority changed before dispatch."

      {"capacity", "request_deadline"} ->
        "The remaining request deadline expired before dispatch."

      {"capacity", "stale_quote"} ->
        "The admitted pricing quote was no longer current."

      _ ->
        nil
    end
  end

  defp attempt_label("relayed"), do: "Response relayed"
  defp attempt_label("diverted"), do: "Declared capacity was saturated"
  defp attempt_label("diverted_slo"), do: "Predicted wait exceeded the latency target"
  defp attempt_label("engine_pressure"), do: "Fresh engine pressure triggered diversion"
  defp attempt_label("capacity"), do: "A hard capacity reservation was unavailable"
  defp attempt_label("saturated"), do: "Upstream reported saturation"
  defp attempt_label("upstream_error"), do: "Upstream returned an error"
  defp attempt_label("connect_error"), do: "Connection failed before relay"
  defp attempt_label("build_error"), do: "Request construction failed before upstream"
  defp attempt_label("skipped"), do: "Candidate failed a dispatch-time check"
  defp attempt_label("incapable"), do: "A required model capability was unavailable"
  defp attempt_label(_), do: "Other or older recorded outcome; inspect the request for detail"

  defp exclusion(record) do
    %{
      target: target(field(record, :target)),
      label: exclusion_label(text(field(record, :reason)))
    }
  end

  defp exclusion_label("capability_class"), do: "Below the reviewed model-quality floor"
  defp exclusion_label("missing_capability"), do: "Missing a required model capability"
  defp exclusion_label("residency_local_only"), do: "Outside the allowed execution location"
  defp exclusion_label("cost_ceiling"), do: "Outside the configured token-price ceiling"
  defp exclusion_label("deployment_unavailable"), do: "Deployment was draining or disabled"
  defp exclusion_label("context_limit"), do: "Request exceeded the declared context ceiling"
  defp exclusion_label("model_envelope"), do: "Outside the project's model list"
  defp exclusion_label("key_not_allowed"), do: "Its Codex account does not allow this key"
  defp exclusion_label("model_not_allowed"), do: "Its Codex account does not allow this model"
  defp exclusion_label(_), do: "Excluded by a recorded eligibility constraint"

  defp next_steps(reasons, attempts, pin) do
    steps =
      Enum.map(reasons, &reason_action/1) ++
        Enum.flat_map(attempts, &attempt_actions/1) ++
        if(pin,
          do: [
            {"Review session-pin policy before expecting per-turn rebalancing.",
             "/configure/routing#routing-profile-setup"}
          ],
          else: []
        )

    steps |> Enum.uniq() |> Enum.take(6)
  end

  defp reason_action("no_equivalent_replica_group"),
    do:
      {"Review replica groups and matching artifact, quantization, context and deployment revisions in Fleet.",
       "/fleet"}

  defp reason_action(reason)
       when reason in ["incomplete_work_or_performance", "unknown_work_or_performance"],
       do:
         {"Review deployment performance profiles and the recorded telemetry/work limits below.",
          "/fleet"}

  defp reason_action(reason)
       when reason in ~w(calibration_expired calibration_deployment_changed calibration_profile_changed calibration_incomplete_coverage calibration_invalid_evidence calibration_future_measurement calibration_outside_envelope calibration_workload_unknown),
       do:
         {"Import fresh measurements matching the current deployment and performance profile; cover the required workload strata before enabling placement.",
          "/fleet"}

  defp reason_action(_),
    do: {"Inspect the saved routing decision before changing placement policy.", "/routing"}

  defp attempt_actions(record) do
    if outcome_kind(field(record, :outcome)) in ~w(diverted diverted_slo engine_pressure capacity saturated),
      do: [
        {"Review shared-resource admission, latency targets and cloud fallback policy.",
         "/configure/routing#routing-profile-setup"}
      ],
      else: []
  end

  defp cloud_fallback?(attempts, states, %{backend: _} = delivered) do
    preceding = Enum.take_while(attempts, &(outcome_kind(field(&1, :outcome)) != "relayed"))

    location(state_for(states, delivered)) == "cloud" and
      Enum.any?(preceding, fn record ->
        candidate = target(field(record, :target))

        location(state_for(states, candidate)) == "local" and
          outcome_kind(field(record, :outcome)) != "relayed"
      end)
  end

  defp cloud_fallback?(_attempts, _states, _delivered), do: false

  defp state_for(_states, nil), do: nil

  defp state_for(states, target),
    do: Enum.find(states, &(target(&1) == target))

  defp location(state) do
    case {text(field(state, :location)), text(field(state, :engine))} do
      {"local", _} -> "local"
      {"cloud", _} -> "cloud"
      {_, "cloud"} -> "cloud"
      _ -> "unknown"
    end
  end

  defp observation_age(capacity, %DateTime{} = at) do
    with value when is_binary(value) <- field(capacity, :observed_at),
         {:ok, observed, _} <- DateTime.from_iso8601(value),
         age when age >= 0 <- DateTime.diff(at, observed, :millisecond) do
      age
    else
      _ -> nil
    end
  end

  defp observation_age(_capacity, _at), do: nil
  defp telemetry_label("ok"), do: "Usable at decision"
  defp telemetry_label("disabled"), do: "Polling disabled; gateway estimates only"
  defp telemetry_label("stale"), do: "Stale at decision"
  defp telemetry_label("poll_failed"), do: "Polling failed at decision"

  defp telemetry_label("revision_mismatch"),
    do: "Observation belonged to another deployment revision"

  defp telemetry_label(_), do: "Not observed or unavailable"

  defp workload_scope(value) when value in [:gateway_only, "gateway_only"],
    do: "Operator asserted gateway-only resource"

  defp workload_scope(_), do: "Shared resource; direct engine traffic may exist"
  defp warmth(true), do: "Loaded"
  defp warmth(false), do: "Not loaded"
  defp warmth(_), do: "Unknown"

  defp first_target(values), do: values |> list() |> List.first() |> target()
  defp changed?(nil, _), do: false
  defp changed?(_, nil), do: false
  defp changed?(declared, proposed), do: declared != proposed

  defp target(value) when is_map(value) do
    with backend when is_binary(backend) and backend != "" <- field(value, :backend),
         model when is_binary(model) and model != "" <- field(value, :model) do
      %{backend: backend, model: model, label: "#{trim_text(backend)}/#{trim_text(model)}"}
    else
      _ -> nil
    end
  end

  defp target(_), do: nil
  defp outcome_kind(value) when is_map(value), do: value |> field(:kind) |> text()
  defp outcome_kind(value), do: text(value)
  defp number(value) when is_number(value) and value >= 0, do: value
  defp number(_), do: nil
  defp text(value) when is_binary(value), do: value
  defp text(value) when is_atom(value) and not is_nil(value), do: Atom.to_string(value)
  defp text(_), do: nil
  defp display_text(value), do: value |> text() |> trim_text()
  defp trim_text(value) when is_binary(value), do: String.slice(value, 0, 160)
  defp trim_text(_), do: nil
  defp field(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp field(_, _), do: nil
  defp bounded_list(value), do: value |> list() |> Enum.take(@details_limit)
  defp placement_record(value) when is_map(value), do: value
  defp placement_record(_), do: nil
  defp list(value) when is_list(value), do: value
  defp list(_), do: []
end
