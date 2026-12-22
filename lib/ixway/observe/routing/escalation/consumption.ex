defmodule Ixway.Observe.Routing.Escalation.Consumption do
  @moduledoc """
  Recorded consumption, not timestamp-based opportunity (ADR-0092).

  A replay proves visibility only when its judgment, source answer and generation
  all match. Consumption additionally requires enforced strategy selection and
  the same backend/model in settlement. This cannot measure publication latency
  or prove what would have happened without the latch.
  """
  import Ecto.Query
  alias Ixway.Observe.RequestRecord
  alias Ixway.Repo
  @observation_budget 10_000
  @query_budget 100

  @doc "Bounded subsequent decisions for each selected source request."
  @spec run([map()], [map()], keyword()) :: map()
  def run(judgments, sources, opts \\ []) do
    limit = min(max(Keyword.get(opts, :decision_limit, 100), 1), 1_000)
    sources = Map.new(sources, &{&1.id, &1})

    {budget, query_budget} = budgets!(opts)

    {rows, {remaining, queries_remaining}} =
      observe_judgments(judgments, sources, limit, budget, query_budget, opts)

    %{
      decision_limit_per_judgment: limit,
      observation_budget: budget,
      observation_query_budget: query_budget,
      observation_queries: query_budget - queries_remaining,
      observed_decision_references: budget - remaining,
      requested_at_until: opts[:until],
      scope: :same_key_asserted_session_and_intent_after_source_request,
      counts: Enum.frequencies_by(rows, & &1.status),
      judgments: rows,
      publication_latency_ms: nil,
      limitation: :ledger_consumption_does_not_measure_publication_or_counterfactual_effect
    }
  end

  defp budgets!(opts) do
    budget = Keyword.get(opts, :observation_budget, @observation_budget)
    query_budget = Keyword.get(opts, :observation_query_budget, @query_budget)

    unless is_integer(budget) and budget in 1..@observation_budget,
      do: raise(ArgumentError, "observation_budget must be in 1..10000")

    unless is_integer(query_budget) and query_budget in 1..1_000,
      do: raise(ArgumentError, "observation_query_budget must be in 1..1000")

    {budget, query_budget}
  end

  defp observe_judgments(judgments, sources, limit, budget, query_budget, opts) do
    Enum.map_reduce(judgments, {budget, query_budget}, fn judgment, remaining ->
      observe_judgment(judgment, sources[judgment.request_id], limit, remaining, opts)
    end)
  end

  defp observe_judgment(judgment, source, limit, {remaining, queries_remaining}, opts) do
    allowance = min(limit, remaining)
    query? = eligible_query?(judgment, source, allowance, queries_remaining)
    observed = if query?, do: observe(judgment, source, allowance, opts), else: []
    selected = Enum.take(observed, allowance)

    result =
      summarize(judgment, selected,
        truncated: length(observed) > allowance,
        budget_exhausted:
          allowance == 0 or
            (judgment.source == "live" and not is_nil(source) and queries_remaining == 0),
        source_missing: is_nil(source)
      )

    {result, {remaining - length(selected), queries_remaining - if(query?, do: 1, else: 0)}}
  end

  defp eligible_query?(judgment, source, allowance, queries_remaining),
    do:
      judgment.source == "live" and not is_nil(source) and allowance > 0 and
        queries_remaining > 0

  defp observe(judgment, source, limit, opts) do
    query =
      from r in RequestRecord,
        where: r.session_id == ^source.session_id and r.requested_at > ^source.requested_at,
        where:
          fragment(
            "? IS NOT DISTINCT FROM ?",
            r.virtual_key_id,
            type(^source.virtual_key_id, :binary_id)
          ),
        where: fragment("?->>'intent' = ?", r.routing_decision, ^judgment.intent),
        order_by: [asc: r.requested_at, asc: r.id],
        limit: ^(limit + 1)

    query =
      if opts[:until], do: from(r in query, where: r.requested_at <= ^opts[:until]), else: query

    Repo.all(query)
  end

  @doc "Summarizes already scoped ledger observations without inferring visibility from time."
  @spec summarize(map(), [map()], keyword()) :: map()
  def summarize(judgment, rows, opts \\ []) do
    observations = Enum.map(rows, &{&1, observation(judgment, &1)})
    consumed = Enum.find(observations, &(elem(&1, 1) == :consumed))
    first = if consumed, do: elem(consumed, 0)
    visible = Enum.find(observations, &(elem(&1, 1) != :not_visible))

    overlaps = overlap_count(rows, judgment.judged_at)
    status = status(judgment, opts, consumed, visible, length(rows), overlaps)

    %{
      judgment_id: judgment.id,
      answer_request_id: judgment.request_id,
      generation: judgment.generation,
      status: status,
      observed_requests: length(rows),
      recorded_generations:
        Enum.frequencies_by(rows, fn row ->
          get_in(row.routing_decision || %{}, [
            "strategy",
            "replay",
            "feature_values",
            "generation"
          ]) || "unrecorded"
        end),
      truncated: opts[:truncated] == true,
      overlapping_requests: overlaps,
      first_consumed_request_id: Map.get(first || %{}, :id),
      first_consumed_backend: Map.get(first || %{}, :backend_id),
      first_consumed_model: Map.get(first || %{}, :resolved_model),
      consumed_request_ids: for({row, :consumed} <- observations, do: row.id),
      judgment_to_consumption_ms: consumption_delay(first, judgment.judged_at),
      publication_latency_ms: nil
    }
  end

  defp overlap_count(_rows, nil), do: 0

  defp overlap_count(rows, at),
    do: Enum.count(rows, &(DateTime.compare(&1.requested_at, at) != :gt))

  defp consumption_delay(nil, _at), do: nil
  defp consumption_delay(_first, nil), do: nil
  defp consumption_delay(first, at), do: DateTime.diff(first.requested_at, at, :millisecond)

  defp status(%{source: source}, _opts, _consumed, _visible, _count, _overlaps)
       when source != "live", do: :offline_not_observed

  defp status(judgment, opts, consumed, visible, count, overlaps) do
    if opts[:source_missing],
      do: :source_request_unavailable,
      else: observed_status(judgment.verdict, opts, consumed, visible, count, overlaps)
  end

  defp observed_status(verdict, _opts, _consumed, _visible, _count, _overlaps)
       when verdict != "escalate", do: :not_an_escalation

  defp observed_status(_verdict, opts, consumed, visible, count, overlaps) do
    cond do
      opts[:budget_exhausted] -> :report_observation_limit
      consumed -> :consumed
      visible -> elem(visible, 1)
      opts[:truncated] -> :observation_limit
      count == 0 -> :no_later_request
      overlaps == count -> :overlapping_only
      true -> :visibility_unknown
    end
  end

  defp observation(judgment, row) do
    decision = row.routing_decision || %{}
    replay = map_at(decision, ["strategy", "replay"])
    evidence = map_at(replay, ["feature_values"])

    cond do
      not matches_evidence?(evidence, judgment) ->
        :not_visible

      decision["reason"] == "session_pin" ->
        :suppressed_pin

      get_in(decision, ["constraints", "floor_reinstated"]) ->
        :suppressed_floor

      get_in(decision, ["strategy", "mode"]) == "shadow" ->
        :shadow_only

      not enforced?(decision, replay) ->
        :observed_not_enforced

      not matches_dispatch?(decision, row) ->
        :observed_dispatch_differs

      true ->
        :consumed
    end
  end

  defp map_at(map, path), do: get_in(map, path) || %{}

  defp matches_evidence?(evidence, judgment),
    do:
      evidence["judgment_id"] == judgment.id and
        evidence["answer_request_id"] == judgment.request_id and
        evidence["generation"] == judgment.generation

  defp enforced?(decision, replay),
    do:
      get_in(decision, ["strategy", "mode"]) == "enforce" and decision["reason"] == "strategy" and
        replay["verdict"] == "capable" and replay["fallback"] == nil

  defp matches_dispatch?(decision, row) do
    selected = decision["selected"] || %{}
    ranked = List.first(get_in(decision, ["strategy", "ranked"]) || []) || %{}

    selected["backend"] == row.backend_id and selected["model"] == row.resolved_model and
      ranked["backend"] == row.backend_id and ranked["model"] == row.resolved_model
  end
end
