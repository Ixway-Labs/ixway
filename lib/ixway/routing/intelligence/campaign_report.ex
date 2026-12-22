defmodule Ixway.Routing.Intelligence.CampaignReport do
  @moduledoc "Bounded campaign coverage, critical-path timing and independent outcome economics."
  import Ecto.Query
  alias Ixway.Execution.Outcome, as: ExecutionOutcome
  alias Ixway.Observe.{RequestRecord, RoutingFeedback}
  alias Ixway.Repo
  alias Ixway.Routing.Intelligence.{Campaign, Config, Judgment, Outcome, Statistics}
  @limit 5_000

  @doc "Summarizes campaign coverage, timing, outcomes and guardrails for its configured observation window."
  @spec run(Campaign.t()) :: map()
  def run(campaign) do
    since = DateTime.add(DateTime.utc_now(), -campaign.config["window_hours"] * 3_600, :second)

    rows =
      Repo.all(
        from r in RequestRecord,
          where:
            fragment(
              "?->'feature_values'->'system_one_observer'->>'campaign_id'",
              r.routing_decision
            ) == ^campaign.id,
          where: r.requested_at >= ^since,
          order_by: [desc: r.requested_at],
          limit: @limit + 1
      )

    truncated = length(rows) > @limit
    rows = Enum.take(rows, @limit)
    ids = Enum.map(rows, & &1.id)

    judgments =
      Repo.all(
        from j in Judgment,
          where: j.campaign_id == ^campaign.id and j.request_id in ^ids and j.source == "live"
      )

    ledger_ids = Enum.map(judgments, & &1.judge_request_id) |> Enum.reject(&is_nil/1)

    ledger =
      Repo.all(from r in RequestRecord, where: r.id in ^ledger_ids) |> Map.new(&{&1.id, &1})

    unit_keys =
      Enum.map(rows, &(unit(&1, campaign.config["unit_kind"]) |> elem(1)))
      |> Enum.reject(&is_nil/1)

    outcomes =
      Repo.all(
        from o in Outcome,
          where: o.campaign_id == ^campaign.id and o.unit_key in ^unit_keys,
          limit: @limit + 1
      )

    executions = execution_outcomes(rows, campaign)
    truncated = truncated or length(outcomes) > @limit or length(executions) > @limit
    boundaries = boundary_sessions(campaign, rows, since)

    arms =
      Map.new(~w(shadow control treatment ineligible), fn arm ->
        selected = Enum.filter(rows, &(record(&1)["arm"] == arm))
        {arm, summarize(selected, judgments, ledger, outcomes, executions, campaign, boundaries)}
      end)

    total = max(intent_requests(campaign, since), length(rows))
    unobserved = max(total - length(rows), 0)
    promotion = promotion(arms, campaign.config, truncated, unobserved)

    %{
      campaign_id: campaign.id,
      since: since,
      truncated: truncated,
      limit: @limit,
      requests: length(rows),
      intent_requests: total,
      unobserved_requests: unobserved,
      arms: arms,
      promotion: promotion,
      funnel:
        Map.merge(funnel(rows, judgments), %{
          all: total,
          observed: length(rows),
          unobserved: unobserved
        }),
      timing: timing(rows, judgments),
      recent: Enum.take(Enum.map(rows, &inspect_request(&1, judgments)), 50),
      guardrail_stop: guardrail(arms, campaign.config, truncated),
      feedback: feedback(rows),
      interpretation:
        "Session-assigned trial. Control judge calls are disclosed measurement overhead; the deployment comparison uses control upstream cost versus treatment upstream plus judge cost. Unknown costs and outcomes block promotion. Task and session outcomes remain distinct."
    }
  end

  @doc "Extracts the observer evidence stored with a routing decision."
  @spec record(map()) :: map()
  def record(request),
    do: get_in(request.routing_decision || %{}, ["feature_values", "system_one_observer"]) || %{}

  @doc "Resolves the session, task or trace key used to compare campaign outcomes."
  @spec unit(map(), String.t()) :: {String.t(), String.t() | nil}
  def unit(request, "session") do
    key =
      if is_binary(request.session_id),
        do: Config.fingerprint({request.virtual_key_id, request.session_id})

    {"session", key}
  end

  def unit(request, "task"), do: {"task", record(request)["task_key"]}

  def unit(request, "trace") do
    key = if request.trace_id, do: Config.fingerprint({request.project_id, request.trace_id})
    {"trace", key}
  end

  @doc "Records independently supplied outcome evidence for the actor and campaign."
  @spec record_outcome(map(), binary() | nil) :: tuple()
  def record_outcome(params, actor) do
    with {:ok, cid} <- Ecto.UUID.cast(params["campaign_id"]),
         {:ok, rid} <- Ecto.UUID.cast(params["request_id"]),
         %Campaign{} = campaign <- Repo.get(Campaign, cid),
         %RequestRecord{} = request <- Repo.get(RequestRecord, rid),
         true <- record(request)["campaign_id"] == cid,
         {kind, key} when is_binary(key) <- unit(request, campaign.config["unit_kind"]),
         true <- params["outcome"] in ~w(success failure partial),
         true <- params["source"] in ~w(human deterministic),
         ref when is_binary(ref) and byte_size(ref) in 1..512 <- params["evidence_ref"] do
      Repo.insert(%Outcome{
        campaign_id: cid,
        request_id: rid,
        unit_key: key,
        unit_kind: kind,
        outcome: params["outcome"],
        source: params["source"],
        rubric: campaign.config["rubric"],
        evidence_ref: ref,
        actor_id: actor,
        inserted_at: DateTime.utc_now()
      })
    else
      _ -> {:error, :invalid_outcome}
    end
  end

  defp summarize(rows, judgments, ledger, outcomes, executions, campaign, boundaries) do
    ids = MapSet.new(Enum.map(rows, & &1.id))
    calls = Enum.filter(judgments, &MapSet.member?(ids, &1.request_id))
    attempted = Enum.filter(calls, & &1.judge_request_id)
    charges = Enum.map(attempted, &ledger[&1.judge_request_id])

    known =
      Enum.all?(rows ++ charges, &priced?/1) and Enum.all?(calls, &(&1.verdict != "pending"))

    upstream = cost(rows)
    judge = cost(charges)
    groups = Enum.group_by(rows, &unit(&1, campaign.config["unit_kind"]))

    units =
      Enum.map(groups, fn {identity, requests} ->
        summarize_unit(
          identity,
          requests,
          attempted,
          ledger,
          outcomes,
          executions,
          campaign,
          boundaries
        )
      end)

    labeled = Enum.count(units, & &1.outcome)
    successes = Enum.count(units, &(&1.outcome == "success"))

    clusters =
      units
      |> Enum.group_by(& &1.session)
      |> Map.values()
      |> Enum.map(fn group ->
        %{
          cost: Enum.sum(Enum.map(group, & &1.cost)),
          successes: Enum.count(group, &(&1.outcome == "success")),
          labeled: Enum.count(group, & &1.outcome),
          units: length(group)
        }
      end)

    %{
      requests: length(rows),
      units: length(units),
      sessions: length(clusters),
      labeled: labeled,
      successes: successes,
      conflicts: Enum.count(units, & &1.conflict),
      outcome_coverage: ratio(labeled, length(units)),
      success_rate: if(labeled > 0, do: successes / labeled),
      incomplete_units: Enum.count(units, & &1.incomplete),
      time_to_success_ms:
        Statistics.distribution(for u <- units, u.outcome == "success", do: u.duration_ms),
      known_upstream_usd: upstream,
      known_judge_usd: judge,
      known_total_usd: upstream + judge,
      cost_complete: known,
      unpriced_requests: Enum.count(rows, &(not priced?(&1))),
      unpriced_judgments: Enum.count(charges, &(not priced?(&1))),
      pending_judgments: Enum.count(calls, &(&1.verdict == "pending")),
      cost_per_success:
        if(known and labeled == length(units) and successes > 0,
          do: Enum.sum(Enum.map(units, & &1.cost)) / successes
        ),
      intervals: Statistics.cluster_intervals(clusters),
      errors: Enum.count(rows, &(&1.status != "ok")),
      error_rate: ratio(Enum.count(rows, &(&1.status != "ok")), length(rows)),
      duration_ms:
        Statistics.distribution(Enum.map(rows, &elapsed(&1.requested_at, &1.completed_at))),
      ttft_ms:
        Statistics.distribution(Enum.map(rows, &elapsed(&1.requested_at, &1.first_byte_at)))
    }
  end

  defp summarize_unit(
         {kind, key},
         requests,
         attempted,
         ledger,
         outcomes,
         executions,
         campaign,
         boundaries
       ) do
    latest = Enum.max_by(requests, & &1.requested_at, DateTime)
    first = Enum.min_by(requests, & &1.requested_at, DateTime)
    annotations = Enum.filter(outcomes, &(&1.unit_kind == kind and &1.unit_key == key))

    labels =
      Enum.map(annotations, & &1.outcome) ++ execution_labels(requests, executions, campaign)

    unique = Enum.uniq(labels)

    terminal =
      Enum.any?(annotations, &(&1.request_id == latest.id)) or
        execution_terminal?(latest, executions, campaign)

    incomplete =
      MapSet.member?(boundaries, {first.virtual_key_id, first.session_id}) or not terminal

    value = if is_binary(key) and length(unique) == 1 and not incomplete, do: hd(unique)
    request_ids = MapSet.new(Enum.map(requests, & &1.id))

    charges =
      for c <- attempted,
          MapSet.member?(request_ids, c.request_id),
          do: ledger[c.judge_request_id]

    %{
      outcome: value,
      conflict: length(unique) > 1,
      incomplete: incomplete,
      session: Config.fingerprint({first.virtual_key_id, first.session_id}),
      duration_ms: elapsed(first.requested_at, latest.completed_at),
      cost: cost(requests) + if(record(first)["arm"] == "treatment", do: cost(charges), else: 0.0)
    }
  end

  # A bounded report cannot price the missing prefix of a session. The SQL
  # returns only distinct identities, never an unbounded history of bodies.
  defp intent_requests(campaign, since) do
    since = Enum.max_by([since, campaign.inserted_at], & &1, DateTime)

    until =
      if campaign.phase == "stopped", do: campaign.phase_started_at, else: DateTime.utc_now()

    Repo.aggregate(
      from(r in RequestRecord,
        where: fragment("?->>'intent'", r.routing_decision) == ^campaign.intent,
        where: r.requested_at >= ^since and r.requested_at <= ^until
      ),
      :count
    )
  end

  defp boundary_sessions(campaign, rows, since) do
    sessions = Enum.map(rows, & &1.session_id)
    owners = Enum.map(rows, & &1.virtual_key_id) |> Enum.reject(&is_nil/1)

    prior =
      Repo.all(
        from r in RequestRecord,
          where:
            fragment(
              "?->'feature_values'->'system_one_observer'->>'campaign_id'",
              r.routing_decision
            ) == ^campaign.id,
          where: r.requested_at < ^since and r.session_id in ^sessions,
          where: r.virtual_key_id in ^owners or is_nil(r.virtual_key_id),
          limit: @limit + 1,
          distinct: [r.virtual_key_id, r.session_id],
          select: {r.virtual_key_id, r.session_id}
      )

    # A trace spanning independently assigned sessions cannot be treated as
    # one randomized unit. Keep it visible but decline economic qualification.
    mixed =
      rows
      |> Enum.group_by(&unit(&1, campaign.config["unit_kind"]))
      |> Enum.flat_map(fn {_, requests} ->
        identities = Enum.uniq(Enum.map(requests, &{&1.virtual_key_id, &1.session_id}))
        arms = Enum.uniq(Enum.map(requests, &record(&1)["arm"]))
        if length(identities) > 1 or length(arms) > 1, do: identities, else: []
      end)

    prior =
      if length(prior) > @limit,
        do: Enum.map(rows, &{&1.virtual_key_id, &1.session_id}),
        else: prior

    MapSet.new(prior ++ mixed)
  end

  defp promotion(arms, config, truncated, unobserved) do
    c = arms["control"]
    t = arms["treatment"]

    quality =
      if is_number(t.intervals.success_lower) and is_number(c.intervals.success_upper),
        do: t.intervals.success_lower - c.intervals.success_upper

    improvement =
      if is_number(c.intervals.cost_lower) and c.intervals.cost_lower > 0 and
           is_number(t.intervals.cost_upper),
         do: 1 - t.intervals.cost_upper / c.intervals.cost_lower

    checks =
      Map.merge(evidence_checks(c, t, config, truncated), %{
        "observer_coverage" => unobserved == 0,
        "quality" => at_least?(quality, -config["max_quality_loss"]),
        "cost_improvement" => at_least?(improvement, config["min_cost_improvement"]),
        "latency" => within?(t.duration_ms.p95, config["max_p95_ms"]),
        "errors" => t.error_rate <= config["max_error_rate"]
      })

    %{
      allowed: Enum.all?(checks, &elem(&1, 1)),
      checks: checks,
      quality_difference_lower: quality,
      cost_improvement_lower: improvement,
      method:
        "400 deterministic session-cluster bootstrap replicates; 95% marginal percentile intervals. Conservative comparison of opposite interval endpoints."
    }
  end

  defp evidence_checks(c, t, config, truncated) do
    %{
      "complete_window" => not truncated,
      "sample_size" => Enum.all?([c, t], &(&1.sessions >= config["min_units"])),
      "cost_coverage" => Enum.all?([c, t], & &1.cost_complete),
      "outcome_coverage" =>
        Enum.all?([c, t], &(&1.outcome_coverage >= config["min_outcome_coverage"])),
      "complete_economic_outcomes" => Enum.all?([c, t], &(&1.labeled == &1.units)),
      "complete_units" => Enum.all?([c, t], &(&1.incomplete_units == 0)),
      "no_conflicting_labels" => Enum.all?([c, t], &(&1.conflicts == 0))
    }
  end

  defp guardrail(arms, config, truncated) do
    t = arms["treatment"]
    c = arms["control"]

    cond do
      truncated -> "report_window_truncated"
      t.sessions < config["min_units"] -> nil
      t.error_rate > config["max_error_rate"] -> "error_rate"
      exceeds?(t.duration_ms.p95, config["max_p95_ms"]) -> "latency"
      quality_regression?(c, t, config) -> "quality"
      cost_regression?(c, t, config) -> "cost_per_success"
      true -> nil
    end
  end

  defp quality_regression?(c, t, config) do
    c.labeled >= config["min_units"] and t.labeled >= config["min_units"] and
      is_number(t.intervals.success_upper) and is_number(c.intervals.success_lower) and
      t.intervals.success_upper < c.intervals.success_lower - config["max_quality_loss"]
  end

  defp cost_regression?(c, t, config) do
    Enum.all?(evidence_checks(c, t, config, false), &elem(&1, 1)) and
      is_number(t.intervals.cost_lower) and is_number(c.intervals.cost_upper) and
      t.intervals.cost_lower > c.intervals.cost_upper
  end

  defp at_least?(value, floor), do: is_number(value) and value >= floor
  defp within?(value, ceiling), do: is_number(value) and value <= ceiling
  defp exceeds?(value, ceiling), do: is_number(value) and value > ceiling

  defp funnel(rows, judgments) do
    attempted = MapSet.new(for j <- judgments, j.judge_request_id, do: j.request_id)

    %{
      all: length(rows),
      eligible: Enum.count(rows, &(record(&1)["eligible"] == true)),
      evaluated: Enum.count(rows, &MapSet.member?(attempted, &1.id)),
      evidence_available: Enum.count(rows, &(record(&1)["evidence_ids"] not in [nil, []])),
      candidate_decided: Enum.count(rows, &(get_in(record(&1), ["replay", "fallback"]) == nil)),
      applied: Enum.count(rows, &(record(&1)["applied"] == true)),
      dispatch_changed: Enum.count(rows, &(record(&1)["dispatch_changed"] == true)),
      served_changed: Enum.count(rows, &served_changed?/1),
      evidence_consumed:
        rows |> Enum.flat_map(&(record(&1)["evidence_ids"] || [])) |> Enum.uniq() |> length(),
      exclusions:
        Enum.frequencies_by(
          Enum.filter(judgments, &(&1.verdict in ~w(excluded error))),
          & &1.reason
        ),
      fallbacks:
        Enum.frequencies_by(rows, &(get_in(record(&1), ["replay", "fallback"]) || "decided"))
    }
  end

  defp timing(rows, judgments) do
    stages =
      ~w(settlement_delay_ms queue_wait_ms preparation_ms judge_ms persistence_ms source_to_judgment_ms)

    Map.new(stages, fn stage ->
      {stage, Statistics.distribution(Enum.map(judgments, & &1.timings[stage]))}
    end)
    |> Map.merge(
      Map.new(~w(projection_us cache_lookup_us), fn stage ->
        {stage,
         Statistics.distribution(
           Enum.map(rows, &get_in(record(&1), ["replay", "feature_values", stage]))
         )}
      end)
    )
    |> Map.put(
      "system_one_ranking_us",
      Statistics.distribution(Enum.map(rows, &get_in(record(&1), ["replay", "duration_us"])))
    )
    |> Map.put(
      "consumed_evidence_age_ms",
      Statistics.distribution(
        Enum.flat_map(rows, fn row ->
          (get_in(record(row), ["replay", "feature_values", "evidence_age_ms"]) || %{})
          |> Map.values()
        end)
      )
    )
    |> Map.put(
      "routing_us",
      Statistics.distribution(
        Enum.map(rows, &get_in(&1.routing_decision, ["feature_values", "routing_us"]))
      )
    )
    |> Map.put(
      "client_ttft_ms",
      Statistics.distribution(Enum.map(rows, &elapsed(&1.requested_at, &1.first_byte_at)))
    )
    |> Map.put(
      "gateway_added_ms",
      Statistics.distribution(Enum.map(rows, &elapsed(&1.requested_at, &1.upstream_started_at)))
    )
  end

  defp inspect_request(row, judgments) do
    %{
      request_id: row.id,
      arm: record(row)["arm"],
      record: record(row),
      actual: %{backend: row.backend_id, model: row.resolved_model},
      served_changed: served_changed?(row),
      served_recommendation: target?(record(row)["selected"], row),
      judgments:
        for(
          j <- judgments,
          j.request_id == row.id,
          do: %{id: j.id, verdict: j.verdict, reason: j.reason, latency_ms: j.latency_ms}
        )
    }
  end

  defp execution_outcomes(rows, campaign) do
    trace_ids = Enum.map(rows, & &1.trace_id) |> Enum.reject(&is_nil/1)

    Repo.all(
      from o in ExecutionOutcome,
        where: o.trace_id in ^trace_ids and o.name == ^campaign.config["outcome_name"],
        where:
          o.eligible == true and o.source_kind in ["human", "deterministic", "business_system"],
        limit: @limit + 1
    )
  end

  defp execution_labels(rows, outcomes, %{config: %{"unit_kind" => "trace"} = config}) do
    for outcome <- outcomes,
        Enum.any?(
          rows,
          &(&1.project_id == outcome.project_id and &1.trace_id == outcome.trace_id)
        ),
        outcome.rubric_name <> "@" <> outcome.rubric_version == config["rubric"],
        is_boolean(outcome.value_boolean),
        do: if(outcome.value_boolean, do: "success", else: "failure")
  end

  defp execution_labels(_, _, _), do: []

  defp served_changed?(row) do
    record(row)["applied"] == true and is_map(record(row)["incumbent_selected"]) and
      not target?(record(row)["incumbent_selected"], row)
  end

  defp target?(%{"backend" => backend, "model" => model}, row),
    do: backend == row.backend_id and model == row.resolved_model

  defp target?(_, _), do: false

  defp execution_terminal?(row, outcomes, %{config: %{"unit_kind" => "trace"}} = campaign) do
    outcomes =
      Enum.filter(
        outcomes,
        &(DateTime.compare(&1.observed_at, row.completed_at || row.requested_at) != :lt)
      )

    execution_labels([row], outcomes, campaign) != []
  end

  defp execution_terminal?(_, _, _), do: false

  defp feedback(rows) do
    ids = Enum.map(rows, &get_in(&1.routing_decision, ["decision_id"])) |> Enum.reject(&is_nil/1)

    owners =
      MapSet.new(
        Enum.map(rows, &{get_in(&1.routing_decision, ["decision_id"]), &1.virtual_key_id})
      )

    RoutingFeedback.for_decisions(ids, [])
    |> Enum.filter(&MapSet.member?(owners, {&1.decision_id, &1.virtual_key_id}))
    |> Enum.frequencies_by(& &1.outcome)
  end

  defp priced?(nil), do: false
  defp priced?(row), do: not row.unpriced and not is_nil(row.cost_usd)

  defp cost(rows),
    do:
      Enum.reduce(rows, 0.0, fn r, acc ->
        if priced?(r), do: acc + Decimal.to_float(r.cost_usd), else: acc
      end)

  defp ratio(_, 0), do: 0.0
  defp ratio(a, b), do: a / b

  defp elapsed(%DateTime{} = a, %DateTime{} = b),
    do: max(DateTime.diff(b, a, :microsecond) / 1_000, 0)

  defp elapsed(_, _), do: nil
end
