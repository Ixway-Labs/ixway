defmodule Ixway.Intel.InferenceDebt do
  @moduledoc """
  Recurring work: which requests people make again and again, and what kind
  of replacement — if any — the evidence supports.

  ## What counts as recurring

  A recurring task is a **template**: turns whose opening user text is the
  same once the parts people change between runs (numbers, paths, ticket
  keys, quoted and code spans; `Ixway.Observe.Extract.TaskTemplate`) are
  slotted out, seen at least `inference_debt.min_occurrences` times across
  at least two sessions. Text a coding tool wrote
  (`Ixway.Observe.Extract.HarnessPrompt`) and `utility`/`compaction`
  requests are reported separately as **harness automation**: real
  repetition, but configured in the tool, not built as software.

  Embedding clusters are deliberately not used here: k-means over turn
  digests tends to gather dozens of unrelated tasks that share a register
  (short follow-ups, reply drafting, bug tickets in one codebase) into each
  cluster, so naming one by its most frequent summary describes a few
  percent of its members. They remain an exploratory view on the Repetition
  page.

  ## What kind of recurrence it is

  Repeated wording is not evidence that work is scriptable. Each template is
  classified from what its turns did, deterministically:

  | kind | evidence | what it suggests |
  |---|---|---|
  | `:script` | one tool procedure, varying inputs, no authoring step, not prose-valued | a script, command or CI job |
  | `:hybrid` | one tool procedure, varying inputs, but a step authors content or the value is prose | deterministic data steps around a narrow model call |
  | `:duplicate` | the same procedure on the same inputs, or the same standalone question | cache or deduplicate the answer |
  | `:model_work` | the procedure varies between runs | a reusable prompt or skill, or a cheaper model; never "software" |
  | `:follow_up` | a conversational step whose meaning depends on the session | nothing to replace |

  ## Money

  Spend is every request that served a member turn (`serving_turn_id`), at
  the cost it settled at — not just the request that opened the turn, which
  on agentic traffic is about a third of it. A settled cost is never
  re-derived (ADR-0017), so the figure follows the operator's pricing policy
  for a request with no declared price (ADR-0300) exactly as Spend does: $0.00
  by policy reads $0.00, an estimate is counted as `estimated_usd` beside the
  total and labelled, and an unpriced request leaves the figure `nil`, never
  zero. The figure is what the pattern cost, not a saving: no replacement's
  build or run cost is known.

  Downgrades remain configuration-declared hypotheses, emitted only when
  detector-gated session outcomes meet their evidence threshold and both
  sides price. The candidate side is priced through the price table, because
  it never ran. The actual side is the settled cost, and a request whose
  cost the pricing policy supplied, $0.00 or an estimate, withholds the
  comparison: a saving against a cost nobody declared is not one.

  Rendering performs no extraction, embedding, or sidecar call.
  """

  import Ecto.Query

  alias Ixway.Gateway.Key
  alias Ixway.Observe.{Agent, Message, MessageBlock, RequestRecord, ToolCall}

  alias Ixway.Observe.Extract.{
    Insights,
    LabeledSession,
    LabeledTurn,
    SessionInsight,
    TaskTemplate,
    TurnInsight
  }

  alias Ixway.Operator.Settings
  alias Ixway.Pricing
  alias Ixway.Pricing.UndeclaredPrice
  alias Ixway.Query.{Bindings, Filter}
  alias Ixway.Repo

  @seconds_per_year 365 * 24 * 60 * 60
  @default_window_days 30
  @default_min_occurrences 3
  @min_sessions 2

  # Share of a template's turns that must agree for a procedure (or its
  # inputs) to count as "the same": loose enough for an occasional retry,
  # tight enough that a template whose runs take different routes is model
  # work.
  @agreement 0.8
  # A turn this short that is not a session's opener is a conversational
  # step ("Looks right, commit it", "continue"), unless its runs agree on a
  # tool procedure.
  @follow_up_words 12
  # Tool names that write content the model authored: a procedure containing
  # one is never fully deterministic, however consistent its shape.
  @authoring ~r/edit|write|patch|create_file|str_replace/i
  # Activities whose value is the prose the model produced.
  @prose_activities ~w(analyze communicate converse diagnose explore generate plan research review)
  # How many distinct opening texts a drill link may carry before it would
  # outgrow a request line.
  @drill_variants 32

  @kinds [:script, :hybrid, :duplicate, :model_work, :follow_up]

  @type kind :: :script | :hybrid | :duplicate | :model_work | :follow_up

  @type evidence :: %{
          basis: :detector_confirmed_session_outcomes,
          labeled_sessions: non_neg_integer(),
          delivered_sessions: non_neg_integer(),
          delivered_rate: float() | nil,
          minimum_labeled_sessions: pos_integer(),
          minimum_delivered_rate: float()
        }

  @doc "Every recurrence kind, in the order the report ranks them."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc """
  Builds the report over an explicit time window.

  Options override the configured `:min_occurrences` and `:downgrade_rules`;
  `:min_sessions` (default #{@min_sessions}) is how many sessions a task must
  span to count as recurring rather than one conversation repeating itself.
  The upper bound is exclusive, matching billing statements; `:from` may be
  `nil` for an open lower bound. `:filter` is `/inference-debt`'s
  `Ixway.Query.Filter`, whose clauses (key, model, backend, policy, person,
  unit) narrow member turns by the request that opened each, over the
  `:request` and `:key` bindings — a turn no request opened cannot answer a
  request clause and drops out.
  """
  @spec report(opts :: keyword()) :: map()
  def report(opts \\ []) do
    to = Keyword.get_lazy(opts, :to, &DateTime.utc_now/0)
    from = Keyword.get(opts, :from, DateTime.add(to, -@default_window_days, :day))
    filter = Keyword.get(opts, :filter)
    min_occurrences = option(opts, :min_occurrences)
    min_sessions = Keyword.get(opts, :min_sessions, @min_sessions)
    rules = option(opts, :downgrade_rules)

    turns = turn_rows(from, to, filter)
    turn_ids = Enum.map(turns, & &1.turn_id)

    # Three independent reads over the same turns, side by side.
    [texts, procedures, requests] =
      [&Insights.opening_texts/1, &procedures/1, &serving_requests/1]
      |> Task.async_stream(& &1.(turn_ids), timeout: :infinity)
      |> Enum.map(fn {:ok, loaded} -> loaded end)

    members =
      Enum.map(turns, fn turn ->
        opening = Map.get(texts, turn.turn_id, %{})

        turn
        |> Map.merge(%{
          text: opening[:text],
          sha: opening[:sha],
          harness: harness(opening[:harness], turn.request_class),
          procedure: Map.get(procedures, turn.turn_id, %{names: [], inputs: []}),
          requests: Map.get(requests, turn.turn_id, [])
        })
      end)

    {automation, work} = Enum.split_with(members, & &1.harness)

    groups =
      work
      |> Enum.reject(&is_nil(&1.text))
      |> Enum.group_by(&TaskTemplate.key(&1.text))
      |> Enum.filter(fn {_key, rows} -> recurring?(rows, min_occurrences, min_sessions) end)

    outcomes = session_outcomes(groups)

    recommendations =
      groups
      |> Enum.map(fn {key, rows} -> recommendation(key, rows, from, to, rules, outcomes) end)
      |> Enum.sort(&recommendation_before?/2)

    %{
      from: from,
      to: to,
      turns_examined: length(members),
      min_occurrences: min_occurrences,
      recommendations: recommendations,
      harness: harness_rows(automation, from, to)
    }
  end

  @doc "Stable external identity for one template: the same text keys the same id on every run."
  @spec recommendation_id(template :: String.t()) :: String.t()
  def recommendation_id(template) when is_binary(template) do
    :crypto.hash(:sha256, "ixway.recurring-template.v1\0" <> template)
    |> Base.encode16(case: :lower)
    |> binary_part(0, 20)
  end

  # -- loading ----------------------------------------------------------------

  defp turn_rows(from, to, filter) do
    from(m in Message,
      as: :turn,
      join: a in Agent,
      on: a.id == m.agent_id,
      left_join: r in RequestRecord,
      as: :request,
      on: r.id == m.first_request_id,
      left_join: k in Key,
      as: :key,
      on: k.id == r.virtual_key_id,
      left_join: lt in LabeledTurn,
      on: lt.turn_id == m.id,
      left_join: ti in TurnInsight,
      on: ti.id == lt.turn_insight_id,
      where: m.turn_boundary,
      where: fragment("COALESCE(?, ?)", r.requested_at, m.inserted_at) < ^to,
      order_by: [asc: m.id],
      select: %{
        turn_id: type(m.id, Ecto.UUID),
        session_id: a.session_id,
        key_id: r.virtual_key_id,
        request_class: r.request_class,
        # A session's opener carries no earlier context; anything later may
        # mean only what the conversation before it meant.
        opener?:
          fragment(
            "NOT EXISTS (SELECT 1 FROM messages p WHERE p.agent_id = ? AND p.turn_boundary AND p.seq < ?)",
            m.agent_id,
            m.seq
          ),
        summary: ti.summary,
        activity: ti.activity,
        domain: ti.domain
      }
    )
    |> lower_bound(from)
    |> filter_clauses(filter)
    |> Repo.all()
  end

  defp lower_bound(query, nil), do: query

  defp lower_bound(query, from),
    do:
      where(
        query,
        [turn: m, request: r],
        fragment("COALESCE(?, ?)", r.requested_at, m.inserted_at) >= ^from
      )

  defp filter_clauses(query, nil), do: query

  defp filter_clauses(query, %Filter{} = filter),
    do: Filter.Ecto.apply_clauses(query, filter, Bindings.get(:debt))

  # Each turn's tool procedure in call order: names, and the content hash of
  # each call's input (same hashes = same inputs).
  defp procedures([]), do: %{}

  defp procedures(turn_ids) do
    turn_ids
    |> Enum.chunk_every(5_000)
    |> Enum.flat_map(fn chunk ->
      Repo.all(
        from t in ToolCall,
          join: m in Message,
          on: m.id == t.use_message_id,
          left_join: mb in MessageBlock,
          on: mb.message_id == m.id and mb.block_hash == t.use_block_hash,
          where: m.turn_id in ^chunk,
          order_by: [asc: m.turn_id, asc: m.seq, asc: mb.position, asc: t.tool_use_id],
          select: %{turn_id: type(m.turn_id, Ecto.UUID), name: t.tool_name, input: t.input_sha256}
      )
    end)
    |> Enum.group_by(& &1.turn_id)
    |> Map.new(fn {turn_id, calls} ->
      {turn_id, %{names: Enum.map(calls, &(&1.name || "?")), inputs: Enum.map(calls, & &1.input)}}
    end)
  end

  defp serving_requests([]), do: %{}

  defp serving_requests(turn_ids) do
    turn_ids
    |> Enum.chunk_every(5_000)
    |> Enum.flat_map(fn chunk ->
      Repo.all(
        from r in RequestRecord,
          where: r.serving_turn_id in ^chunk,
          select: %{
            turn_id: type(r.serving_turn_id, Ecto.UUID),
            model: r.resolved_model,
            backend_id: r.backend_id,
            requested_at: r.requested_at,
            usage: r.usage,
            cost_usd: r.cost_usd,
            unpriced: r.unpriced,
            cost_basis: r.cost_basis,
            cost_provenance: r.cost_provenance
          }
      )
    end)
    |> Enum.group_by(& &1.turn_id)
  end

  # Harness-written text first; a utility or compaction request opening the
  # turn is the classifier saying the same thing without reading prose.
  defp harness(kind, _class) when is_binary(kind), do: kind
  defp harness(nil, class) when class in ["utility", "compaction"], do: class
  defp harness(nil, _class), do: nil

  defp recurring?(rows, min_occurrences, min_sessions) do
    length(rows) >= min_occurrences and
      rows |> Enum.map(& &1.session_id) |> Enum.uniq() |> length() >= min_sessions
  end

  # -- classification ---------------------------------------------------------

  @doc false
  # Public for the classification tests: the decision table in the moduledoc.
  @spec classify(members :: [map()]) :: %{kind: kind(), signals: map()}
  def classify(members) do
    n = length(members)
    {procedure, procedure_n} = modal(members, & &1.procedure.names)
    {_inputs, inputs_n} = modal(members, & &1.procedure.inputs)
    variants = members |> Enum.map(& &1.sha) |> Enum.uniq() |> length()
    later = Enum.count(members, &(not &1.opener?))
    {activity, _count} = modal(members, & &1.activity)
    words = members |> hd() |> Map.fetch!(:text) |> TaskTemplate.word_count()

    signals = %{
      procedure: procedure,
      procedure_agreement: procedure_n / n,
      input_agreement: inputs_n / n,
      variants: variants,
      context_dependent: later / n >= 0.5,
      authoring: Enum.any?(procedure, &Regex.match?(@authoring, &1)),
      prose: activity in @prose_activities,
      short: words <= @follow_up_words
    }

    %{kind: kind(signals), signals: signals}
  end

  # Agreeing on no tools at all: the answer is the model's prose alone.
  defp kind(%{procedure: [], procedure_agreement: agreement} = s) when agreement >= @agreement do
    cond do
      s.context_dependent -> :follow_up
      s.variants == 1 -> :duplicate
      true -> :model_work
    end
  end

  defp kind(s) do
    cond do
      s.procedure_agreement < @agreement and s.context_dependent and s.short -> :follow_up
      s.procedure_agreement < @agreement -> :model_work
      s.input_agreement >= @agreement -> :duplicate
      s.authoring or s.prose -> :hybrid
      true -> :script
    end
  end

  defp modal(members, fun) do
    members
    |> Enum.map(fun)
    |> Enum.reject(&is_nil/1)
    |> Enum.frequencies()
    |> Enum.sort_by(fn {value, count} -> {-count, value} end)
    |> case do
      [] -> {nil, 0}
      [{value, count} | _rest] -> {value, count}
    end
  end

  # -- recommendations --------------------------------------------------------

  defp recommendation(template, members, from, to, rules, outcomes) do
    %{kind: kind, signals: signals} = classify(members)
    evidence = quality_evidence(members, outcomes)
    requests = Enum.flat_map(members, & &1.requests)

    {downgrades, withheld} =
      if kind in [:model_work, :hybrid] do
        rules
        |> Enum.map(&downgrade(&1, requests, evidence, from, to))
        |> Enum.split_with(&match?({:ok, _}, &1))
      else
        {[], []}
      end

    {sample, _count} = modal(members, & &1.text)
    {summary, summary_n} = modal(members, & &1.summary)

    %{
      id: recommendation_id(template),
      template: template,
      sample: sample,
      kind: kind,
      signals: signals,
      summary: summary,
      summary_share: if(summary, do: summary_n / length(members)),
      activity: members |> modal(& &1.activity) |> elem(0) || "unknown",
      domain: members |> modal(& &1.domain) |> elem(0) || "unknown",
      occurrences: length(members),
      sessions: count_distinct(members, & &1.session_id),
      keys: count_distinct(members, & &1.key_id),
      variants: signals.variants,
      drill_digests: drill_digests(members),
      spend: spend(requests, from, to),
      downgrades: Enum.map(downgrades, &elem(&1, 1)),
      withheld_downgrades: Enum.map(withheld, &elem(&1, 1))
    }
  end

  # The opening-text digests a drill carries, most common first.
  defp drill_digests(members) do
    members
    |> Enum.map(& &1.sha)
    |> Enum.frequencies()
    |> Enum.sort_by(fn {sha, count} -> {-count, sha} end)
    |> Enum.take(@drill_variants)
    |> Enum.map(fn {sha, _count} -> Base.encode16(sha, case: :lower) end)
  end

  defp harness_rows(automation, from, to) do
    automation
    |> Enum.group_by(& &1.harness)
    |> Enum.map(fn {kind, members} ->
      requests = Enum.flat_map(members, & &1.requests)

      %{
        kind: kind,
        occurrences: length(members),
        sessions: count_distinct(members, & &1.session_id),
        keys: count_distinct(members, & &1.key_id),
        spend: spend(requests, from, to)
      }
    end)
    |> Enum.sort_by(&{-&1.occurrences, &1.kind})
  end

  defp count_distinct(rows, fun),
    do: rows |> Enum.map(fun) |> Enum.reject(&is_nil/1) |> Enum.uniq() |> length()

  defp spend(requests, from, to) do
    costings = Enum.map(requests, &historical_cost/1)
    priced = for %{cost_usd: %Decimal{} = cost} <- costings, do: cost
    unpriced = Enum.count(costings, & &1.unpriced)
    period = complete_sum(priced, unpriced)
    estimated = for %{part: :estimated, cost_usd: %Decimal{} = cost} <- costings, do: cost
    estimated_period = if period && estimated != [], do: complete_sum(estimated, 0)

    %{
      basis: :serving_requests_as_settled,
      scope: :inference_cost_not_a_saving,
      requests: length(requests),
      priced_requests: length(priced),
      unpriced_requests: unpriced,
      period_usd: period,
      annual_usd: annualize(period, from, to),
      estimated_requests: length(estimated),
      estimated_period_usd: estimated_period,
      estimated_annual_usd: annualize(estimated_period, from, to),
      policy_zero_requests: Enum.count(costings, &(&1.part == :policy_zero))
    }
  end

  defp downgrade(rule, requests, evidence, from, to) do
    normalized = normalize_rule(rule)
    matching = Enum.filter(requests, &rule_matches?(normalized, &1))

    evidence =
      Map.merge(
        evidence,
        Map.take(normalized, [:minimum_labeled_sessions, :minimum_delivered_rate])
      )

    cond do
      matching == [] ->
        {:error, withheld(normalized, :no_matching_requests, evidence)}

      not evidence_sufficient?(evidence) ->
        {:error, withheld(normalized, :insufficient_quality_evidence, evidence)}

      true ->
        downgrade_money(normalized, matching, evidence, from, to)
    end
  end

  defp downgrade_money(rule, requests, evidence, from, to) do
    pairs =
      Enum.map(requests, fn request ->
        actual = historical_cost(request)

        candidate =
          Pricing.cost(rule.to_model, request.usage, request.requested_at, rule.to_backend)

        {actual, candidate}
      end)

    unpriced =
      Enum.count(pairs, fn {actual, candidate} -> actual.unpriced or candidate.unpriced end)

    policy_priced = Enum.count(pairs, fn {actual, _candidate} -> actual.part != :declared end)

    cond do
      unpriced > 0 ->
        {:error, withheld(rule, :unpriced_comparison, evidence, %{unpriced_requests: unpriced})}

      policy_priced > 0 ->
        {:error,
         withheld(rule, :policy_priced_comparison, evidence, %{
           policy_priced_requests: policy_priced
         })}

      true ->
        downgrade_saving(rule, pairs, evidence, from, to)
    end
  end

  defp downgrade_saving(rule, pairs, evidence, from, to) do
    saving =
      Enum.reduce(pairs, Decimal.new(0), fn {actual, candidate}, total ->
        Decimal.add(total, Decimal.sub(actual.cost_usd, candidate.cost_usd))
      end)

    if Decimal.positive?(saving) do
      {:ok,
       %{
         from_model: rule.from_model,
         from_backend: rule.from_backend,
         to_model: rule.to_model,
         to_backend: rule.to_backend,
         requests: length(pairs),
         period_saving_usd: saving,
         annual_saving_usd: annualize(saving, from, to),
         evidence: evidence
       }}
    else
      {:error, withheld(rule, :no_positive_saving, evidence)}
    end
  end

  # Every recurring group's session outcomes in one read, rather than one read
  # per group: a page of recommendations made hundreds of identical queries.
  defp session_outcomes(groups) do
    session_ids =
      for {_key, members} <- groups,
          %{session_id: id} <- members,
          not is_nil(id),
          uniq: true,
          do: id

    if session_ids == [] do
      %{}
    else
      Repo.all(
        from ls in LabeledSession,
          join: si in SessionInsight,
          on: si.id == ls.session_insight_id,
          where: ls.session_id in ^session_ids,
          select: {ls.session_id, %{outcome: si.outcome, hard_products: si.hard_products}}
      )
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    end
  end

  defp quality_evidence(members, by_session) do
    outcomes =
      members
      |> Enum.map(& &1.session_id)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.flat_map(&Map.get(by_session, &1, []))

    delivered = Enum.count(outcomes, &(&1.outcome == "delivered" and &1.hard_products > 0))
    labeled = length(outcomes)

    %{
      basis: :detector_confirmed_session_outcomes,
      labeled_sessions: labeled,
      delivered_sessions: delivered,
      delivered_rate: if(labeled == 0, do: nil, else: delivered / labeled)
    }
  end

  defp normalize_rule(rule) do
    %{
      from_model: field(rule, :from_model, "*"),
      from_backend: field(rule, :from_backend, nil),
      to_model: field(rule, :to_model),
      to_backend: field(rule, :to_backend, nil),
      minimum_labeled_sessions: field(rule, :min_labeled_sessions, 5),
      minimum_delivered_rate: field(rule, :min_delivered_rate, 0.9) * 1.0
    }
  end

  defp rule_matches?(rule, request) do
    rule.from_model in ["*", request.model] and
      (is_nil(rule.from_backend) or rule.from_backend == request.backend_id)
  end

  defp evidence_sufficient?(evidence) do
    evidence.labeled_sessions >= evidence.minimum_labeled_sessions and
      is_number(evidence.delivered_rate) and
      evidence.delivered_rate >= evidence.minimum_delivered_rate
  end

  defp withheld(rule, reason, evidence, extra \\ %{}) do
    Map.merge(
      %{
        from_model: rule.from_model,
        from_backend: rule.from_backend,
        to_model: rule.to_model,
        to_backend: rule.to_backend,
        reason: reason,
        evidence: evidence
      },
      extra
    )
  end

  # The cost the request settled at, never re-derived (ADR-0017), and which
  # part of a total it is: declared, $0.00 by the pricing policy (or the
  # local-token default before it), or the policy's estimate (ADR-0300).
  defp historical_cost(%{unpriced: false, cost_usd: %Decimal{} = cost} = request),
    do: %{cost_usd: cost, unpriced: false, part: settled_part(request)}

  defp historical_cost(_request), do: %{cost_usd: nil, unpriced: true, part: :unpriced}

  defp settled_part(request) do
    estimated = UndeclaredPrice.estimated_basis()
    zero = UndeclaredPrice.zero_basis()

    case request do
      %{cost_basis: ^estimated} -> :estimated
      %{cost_basis: ^zero} -> :policy_zero
      %{cost_provenance: "local_default"} -> :policy_zero
      _declared -> :declared
    end
  end

  defp complete_sum(_priced, unpriced) when unpriced > 0, do: nil
  defp complete_sum([], 0), do: nil
  defp complete_sum(priced, 0), do: Enum.reduce(priced, Decimal.new(0), &Decimal.add/2)

  defp annualize(nil, _from, _to), do: nil
  defp annualize(_amount, nil, _to), do: nil

  defp annualize(amount, from, to) do
    seconds = max(DateTime.diff(to, from, :second), 1)
    Decimal.mult(amount, Decimal.div(@seconds_per_year, seconds))
  end

  # Most actionable kind first; within a kind, priced spend descending, then
  # identity so equal rows order the same way every run.
  defp recommendation_before?(left, right) do
    case {rank(left.kind), rank(right.kind)} do
      {a, b} when a < b -> true
      {a, b} when a > b -> false
      _same -> spend_before?(left, right)
    end
  end

  defp rank(kind), do: Enum.find_index(@kinds, &(&1 == kind))

  defp spend_before?(left, right) do
    case {left.spend.period_usd, right.spend.period_usd} do
      {%Decimal{}, nil} -> true
      {nil, %Decimal{}} -> false
      {%Decimal{} = a, %Decimal{} = b} -> decimal_before?(Decimal.compare(a, b), left, right)
      {nil, nil} -> identity_before?(left, right)
    end
  end

  defp decimal_before?(:gt, _left, _right), do: true
  defp decimal_before?(:lt, _left, _right), do: false
  defp decimal_before?(:eq, left, right), do: identity_before?(left, right)

  defp identity_before?(left, right),
    do: {-left.occurrences, left.id} <= {-right.occurrences, right.id}

  defp option(opts, :min_occurrences = key) do
    Keyword.get_lazy(opts, key, fn ->
      Settings.value!("inference_debt.min_occurrences") || @default_min_occurrences
    end)
  end

  defp option(opts, :downgrade_rules = key) do
    Keyword.get_lazy(opts, key, fn -> Settings.value!("inference_debt.downgrade_rules") end)
  end

  defp field(map, key, default \\ :required) do
    value = Map.get(map, key, Map.get(map, Atom.to_string(key), default))

    case value do
      :required -> raise ArgumentError, "missing downgrade rule field #{inspect(key)}"
      other -> other
    end
  end
end
