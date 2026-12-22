defmodule Ixway.Observe.Routing do
  @moduledoc """
  What ADR-0081's routing strategies recorded on each decision, read back as
  the invariants the audit owes an operator.

  Both are questions about a *derived session* or a *window of traffic*, not
  about one request, so they live here in the observation plane rather than
  beside the router — `Ixway.Gateway.*` is forbidden from reaching `Repo` at
  all (`.reach.exs`), and the same reasoning put `Ixway.Observe.Shaping` here.

  ## Intent resolution is sticky unless something says otherwise

  The session pin (ADR-0053, ADR-0081 decision 5) keeps a session on the
  target it first resolved to, because a tier switch mid-conversation is a
  prompt-cache miss paid in full. So a derived session that resolved through
  one intent and dispatched more than one target has to explain itself: every
  switch must carry a recorded cause on the switching request's own decision.

  The accepted causes are enumerated in `@switch_reasons` and
  `@switch_outcomes` below and nowhere else. "Any reason at all" would make
  this check unfailable — `reason` is never null on a routed decision, so a
  wildcard would accept `declared_order` and the invariant would be a
  formality.

  An intent declaring `pin: false` is *not* exempt, and does not need to be:
  an enforcing strategy records `reason: strategy` on **every** decision it
  ranked (ADR-0081 decision 4), including a turn it ranked back onto the
  declared order — so a de-escalation to the efficient tier arrives carrying
  an accepted cause exactly as the escalation away from it did. What stays
  flagged is a switch nothing accounts for.

  There is a third, structural accepted cause, and it is not a `reason` at
  all: a switch away from a request whose *every* attempt failed needs no
  explanation, because nothing was actually dispatched to the client from
  it. Live traffic found this the hard way — a session's first
  request hit a real upstream 429 on both declared targets, so its recorded
  `selected` was whichever candidate the attempt loop tried last, and the
  next (ordinary, successful) request "switched" away from that with no
  `reason` of its own to explain a failure that was never its business to
  explain. The fix is on the walk, not on the outcome vocabulary: a request
  with a populated `attempts` list and no `relayed` entry in it excuses
  *the next* switch away from its target, the same way `previous_all_failed`
  is threaded through `uncaused_switches/1` below.

  There is a fourth accepted cause, added by ADR-0087 after a live
  read reported thirteen switches on a session where nothing was wrong: the
  **capability floor changed**. A harness names `claude-sonnet-5` for a small
  turn and `claude-opus-5` for the main loop, and ADR-0083's requested-model
  floor honours each — so the target moves because the *client* asked for a
  different tier, which is recorded on the switching request's own decision as
  a different `constraints.capability`. `floor_moved?/2` excuses exactly that
  and nothing else: both sides must carry a recorded floor, so pre-ADR-0083
  decisions (uniform `capability`, no `capability_source`) stay flagged. Two
  requests of the same class switching target with no reason, no exclusion and
  no failed attempt remain a finding, which is the whole point.

  ## Shadow disagreement is a report, never a flag

  A strategy in `shadow` is *supposed* to disagree — that is the whole point
  of running it before enforcing it, and the disagreement rate is what an
  operator reads to decide. Under `enforce` a disagreement means a cooldown
  or a pin moved the head after the strategy ranked, which is the layering
  working. Neither is a defect, so this reports rows rather than findings —
  but the rows must print, because an operator choosing to enforce is exactly
  the reader ADR-0081 decision 3 wrote them for. A row under ten requests is
  marked low sample: a rate over three requests is noise wearing a
  percentage.

  ## A default intent never routes below the tier the client asked for

  ADR-0083 decision 4, and the check that would have fired on the first turn
  of the first live read. A key's `default_intent` overrides the client's
  model by design, so the two checks above see nothing wrong with it:
  a pool that answers every `claude-opus-5` request with `claude-sonnet-5` is
  perfectly sticky and, under `Declared` in shadow, perfectly in agreement
  with its own strategy. What it is not is what the client asked for.

  Since ADR-0086 a default can come from three levels — the key, the key's
  principal, or the nearest ancestor unit — and the floor applies to all
  three by construction, so this check covers all three: the scope is every
  `resolved_via` a default leaves behind, and a finding names the level and
  its subject (the principal id, the unit path) beside the key, because
  "which policy did this" is the operator's next question and decision 5
  records enough to answer it without a join. A `fail_open` decision is
  deliberately outside the scope: it records `resolved_via: explicit`
  because no default applied, and the client's own model is what routed.

  So `downgrade_findings/1` reads the two model names the decision already
  records — `requested_model` and `selected` — and compares their **declared
  classes**, from `Ixway.Gateway.Capability.describe/2` at audit time. The
  requested model's class is the highest declared for it on any backend
  (ADR-0083 decision 1: a model declared frontier anywhere is frontier); the
  dispatched target's is that exact pair's. A requested model carrying no
  declared class contributes nothing — it is an *unknown*, and
  `mix ixway.models.observed` is where it is reported, not here.

  Classes are read now, not as of the request, and that is deliberate: an
  operator who declares a class today makes yesterday's dispatch a finding,
  which is the correct answer to "I have now told ixway what that model is".
  The finding carries the window its requests fall in so the reading is
  never ambiguous.

  ### One waiver, and a count of what it waived

  ADR-0088 lets an intent declare `requested_tier: :hint`, handing the tier
  to a strategy an operator has *enforced*. A decision is exempt from the
  finding when all four of these hold, and it is exempt from nothing else:
  its constraints say `requested_tier: hint`, its strategy ran in `enforce`,
  its `reason` is `strategy`, and the strategy's replay carries **no**
  `fallback`, meaning the strategy actually decided. Miss any one and the
  decision is reported exactly as before — a hint intent whose strategy
  declined and fell back to declared order chose nothing, and a downgrade
  nothing chose is the whole subject of this check.

  The fourth leg is ADR-0088's correction, and `reason: strategy`
  is not a substitute for it: a strategy may *rank* and still say it did not
  decide, which is exactly what `Ixway.Gateway.Routing.Classifier` in
  `:deferred` does on a cold session cache. The router now reinstates the
  floor on those decisions, so one should never dispatch below the requested
  class again — this leg is the backstop for a decision recorded before that
  fix, or by a strategy that lies about its fallback.

  The four are tested in SQL, and the test is `coalesce`d for a reason: a
  decision recorded before ADR-0088 carries no `requested_tier` at all, and
  `NOT (NULL = 'hint' AND true AND true)` is NULL rather than true, so a
  plain negation would have dropped precisely the rows the finding exists
  for. `->>'fallback'` is NULL both when the strategy recorded a JSON null
  and when it recorded no replay at all, and both mean the same thing here.
  The predicate is compared against a bound flag instead, once for the
  findings and once, inverted, for the note.

  Because a waived downgrade is still a downgrade — knowingly taken, which
  is not the same as unnoticed — the exempt rows are reported as a
  `{:note, _}` per (intent, strategy module): how many requests an enforced
  strategy routed below the requested tier, and over what window. Decision 4
  wants an operator to be able to read "your enforced router is choosing
  down N times", and a check that simply went quiet could not tell them.
  """

  import Ecto.Query

  alias Ixway.Gateway.Capability
  alias Ixway.Repo

  @type finding :: String.t() | {:note, String.t()}

  # How many targets a stickiness finding names before it truncates. The
  # count carries the severity; the names are a foothold for the session view.
  @sample 3

  # Below this, a disagreement rate is arithmetic rather than evidence.
  @low_sample 10

  # A `reason` on the switching request's own decision that accounts for it.
  # Both are written by `Ixway.Gateway.Router`: `:strategy` by
  # `apply_ranking/3` on every decision an enforcing strategy ranked (ADR-0081
  # decision 5 names this the recorded cause a `pin: false` intent switches
  # under), `:pinned_target_unavailable` by `apply_intent_pin/3` when the
  # session's pinned target left the candidate list entirely.
  #
  # Deliberately *not* here: `:declared_order`, `:explicit_model`,
  # `:session_pin` and `:measured_routing`. Each of those says the order was
  # reached the way it always is, which explains nothing about a switch.
  @switch_reasons ~w(strategy pinned_target_unavailable)

  # An attempt outcome that made the loop move past a candidate before a byte
  # was relayed, and so is itself the recorded cause of landing elsewhere.
  # `IxwayWeb.Plugs.Gateway.attempt_candidates/4` writes the first five —
  # `incapable` from `missing_capability/3`, `diverted`/`diverted_slo`/`diverted_model` from
  # `divert_outcome/1`, `no_count_tokens_support` from the count-tokens
  # clause — and `execute_attempt/6`, `attempt_failure/2` and
  # `handle_upstream_error/7` write the rest. Kinds are the strings
  # `Ixway.Gateway.RoutingDecision.outcome_to_map/1` records.
  @switch_outcomes ~w(incapable diverted diverted_slo diverted_model engine_pressure no_count_tokens_support skipped connect_error upstream_error saturated)

  # `:cooldown` is an *exclusion*, not a reason and not an attempt: the
  # router drops a cooling backend in `apply_cooldowns/1` before the pin ever
  # runs, so the switch it causes leaves its trace here.
  @switch_exclusion "cooldown"

  @doc """
  ADR-0081 decision 5: a derived session resolving through one intent stays
  on one target unless every switch carries a recorded cause.
  """
  @spec stickiness_findings(since :: DateTime.t() | nil) :: [finding()]
  def stickiness_findings(since \\ nil) do
    case multi_target_sessions(since) do
      [] ->
        []

      sessions ->
        sessions
        |> resolution_rows(since)
        |> Enum.chunk_by(&{&1.session, &1.intent})
        |> Enum.flat_map(&uncaused_switches/1)
        |> Enum.map(&describe_switches/1)
    end
  end

  @doc """
  ADR-0081 decision 3: what every configured strategy ranked, against what
  was dispatched, per intent and mode. Rows, not flags.
  """
  @spec disagreement_findings(since :: DateTime.t() | nil) :: [finding()]
  def disagreement_findings(since \\ nil) do
    heads = disagreeing_heads(since)

    since
    |> strategy_groups()
    |> Enum.map(&describe_group(&1, Map.get(heads, group_key(&1), [])))
  end

  @doc """
  What each named routing profile's enforced strategy actually decided since
  `since`: its requests, how many the strategy decided, and the fallback it
  recorded most often on the rest.

  "Ranked is not decided" (ADR-0088): an enforced decision whose replay
  carries a `fallback` was made by declared order, whatever its `reason`
  says, so `decided` counts the decisions with none. Settings › Setup reads
  this to flag an Enforced profile that decides almost nothing.
  """
  @type enforced_outcome :: %{
          intent: String.t(),
          requests: non_neg_integer(),
          decided: non_neg_integer(),
          fallback: String.t() | nil
        }

  @spec enforced_outcomes(since :: DateTime.t(), intents :: [String.t()]) :: [enforced_outcome()]
  def enforced_outcomes(_since, []), do: []

  def enforced_outcomes(since, intents) do
    Repo.all(
      from r in strategy_scoped(since),
        where: fragment("?->'strategy'->>'mode'", r.routing_decision) == "enforce",
        where: fragment("?->>'intent'", r.routing_decision) in ^intents,
        group_by: [
          fragment("?->>'intent'", r.routing_decision),
          fragment("?->'strategy'->'replay'->>'fallback'", r.routing_decision)
        ],
        select: %{
          intent: fragment("?->>'intent'", r.routing_decision),
          fallback: fragment("?->'strategy'->'replay'->>'fallback'", r.routing_decision),
          count: count(r.id)
        }
    )
    |> Enum.group_by(& &1.intent)
    |> Enum.map(fn {intent, groups} ->
      {decided, declined} = Enum.split_with(groups, &is_nil(&1.fallback))
      top = Enum.max_by(declined, &{&1.count, &1.fallback}, fn -> nil end)

      %{
        intent: intent,
        requests: Enum.sum_by(groups, & &1.count),
        decided: Enum.sum_by(decided, & &1.count),
        fallback: top && top.fallback
      }
    end)
    |> Enum.sort_by(& &1.intent)
  end

  @doc """
  Whether one of `enforced_outcomes/2`'s rows shows an Enforced strategy
  deciding under half of at least #{10} requests: its mode says Enforced while
  its traffic follows declared order. Setup's Routing profiles row and the
  profile editor's strip both flag on this, so they cannot disagree.
  """
  @spec declines_most?(outcome :: map() | nil) :: boolean()
  def declines_most?(%{requests: requests, decided: decided}),
    do: requests >= @low_sample and decided * 2 < requests

  def declines_most?(_none), do: false

  # The `resolved_via` values a routing default leaves behind (ADR-0086
  # decision 5). `explicit` is not one of them even under `fail_open`, where a
  # `policy` map is recorded beside it: there the default declined to apply,
  # so nothing was overridden and there is no floor to breach.
  @default_intent_vias ~w(key_default_intent principal_default_intent unit_default_intent project_default_intent)

  @doc """
  ADR-0083 decision 4, widened by ADR-0086 decision 6: a routing default —
  from the key, its principal or its unit — that dispatched below the class
  the client's own model is declared at.

  ADR-0088 decision 4 exempts one shape, and reports it as a note instead: a
  `requested_tier: hint` decision an enforced strategy actually decided —
  ranked, with no `fallback` on its replay.
  """
  @spec downgrade_findings(since :: DateTime.t() | nil) :: [finding()]
  def downgrade_findings(since \\ nil) do
    classes = declared_classes()

    case Enum.filter(default_intent_pairs(since), &downgrade?(&1, classes)) do
      [] ->
        []

      pairs ->
        models = pairs |> Enum.map(& &1.requested) |> Enum.uniq()

        findings =
          models
          |> downgrade_rows(since)
          |> Enum.filter(&downgrade?(&1, classes))
          |> Enum.map(&describe_downgrade(&1, classes))

        findings ++ chosen_down_notes(models, since, classes)
    end
  end

  ## Downgrades

  # Round trip one: which (requested model, dispatched target) pairs a routing
  # default produced at all, at any level. Distinct triples, so the answer is
  # a handful of rows however much traffic the window holds — and the class
  # comparison runs over that, not over decisions.
  defp default_intent_pairs(since) do
    Repo.all(
      from r in default_intent_scoped(since),
        group_by: [
          fragment("?->>'requested_model'", r.routing_decision),
          fragment("?->'selected'->>'backend'", r.routing_decision),
          fragment("?->'selected'->>'model'", r.routing_decision)
        ],
        select: %{
          requested: fragment("?->>'requested_model'", r.routing_decision),
          backend: fragment("?->'selected'->>'backend'", r.routing_decision),
          model: fragment("?->'selected'->>'model'", r.routing_decision)
        }
    )
  end

  # Round trip two, bounded by the models round one found a downgrade for:
  # the same triples again, now per key *and per policy subject* — the level
  # and the principal or unit whose default imposed it — with the counts and
  # the window an operator reads. The pair test is re-applied in memory
  # because one requested model can be downgraded on one target and served
  # correctly on another.
  defp downgrade_rows(models, since) do
    Repo.all(
      from r in waived_scoped(default_intent_scoped(since), false),
        where: fragment("?->>'requested_model'", r.routing_decision) in ^models,
        group_by: [
          r.virtual_key_id,
          fragment("?->>'resolved_via'", r.routing_decision),
          fragment("?->'constraints'->'policy'->>'principal_id'", r.routing_decision),
          fragment("?->'constraints'->'policy'->>'unit_path'", r.routing_decision),
          fragment("?->>'requested_model'", r.routing_decision),
          fragment("?->'selected'->>'backend'", r.routing_decision),
          fragment("?->'selected'->>'model'", r.routing_decision)
        ],
        order_by: [
          desc: count(r.id),
          asc: fragment("?->>'requested_model'", r.routing_decision),
          asc: fragment("?->>'resolved_via'", r.routing_decision)
        ],
        select: %{
          key: type(r.virtual_key_id, Ecto.UUID),
          via: fragment("?->>'resolved_via'", r.routing_decision),
          principal: fragment("?->'constraints'->'policy'->>'principal_id'", r.routing_decision),
          unit_path: fragment("?->'constraints'->'policy'->>'unit_path'", r.routing_decision),
          requested: fragment("?->>'requested_model'", r.routing_decision),
          backend: fragment("?->'selected'->>'backend'", r.routing_decision),
          model: fragment("?->'selected'->>'model'", r.routing_decision),
          requests: count(r.id),
          # Typed, because a schemaless select hands back whatever Postgrex
          # decoded and the report formats these as instants.
          first_at: type(min(r.requested_at), :utc_datetime_usec),
          last_at: type(max(r.requested_at), :utc_datetime_usec),
          # The *earliest* request, not the smallest id: a uuid orders by
          # nothing an operator cares about.
          first:
            type(
              fragment("(array_agg(? ORDER BY ?, ?))[1]", r.id, r.requested_at, r.id),
              Ecto.UUID
            )
        }
    )
  end

  # ADR-0088 decision 4's legs, and the whole exemption. `coalesce` is
  # load-bearing: `requested_tier` is absent on every decision recorded
  # before ADR-0088, and a NULL inside a negated conjunction is NULL rather
  # than true, which would drop the oldest rows the finding exists for. The
  # predicate is a boolean compared against a bound flag, so one expression
  # serves the findings (`false`) and the note (`true`) without a second
  # spelling that could drift from it.
  #
  # The fourth leg is the correction: `reason: strategy` says the
  # strategy ranked, not that it decided. A replay carrying a `fallback` is
  # the strategy saying it did not, and a tier lowered by a strategy that
  # declined was lowered by nobody. `->>'fallback'` is NULL for a JSON null
  # and for a missing key alike, which is why this coalesces the same way.
  defp waived_scoped(query, waived?) do
    from r in query,
      where:
        fragment(
          "(coalesce(?->'constraints'->>'requested_tier', '') = 'hint' and coalesce(?->'strategy'->>'mode', '') = 'enforce' and coalesce(?->>'reason', '') = 'strategy' and coalesce(?->'strategy'->'replay'->>'fallback', '') = '') = ?",
          r.routing_decision,
          r.routing_decision,
          r.routing_decision,
          r.routing_decision,
          ^waived?
        )
  end

  # The exempt half, grouped so the class comparison can still run in memory:
  # a strategy that routed one frontier model down and another correctly is
  # two different facts, and only the first is what an operator is being told
  # about. Folded to one row per (intent, strategy) afterwards.
  defp waived_rows(models, since) do
    Repo.all(
      from r in waived_scoped(default_intent_scoped(since), true),
        where: fragment("?->>'requested_model'", r.routing_decision) in ^models,
        group_by: [
          fragment("?->>'intent'", r.routing_decision),
          fragment("?->'strategy'->>'module'", r.routing_decision),
          fragment("?->>'requested_model'", r.routing_decision),
          fragment("?->'selected'->>'backend'", r.routing_decision),
          fragment("?->'selected'->>'model'", r.routing_decision)
        ],
        select: %{
          intent: fragment("?->>'intent'", r.routing_decision),
          module: fragment("?->'strategy'->>'module'", r.routing_decision),
          requested: fragment("?->>'requested_model'", r.routing_decision),
          backend: fragment("?->'selected'->>'backend'", r.routing_decision),
          model: fragment("?->'selected'->>'model'", r.routing_decision),
          requests: count(r.id),
          first_at: type(min(r.requested_at), :utc_datetime_usec),
          last_at: type(max(r.requested_at), :utc_datetime_usec)
        }
    )
  end

  # A waived downgrade is still a downgrade, knowingly taken. The count is
  # what decision 4 asks for — an operator reading "my enforced router is
  # choosing down this often" — and it is a note rather than a finding
  # because they configured exactly this.
  defp chosen_down_notes(models, since, classes) do
    models
    |> waived_rows(since)
    |> Enum.filter(&downgrade?(&1, classes))
    |> Enum.group_by(&{&1.intent, &1.module})
    |> Enum.sort_by(fn {_key, rows} -> -Enum.sum(Enum.map(rows, & &1.requests)) end)
    |> Enum.map(&describe_chosen_down/1)
  end

  defp describe_chosen_down({{intent, module}, rows}) do
    requests = rows |> Enum.map(& &1.requests) |> Enum.sum()
    first_at = rows |> Enum.map(& &1.first_at) |> Enum.min(DateTime)
    last_at = rows |> Enum.map(& &1.last_at) |> Enum.max(DateTime)

    {:note,
     "#{intent}: #{module} in enforce routed below the requested tier on " <>
       "#{requests} request(s) — #{DateTime.to_iso8601(first_at)} to " <>
       "#{DateTime.to_iso8601(last_at)}; waived by requested_tier: hint"}
  end

  defp default_intent_scoped(since) do
    from r in scoped(since),
      where: fragment("?->>'resolved_via'", r.routing_decision) in ^@default_intent_vias,
      where: not is_nil(fragment("?->>'requested_model'", r.routing_decision)),
      where: not is_nil(fragment("?->'selected'->>'backend'", r.routing_decision))
  end

  # The highest class declared for each model name, on any backend — decision
  # 1's rule, read off the same ETS the router filters on. Built once per
  # check rather than per row: `all/0` is a table copy.
  defp declared_classes do
    Enum.reduce(Capability.all(), %{}, fn
      {{_backend, model}, %{class: class, provenance: provenance}}, acc
      when not is_nil(class) and provenance != :unknown ->
        Map.update(acc, model, class_rank(class), &max(&1, class_rank(class)))

      _undescribed_or_unclassed, acc ->
        acc
    end)
  end

  defp downgrade?(%{requested: requested} = pair, classes) do
    case {Map.get(classes, requested), target_rank(pair)} do
      {nil, _dispatched} -> false
      {_requested, nil} -> false
      {requested_rank, dispatched_rank} -> requested_rank > dispatched_rank
    end
  end

  # The dispatched target is an exact pair, so it is `describe/2` and not the
  # across-backends maximum: what matters is the class of the thing that
  # actually served the request.
  defp target_rank(%{backend: backend, model: model})
       when is_binary(backend) and is_binary(model) do
    case Capability.describe(backend, model) do
      %{class: nil} -> nil
      %{provenance: :unknown} -> nil
      %{class: class} -> class_rank(class)
    end
  end

  defp target_rank(_pair), do: nil

  defp class_rank(class), do: Enum.find_index(Capability.class_order(), &(&1 == class))

  defp describe_downgrade(row, classes) do
    requested = class_name(Map.get(classes, row.requested))
    dispatched = class_name(target_rank(row))
    {subject, default} = downgrade_subject(row)

    "#{subject} routed #{row.requested} (#{requested}) through its #{default} to " <>
      "#{row.backend}/#{row.model} (#{dispatched}) on #{row.requests} request(s) — " <>
      "#{DateTime.to_iso8601(row.first_at)} to #{DateTime.to_iso8601(row.last_at)}; " <>
      "first request #{row.first}"
  end

  # Who imposed the default, and what to call it. The key level's wording is
  # the one ADR-0083 shipped and stays exactly as it was — an operator's saved
  # search for it should keep matching.
  defp downgrade_subject(%{via: "principal_default_intent"} = row),
    do: {"principal #{subject_id(row.principal)} (key #{row.key})", "principal default intent"}

  defp downgrade_subject(%{via: "unit_default_intent"} = row) do
    {"unit #{subject_id(row.unit_path)} (principal #{subject_id(row.principal)}, key #{row.key})",
     "unit default intent"}
  end

  defp downgrade_subject(%{via: "project_default_intent"} = row),
    do: {"the project of key #{row.key}", "project default intent"}

  defp downgrade_subject(row), do: {"key #{row.key}", "default intent"}

  # A principal-level or unit-level decision carries its `policy` map by
  # construction, so this is a recorded-shape defect rather than a state —
  # naming it beats interpolating a blank into the middle of a sentence.
  defp subject_id(nil), do: "unrecorded"
  defp subject_id(value), do: value

  defp class_name(rank), do: Capability.class_order() |> Enum.at(rank) |> to_string()

  ## Stickiness

  # Round trip one: which (session, intent) pairs dispatched more than one
  # target at all. Aggregated in Postgres — the corpus is every request ever
  # settled, and the answer is a handful of session ids.
  defp multi_target_sessions(since) do
    Repo.all(
      from r in scoped(since),
        where: not is_nil(r.derived_session_id),
        where: not is_nil(fragment("?->>'intent'", r.routing_decision)),
        where: not is_nil(fragment("?->'selected'->>'backend'", r.routing_decision)),
        group_by: [r.derived_session_id, fragment("?->>'intent'", r.routing_decision)],
        having: count(fragment("?->'selected'", r.routing_decision), :distinct) > 1,
        select: r.derived_session_id
    )
    |> Enum.uniq()
  end

  # Round trip two, bounded by the finding set rather than by the corpus: the
  # ordered resolutions of only those sessions, with the cause test already
  # evaluated in SQL so no decision map crosses into memory.
  defp resolution_rows(sessions, since) do
    Repo.all(
      from r in scoped(since),
        where: r.derived_session_id in ^sessions,
        where: not is_nil(fragment("?->>'intent'", r.routing_decision)),
        where: not is_nil(fragment("?->'selected'->>'backend'", r.routing_decision)),
        order_by: [
          asc: r.derived_session_id,
          asc: fragment("?->>'intent'", r.routing_decision),
          asc: r.requested_at,
          asc: r.id
        ],
        select: %{
          id: type(r.id, Ecto.UUID),
          session: type(r.derived_session_id, Ecto.UUID),
          intent: fragment("?->>'intent'", r.routing_decision),
          target:
            fragment(
              "(?->'selected'->>'backend') || '/' || coalesce(?->'selected'->>'model', '')",
              r.routing_decision,
              r.routing_decision
            ),
          # ADR-0087: the floor in force on this request. A switch between two
          # different floors is the client having named a different tier, not
          # ixway moving a session's target.
          capability: fragment("?->'constraints'->>'capability'", r.routing_decision),
          caused:
            fragment(
              """
              ((?->>'reason') = ANY(?)
                OR EXISTS (
                  SELECT 1 FROM jsonb_array_elements(coalesce(?->'excluded', '[]'::jsonb)) AS x
                  WHERE x->>'reason' = ?
                )
                OR EXISTS (
                  SELECT 1 FROM jsonb_array_elements(coalesce(?->'attempts', '[]'::jsonb)) AS a
                  WHERE a->'outcome'->>'kind' = ANY(?)
                ))
              """,
              r.routing_decision,
              ^@switch_reasons,
              r.routing_decision,
              ^@switch_exclusion,
              r.routing_decision,
              ^@switch_outcomes
            ),
          all_failed:
            fragment(
              """
              (coalesce(jsonb_array_length(?->'attempts'), 0) > 0
                AND NOT EXISTS (
                  SELECT 1 FROM jsonb_array_elements(?->'attempts') AS a
                  WHERE a->'outcome'->>'kind' = 'relayed'
                ))
              """,
              r.routing_decision,
              r.routing_decision
            )
        }
    )
  end

  # One (session, intent) group's chronological walk. A switch is a request
  # whose target differs from the one before it; the *switching* request is
  # the later one, and it usually is the one that owes a cause — except when
  # the request it is switching away from never delivered anything, in which
  # case the previous row's own failure is the cause and the switch needs
  # none of its own. `previous_all_failed` carries that one row of memory.
  defp uncaused_switches([%{session: session, intent: intent} | _rest] = rows) do
    {uncaused, first, _target, _all_failed, _capability} =
      Enum.reduce(rows, {0, nil, nil, false, nil}, fn row,
                                                      {uncaused, first, previous, prev_failed,
                                                       prev_capability} ->
        cond do
          previous in [nil, row.target] ->
            {uncaused, first, row.target, row.all_failed, row.capability}

          row.caused or prev_failed or floor_moved?(prev_capability, row.capability) ->
            {uncaused, first, row.target, row.all_failed, row.capability}

          true ->
            {uncaused + 1, first || row.id, row.target, row.all_failed, row.capability}
        end
      end)

    if uncaused > 0 do
      [
        %{
          session: session,
          intent: intent,
          targets: rows |> Enum.map(& &1.target) |> Enum.uniq(),
          uncaused: uncaused,
          first: first
        }
      ]
    else
      []
    end
  end

  # ADR-0087. Both sides must have recorded a floor: a decision from before
  # ADR-0083 existed carries a uniform `capability` and no source at all, and
  # "the floor is unknown" must never read as "the floor explains it" — the
  # pre-floor downgrade-era switches an older ledger still holds stay flagged,
  # which is what keeps this narrow.
  defp floor_moved?(nil, _current), do: false
  defp floor_moved?(_previous, nil), do: false
  defp floor_moved?(previous, current), do: previous != current

  defp describe_switches(finding) do
    "session #{finding.session} resolved through #{finding.intent} and switched target " <>
      "#{finding.uncaused} time(s) with nothing recorded as the cause — " <>
      "dispatched #{sample(finding.targets)}; first uncaused at request #{finding.first}"
  end

  ## Shadow disagreement

  # One aggregate per (intent, module, mode). The `FILTER` keeps it to a
  # single scan rather than a query per row.
  defp strategy_groups(since) do
    Repo.all(
      from r in strategy_scoped(since),
        group_by: [
          fragment("?->>'intent'", r.routing_decision),
          fragment("?->'strategy'->>'module'", r.routing_decision),
          fragment("?->'strategy'->>'mode'", r.routing_decision)
        ],
        order_by: [
          asc: fragment("?->>'intent'", r.routing_decision),
          asc: fragment("?->'strategy'->>'module'", r.routing_decision),
          asc: fragment("?->'strategy'->>'mode'", r.routing_decision)
        ],
        select: %{
          intent: fragment("?->>'intent'", r.routing_decision),
          module: fragment("?->'strategy'->>'module'", r.routing_decision),
          mode: fragment("?->'strategy'->>'mode'", r.routing_decision),
          requests: count(r.id),
          disagreed:
            fragment(
              "count(*) FILTER (WHERE (?->'strategy'->>'agrees') = 'false')",
              r.routing_decision
            )
        }
    )
  end

  # And one aggregate per (group, shadow head) over the disagreeing rows
  # only. Grouped in SQL for the same reason: the top three are a ranking
  # over counts, not over records.
  defp disagreeing_heads(since) do
    Repo.all(
      from r in strategy_scoped(since),
        where: fragment("?->'strategy'->>'agrees'", r.routing_decision) == "false",
        where: not is_nil(fragment("?->'strategy'->'ranked'->0->>'backend'", r.routing_decision)),
        group_by: [
          fragment("?->>'intent'", r.routing_decision),
          fragment("?->'strategy'->>'module'", r.routing_decision),
          fragment("?->'strategy'->>'mode'", r.routing_decision),
          fragment("?->'strategy'->'ranked'->0->>'backend'", r.routing_decision),
          fragment("?->'strategy'->'ranked'->0->>'model'", r.routing_decision)
        ],
        select: %{
          intent: fragment("?->>'intent'", r.routing_decision),
          module: fragment("?->'strategy'->>'module'", r.routing_decision),
          mode: fragment("?->'strategy'->>'mode'", r.routing_decision),
          head:
            fragment(
              "(?->'strategy'->'ranked'->0->>'backend') || '/' || coalesce(?->'strategy'->'ranked'->0->>'model', '')",
              r.routing_decision,
              r.routing_decision
            ),
          count: count(r.id)
        }
    )
    |> Enum.group_by(&group_key/1, &{&1.head, &1.count})
    |> Map.new(fn {key, heads} ->
      {key, heads |> Enum.sort_by(fn {head, count} -> {-count, head} end) |> Enum.take(3)}
    end)
  end

  defp group_key(%{intent: intent, module: module, mode: mode}), do: {intent, module, mode}

  defp describe_group(group, heads) do
    {:note,
     "#{group.intent} via #{group.module} (#{group.mode}): #{group.requests} request(s), " <>
       "#{group.disagreed} disagreed with what was dispatched (#{rate(group)}%)" <>
       heads_text(heads) <> low_sample_text(group.requests)}
  end

  defp heads_text([]), do: ""

  defp heads_text(heads) do
    shown = Enum.map_join(heads, ", ", fn {head, count} -> "#{head} (#{count})" end)
    " — top shadow head(s): #{shown}"
  end

  defp low_sample_text(requests) when requests < @low_sample,
    do: " [low sample: under #{@low_sample} requests]"

  defp low_sample_text(_requests), do: ""

  defp rate(%{requests: 0}), do: "0.0"

  defp rate(%{requests: requests, disagreed: disagreed}),
    do: :erlang.float_to_binary(disagreed * 100 / requests, decimals: 1)

  ## Plumbing

  defp sample(targets) do
    shown = targets |> Enum.take(@sample) |> Enum.join(", ")

    case length(targets) - @sample do
      more when more > 0 -> "#{shown}, and #{more} more"
      _all -> shown
    end
  end

  defp strategy_scoped(since) do
    from r in scoped(since),
      where: not is_nil(fragment("?->'strategy'->>'module'", r.routing_decision))
  end

  # Schemaless for the reason `Ixway.Observe.Shaping` is: `routing_decision`
  # is read here as JSON, and the neighbouring checks query the table the
  # same way.
  defp scoped(nil), do: from(r in "gateway_requests")
  defp scoped(since), do: from(r in "gateway_requests", where: r.requested_at >= ^since)
end
