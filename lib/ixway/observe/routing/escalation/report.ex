defmodule Ixway.Observe.Routing.Escalation.Report do
  @moduledoc """
  Bounded answer-grain evidence, separate from routing replay agreement.

  Independent labels are versioned adequate/escalate/unknown evidence,
  never the judge's own verdict or a session `delivered` proxy. Timing compares
  judgment completion to the next request's arrival, not its completion. For
  offline judgments this reports hypothetical readiness using measured judge
  latency after answer completion; queue/derivation delay is not included.
  `between_turns` is retained as the timing-opportunity compatibility field;
  `timing_opportunity` names that estimate explicitly. `dispatch_consumption`
  instead joins actual later decisions to the exact judgment evidence and
  settled target. It cannot infer peer publication latency from arrival times.
  All judgment counts are scoped to the selected generation and source.
  """
  import Ecto.Query
  alias Ixway.Observe.RequestRecord
  alias Ixway.Observe.Routing.Escalation.{Consumption, Costs, Judgment, Labels, Quality, Verdict}
  alias Ixway.Repo

  @call_states ["pending", "error"] ++ Verdict.values()

  @doc "Assembles bounded answer-level evidence for one routing intent."
  @spec run(String.t(), keyword()) :: map()
  def run(intent, opts \\ []) do
    limit = Keyword.get(opts, :limit, 1_000)
    source = Keyword.get(opts, :source, "offline")

    unless source in ["offline", "live"] and is_integer(limit) and limit in 1..10_000,
      do: raise(ArgumentError, "invalid report source or limit")

    observed = load_rows(intent, source, limit, opts)
    rows = Enum.take(observed, limit)
    report(intent, source, limit, observed, rows, opts)
  end

  defp load_rows(intent, source, limit, opts) do
    query =
      from j in Judgment,
        left_join: r in RequestRecord,
        on: r.id == j.request_id,
        where: j.intent == ^intent and j.source == ^source,
        order_by: [desc: j.inserted_at, desc: j.id],
        limit: ^(limit + 1),
        select:
          {j, r.completed_at,
           fragment(
             "(SELECT min(n.requested_at) FROM gateway_requests n WHERE n.session_id = ? AND n.virtual_key_id IS NOT DISTINCT FROM ? AND n.requested_at > ? AND (?::timestamp IS NULL OR n.requested_at <= ?))",
             r.session_id,
             r.virtual_key_id,
             r.requested_at,
             type(^opts[:until], :utc_datetime_usec),
             type(^opts[:until], :utc_datetime_usec)
           )}

    query =
      if opts[:generation],
        do: from([j, _r] in query, where: j.generation == ^opts[:generation]),
        else: query

    query =
      if opts[:since],
        do: from([j, _r] in query, where: j.inserted_at >= ^opts[:since]),
        else: query

    query =
      if opts[:judgment_until],
        do: from([j, _r] in query, where: j.inserted_at <= ^opts[:judgment_until]),
        else: query

    query =
      if ids = opts[:request_ids],
        do: from([j, _r] in query, where: j.request_id in ^ids),
        else: query

    Repo.all(query)
  end

  defp report(intent, source, limit, observed, rows, opts) do
    judgments = Enum.map(rows, &elem(&1, 0))

    calls =
      Enum.filter(
        judgments,
        &(&1.verdict in @call_states)
      )

    labels = Labels.normalize!(Keyword.get(opts, :labels, %{}))
    source_ids = Enum.map(judgments, & &1.request_id)
    source_requests = Repo.all(from r in RequestRecord, where: r.id in ^source_ids)
    label_ids = Map.keys(labels.entries)
    label_sources = Repo.all(from r in RequestRecord, where: r.id in ^label_ids)
    consumption = Consumption.run(judgments, source_requests, opts)

    consumed_ids =
      consumption.judgments |> Enum.flat_map(& &1.consumed_request_ids) |> Enum.uniq()

    consumed_requests = Repo.all(from r in RequestRecord, where: r.id in ^consumed_ids)
    selected_ids = Enum.uniq(source_ids)
    judge_costs = Costs.judges(calls, source_requests)
    opportunity = Enum.frequencies_by(rows, &timing(&1, source))

    %{
      intent: intent,
      source: source,
      limit: limit,
      sampled: length(rows),
      sessions:
        source_requests
        |> Enum.map(&{&1.virtual_key_id, &1.session_id})
        |> Enum.uniq()
        |> length(),
      coverage: %{
        truncated: length(observed) > limit,
        requested_cohort: if(opts[:request_ids], do: length(opts[:request_ids])),
        cohort_without_selected_judgment:
          if(opts[:request_ids], do: opts[:request_ids] -- selected_ids),
        source_requests_unavailable: selected_ids -- Enum.map(source_requests, & &1.id),
        selected_request_ids: selected_ids,
        cohort_digest:
          selected_ids
          |> Enum.sort()
          |> Jason.encode!()
          |> then(&:crypto.hash(:sha256, &1))
          |> Base.encode16(case: :lower),
        judgment_inserted_at_since: opts[:since],
        judgment_inserted_at_until: opts[:judgment_until],
        observed_requested_at_until: opts[:until],
        readiness: :insufficient_evidence
      },
      generations: judgments |> Enum.map(& &1.generation) |> Enum.uniq(),
      verdicts: Enum.frequencies_by(judgments, & &1.verdict),
      exclusions:
        judgments |> Enum.filter(&(&1.verdict == "excluded")) |> Enum.frequencies_by(& &1.reason),
      judge_cost: legacy_judge_cost(calls, judge_costs),
      cost_details: %{
        judges: judge_costs,
        source_models:
          source_requests |> Costs.requests() |> Map.put(:scope, :selected_source_requests_only),
        consumed_models:
          consumed_requests
          |> Costs.requests()
          |> Map.put(:scope, :bounded_observed_consumed_requests_only),
        hypothetical_capable: Costs.hypothetical(source_requests, opts[:candidate]),
        overlapping_sections_must_not_be_added: true,
        actual_isolated_run_spend_usd: nil,
        limitation: :not_an_isolated_comparative_execution
      },
      judge_latency_ms: latency(calls),
      quality:
        quality(judgments, labels, Enum.uniq_by(source_requests ++ label_sources, & &1.id)),
      between_turns: opportunity,
      timing_opportunity: opportunity,
      dispatch_consumption: consumption
    }
  end

  # Preserve the legacy per-reference total (including duplicate references),
  # while cost_details deduplicates real ledger requests and reports completeness.
  defp legacy_judge_cost(calls, details) do
    costs = Map.new(details.requests, &{&1.request_id, &1.observed.usd})
    amounts = calls |> Enum.map(&costs[&1.judge_request_id]) |> Enum.reject(&is_nil/1)
    unpriced = length(calls) - length(amounts)

    %{
      rows: length(calls),
      priced: length(amounts),
      unpriced: unpriced,
      usd: if(unpriced == 0, do: Enum.reduce(amounts, Decimal.new(0), &Decimal.add/2))
    }
  end

  @doc "Independent-label agreement with explicit unknown and unlabeled denominators."
  @spec quality([map()], map(), [map()]) :: map()
  def quality(rows, labels, sources \\ []), do: Quality.run(rows, labels, sources)

  defp latency(rows) do
    sorted = rows |> Enum.map(& &1.latency_ms) |> Enum.reject(&is_nil/1) |> Enum.sort()

    case sorted do
      [] ->
        %{measured: 0, p50: nil, p95: nil}

      _ ->
        %{
          measured: length(sorted),
          p50: Enum.at(sorted, div(length(sorted), 2)),
          p95: Enum.at(sorted, max(ceil(length(sorted) * 0.95) - 1, 0))
        }
    end
  end

  defp timing({%{verdict: verdict}, _completed, _next}, _source)
       when verdict in ["excluded", "pending"], do: :not_judged

  defp timing({_j, _completed, nil}, _source), do: :no_next_request

  defp timing({j, completed, next}, source) do
    ready_at =
      if source == "live",
        do: j.judged_at,
        else:
          if(completed && j.latency_ms, do: DateTime.add(completed, j.latency_ms, :millisecond))

    next =
      case next do
        %NaiveDateTime{} -> DateTime.from_naive!(next, "Etc/UTC")
        value -> value
      end

    cond do
      is_nil(ready_at) -> :unmeasured
      DateTime.compare(ready_at, next) == :lt -> :ready_before_next
      true -> :next_arrived_first
    end
  end
end
