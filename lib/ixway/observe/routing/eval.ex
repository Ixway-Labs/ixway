defmodule Ixway.Observe.Routing.Eval do
  @moduledoc """
  Replays recorded routing decisions through a candidate strategy and reports
  what would have changed (ADR-0085).

  Every strategy records a replay map on every decision it
  ranked, in shadow or enforced. This is the reader for it: over a window of
  one intent's settled requests, re-run a strategy — the one that ranked
  them, or another, or the same one under different opts — and count where
  its head moves, what that would have cost at the rates in force, and how
  the labels that exist are distributed either side of the move.

  ## It is not a causal estimate, and says so

  Nothing was ever dispatched to the alternative target. An outcome rate
  among the decisions a strategy would have moved describes *where* it
  disagrees, not what its choice would have produced; a causal saving needs
  a holdout (ADR-0044). The report carries `caveats` and every printer leads
  with them.

  There is also no scalar quality anywhere in the report (ADR-0034). Labels
  are counted by value, conditioned on agreement, and never averaged into a
  score.

  Agreement is reported two ways. The decision-weighted number answers how
  many recorded decisions agree. The session-weighted number first computes
  an agreement rate within each session and then gives every session equal
  weight, so a long-running conversation cannot dominate the verdict. Its
  `count` and `considered` fields still describe the underlying decisions;
  its `rate` is the mean of the per-session rates and therefore need not be
  `count / considered`.

  ## Labels, and how much of the window they cover

  Three sources label a decision, each counted in its own vocabulary on
  either side of agreement with the dispatched target:

    * **routing feedback** (ADR-0085 decision 5), matched by `(decision_id,
      virtual_key_id)`;
    * the **session outcome** (ADR-0034), joined by the request's derived
      session, so every decision in the session carries it;
    * **turn work products** (ADR-0139) — the detector-backed products
      (`deterministic` or `confirmed`) of the turn the request was serving,
      placed by `Ixway.Observe.Extract.Insights.served_products/1`: the stored
      boundary the request carried where there is one, ADR-0074's run
      inference where the deployment kept no turns. Every decision in the
      turn carries the label — the work is the turn's, not any one request's
      — so a turn split by a disagreement is on both sides and `turns.mixed`
      says how often. A labeled turn with no such product is `no_product`; a
      turn with no label, or a request no rule places, carries nothing.

  `label_coverage` states, per source, how many replayed decisions carry a
  label at all, and for work products why the rest do not. A distribution
  over three labeled decisions is not a distribution over the window.

  ## What a replay can be

  Two facts about the record bound it. `parsed_body` is deliberately never
  recorded, so a strategy that ranks on the body cannot be re-run from the
  row as it stands — which is why `Ixway.Gateway.Routing.Strategy` has an
  optional `replay/4` and why this prefers it: a strategy is asked to
  re-derive its ranking from what it wrote down. A strategy without one is
  called through `rank/3` against the reconstructed context, and what that
  context cannot supply is `nil`, never a guess.

  And the record carries no prices. A decision's cost is the request's usage
  times the target's rate, and both halves live elsewhere — usage on the
  settled row, rates in the effective-dated table — so the alternative's cost
  is computed through `Ixway.Pricing.cost/4` **at the request's own
  `requested_at`**, which is the only honest basis. An unpriced target is
  counted and excluded, never charged as zero.

  ## Why it lives here

  `Ixway.Observe.Routing`'s reason exactly: it reads Postgres, and
  `Ixway.Gateway.*` may not (`.reach.exs`). The strategies it drives are
  request-path modules and stay under their iron rules unchanged — this
  calls them, it is not called by them.
  """

  import Ecto.Query

  alias Ixway.Gateway.Capability
  alias Ixway.Gateway.Fallback
  alias Ixway.Gateway.Intent
  alias Ixway.Gateway.Registry
  alias Ixway.Gateway.Router
  alias Ixway.Gateway.Routing.Classifier
  alias Ixway.Gateway.Routing.Classifier.Ask
  alias Ixway.Observe.Extract.{Insights, Taxonomy}
  alias Ixway.Observe.Routing.Classifier.Forecasts
  alias Ixway.Observe.Routing.Classifier.SessionAsk
  alias Ixway.Observe.RoutingFeedback
  alias Ixway.Pricing
  alias Ixway.Pricing.Table, as: PricingTable
  alias Ixway.Repo

  @default_window_days 7

  # The one strategy that cannot replay from its own record over decisions it
  # never ranked, and the only one an offline forecast is looked up for
  # (ADR-0091 decision 2). Named as an atom, not called at compile time: this
  # module must not recompile when a strategy is touched.
  @classifier Ixway.Gateway.Routing.Classifier

  # Spelled out rather than read from `Ixway.Observe.RoutingFeedback.outcomes/0`
  # and `Ixway.Observe.Extract.Taxonomy.outcome_names/0`: a module attribute is
  # resolved at compile time, and `mix xref graph --label compile-connected`
  # rightly refuses a report module that recompiles whenever a vocabulary's
  # module is touched. Both are asserted against their source in the tests.
  @feedback_outcomes ~w(success failure partial)
  @session_outcomes ~w(delivered answered partial blocked inconclusive unknown)

  # What makes a work product hard evidence: a detector found it, whether or
  # not the model later titled it. The session tier's `delivered` gate reads
  # the same two values (`Ixway.Observe.Extract.SessionDigest`); `llm` rows
  # are the model's word alone and are never a label here.
  @hard_sources ~w(deterministic confirmed)

  # A labeled turn with no hard product. Not a work-product kind, so it
  # cannot collide with one.
  @no_product "no_product"

  # The dialects `route_kind/2` labels an ingress with. Converted from the
  # stored string against this list rather than with `String.to_atom/1`: the
  # column is written by ixway, but an evaluator is not a place to grow the
  # atom table from database content.
  @dialects ~w(anthropic gemini openai_chat openai_completions openai_embeddings responses)a

  # Constraint keys a strategy may read, and how each is spelled as a term.
  # `routing_decision.constraints` round-trips through JSONB, so everything
  # arrives as a string; a strategy reading `constraints.residency` expects
  # `:local_only`, not `"local_only"`.
  @constraint_atoms ~w(capability residency capability_source)
  @constraint_atom_lists ~w(required_capabilities)
  @constraint_integers ~w(slo_ms)
  @constraint_decimals ~w(max_cost_per_mtok)

  # The exclusions an intent's own constraints produce
  # (`Ixway.Gateway.Router.intent_exclusion/2`), which a draft re-asks under
  # its own constraints. Any other recorded exclusion stands.
  @constraint_reasons ~w(unknown_backend subscription_model_unavailable residency_local_only
                         capability_class missing_capability cost_ceiling)

  @caveats [
    "Not causal: nothing was dispatched to the alternative target, so an outcome " <>
      "rate either side of a disagreement describes where the strategy differs, " <>
      "not what its choice would have produced (ADR-0044 is how a causal number " <>
      "is earned).",
    "Labels describe the target that was actually dispatched, and the session or " <>
      "turn it ran in — never the replayed head.",
    "Work products are the turn's, not the request's: every decision in a turn carries " <>
      "that turn's detector-backed products (ADR-0139), a turn whose decisions fall both " <>
      "sides of a disagreement is counted on both and reported as mixed, and kinds overlap " <>
      "within a decision. `no_product` is a labeled turn with no such product; a turn with no " <>
      "label, or a request no turn places, carries no label at all.",
    "External is not replayable, inline or advisory: its ranking came from a service " <>
      "that is not on the record. Those decisions are counted as not_replayable, not scored.",
    "Cost is the settled request's own usage at the replayed head's effective-dated " <>
      "rates. An unpriced target is excluded and counted; it is never charged as zero.",
    "Session-weighted agreement is the equal-weight mean of per-session rates; its " <>
      "decision count and denominator describe the underlying corpus, not that mean's fraction.",
    "No scalar quality is computed anywhere (ADR-0034): labels are counted by value."
  ]

  @type report :: map()

  @doc """
  Replays one intent's window and returns the report.

  Options:

    * `:intent` — required, the intent name as recorded on the decisions.
    * `:strategy` — the module to evaluate. Defaults to the strategy the
      intent is configured with *now*.
    * `:as` — the name of a configured intent whose strategy supplies **both**
      the module and the options base, for evaluating one intent's decisions
      under another intent's configuration. `{:error, {:unknown_as_intent,
      name}}` when it names nothing; `{:error, {:strategy_mismatch, name,
      configured, requested}}` when a `:strategy` beside it names a different
      module.
    * `:strategy_opts` — overrides merged over the intent's configured opts.
      The configured opts are the base only when the module under evaluation
      *is* the intent's configured module (or when `:as` named the intent they
      came from); handing one strategy's options to another is a
      misconfiguration, not a default.
    * `:since` / `:until` — the window. Defaults to the last
      #{@default_window_days} days, rolling.
    * `:limit` — cap on decisions read.
    * `:waive_floor` — re-admit the recorded capability-class exclusions the
      requested model's floor produced, so two strategies rank over one pool
      (ADR-0091 decision 3). Default `false`, because the recorded list is
      what actually ran.
    * `:exclude_sessions` — asserted session ids to exclude before replay.
      The sorted ids and the number of matching decisions excluded are
      recorded in the report, so a corpus cut can be repeated without
      deleting forecast or request rows.

  An intent that no longer exists cannot supply a context, so its decisions
  are skipped and counted as `intent_missing` (ADR-0085 decision 2). With no
  `:strategy` there is then nothing to evaluate either, and that is an error
  rather than an empty report.
  """
  @type error ::
          {:unknown_intent, String.t()}
          | {:unknown_as_intent, String.t()}
          | {:strategy_mismatch, String.t(), module(), module()}

  @spec run(opts :: keyword()) :: {:ok, report()} | {:error, error()}
  def run(opts) do
    with {:ok, window} <- load(opts) do
      results = replay(window)
      {:ok, report(results, window.settings, window.header)}
    end
  end

  @typedoc """
  A window read and ready to replay: the decisions, and everything a replay
  needs that comes from Postgres. `replay/2` reads nothing further from the
  database, so a caller can replay one window many times — a threshold
  slider, a single request explained — without re-reading it.
  """
  @type window :: %{settings: map(), rows: [map()], header: map()}

  @typedoc """
  One decision replayed. `head` is the replayed ranking's first target, nil
  when `skip` says why there is none. `pool` is the candidate list the
  strategy was handed, in that order, and `estimated` the targets in it the
  decision never saw — a draft's new models, whose state comes from the
  capability table as it stands now rather than from the record. `replay` is
  the strategy's own replay map for this decision.
  """
  @type result :: %{
          required(:row) => map(),
          required(:head) => map() | nil,
          required(:skip) => term(),
          required(:widened) => boolean(),
          required(:forecast) => map() | nil,
          optional(:pool) => [map()],
          optional(:estimated) => [map()],
          optional(:ranked) => [map()] | nil,
          optional(:replay) => map() | nil
        }

  @doc """
  Reads the window `run/1` would replay, without replaying it.

  Takes `run/1`'s options, plus two:

    * `:draft` — an unsaved `Ixway.Gateway.Intent` to replay the window
      under instead of the configured one (ADR-0249 decision 5). Its
      strategy, options and models replace the configured intent's. Each
      decision is replayed over the draft's models in the draft's order: a
      recorded candidate the draft dropped, or that the draft's own
      constraints exclude, leaves the pool; a model the decision never saw
      joins it, with its class read from the capability table as it stands
      now and listed in the result's `estimated`. The decisions read are
      still the ones recorded under the draft's name.
    * `:last` — read the most recent `n` decisions in the window rather than
      the first `n` (`:limit`).
  """
  @spec load(opts :: keyword()) :: {:ok, window()} | {:error, error()}
  def load(opts) do
    name = Keyword.fetch!(opts, :intent)
    until = Keyword.get(opts, :until) || DateTime.utc_now()
    since = Keyword.get(opts, :since) || DateTime.add(until, -@default_window_days, :day)
    draft = Keyword.get(opts, :draft)
    intent = draft || intent(name)

    case strategy(intent, opts) do
      {:ok, module, strategy_opts} ->
        excluded_sessions =
          opts
          |> Keyword.get(:exclude_sessions, [])
          |> Enum.uniq()
          |> Enum.sort()

        {rows, excluded_decisions} =
          decision_rows(name, since, until, read_limit(opts), excluded_sessions)

        # `function_exported?/3` answers false for a module the VM has not
        # loaded yet, and a strategy no intent configures — the ordinary case
        # for the one being *evaluated* — is exactly that module. The live
        # read found `Capability` "exporting no replay/4" for this reason
        # while `Stage`, loaded by the intent that names it, replayed fine.
        replayable? = Code.ensure_loaded?(module) and function_exported?(module, :replay, 4)

        settings = %{
          intent: intent,
          draft?: not is_nil(draft),
          module: module,
          opts: strategy_opts,
          replayable?: replayable?,
          waive_floor?: Keyword.get(opts, :waive_floor, false),
          offline: offline(module, name, strategy_opts, rows)
        }

        {:ok,
         %{
           settings: settings,
           rows: rows,
           header: %{
             intent: name,
             strategy: inspect(module),
             strategy_opts: strategy_opts,
             replay_callback: replayable?,
             waive_floor: settings.waive_floor?,
             exclusions: %{
               session_ids: excluded_sessions,
               decisions: excluded_decisions
             },
             since: since,
             until: until
           }
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Replays a loaded window, one result per decision, in the window's order.

  `overrides` may carry `:strategy_opts`, merged over the window's own, so
  one window can be replayed under another threshold. Nothing here reads
  Postgres: the strategies replay from the record, and prices and capability
  classes come from their ETS tables.
  """
  @spec replay(window :: window(), overrides :: keyword()) :: [result()]
  def replay(%{settings: settings, rows: rows}, overrides \\ []) do
    settings =
      case Keyword.get(overrides, :strategy_opts, []) do
        [] -> settings
        extra -> rethreshold(%{settings | opts: Keyword.merge(settings.opts, extra)}, extra)
      end

    Enum.map(rows, &evaluate(&1, settings))
  end

  # An offline forecast is compared against the threshold it was loaded at,
  # so a threshold override reaches it too.
  defp rethreshold(%{offline: %{} = offline} = settings, extra) do
    case Keyword.fetch(extra, :threshold) do
      {:ok, threshold} -> %{settings | offline: %{offline | threshold: threshold}}
      :error -> settings
    end
  end

  defp rethreshold(settings, _extra), do: settings

  defp read_limit(opts) do
    case Keyword.get(opts, :last) do
      last when is_integer(last) and last > 0 -> {:last, last}
      _none -> Keyword.get(opts, :limit)
    end
  end

  @doc "The caveats printed with every report. Public so a UI can render them."
  @spec caveats() :: [String.t()]
  def caveats, do: @caveats

  ## Configuration

  defp intent(name) do
    case Registry.intent(name) do
      {:ok, intent} -> intent
      :error -> nil
    end
  end

  defp strategy(intent, opts) do
    with {:ok, as_module, as_opts} <- as_strategy(Keyword.get(opts, :as)) do
      resolve(intent, opts, as_module, as_opts)
    end
  end

  # `:as` names the intent a strategy's *options* come from, which need not be
  # the intent whose decisions are being read. The classifier is why it
  # exists: an intent running `Stage` has no judge model and no prompt or card
  # to key a forecast by, so evaluating the classifier over its window with
  # `strategy: Classifier` alone would resolve an empty opts base, no forecast
  # key, and `no_offline_forecast` on every row (ADR-0091 decision 2 needs the
  # revisions, and a strategy's own `validate_opts/1` needs the rest).
  defp as_strategy(nil), do: {:ok, nil, nil}

  defp as_strategy(name) do
    case Registry.intent(name) do
      {:ok, %{strategy: {module, opts}}} when is_atom(module) and is_list(opts) ->
        {:ok, module, opts}

      _unknown_or_unnormalised ->
        {:error, {:unknown_as_intent, name}}
    end
  end

  # No `:as` — the rule ADR-0085 decision 2 already stated, untouched.
  defp resolve(nil, opts, nil, nil) do
    case Keyword.get(opts, :strategy) do
      nil -> {:error, {:unknown_intent, Keyword.fetch!(opts, :intent)}}
      module -> {:ok, module, Keyword.get(opts, :strategy_opts, [])}
    end
  end

  defp resolve(intent, opts, nil, nil) do
    {configured, configured_opts} = intent.strategy
    module = Keyword.get(opts, :strategy, configured)
    base = if module == configured, do: configured_opts, else: []
    {:ok, module, Keyword.merge(base, Keyword.get(opts, :strategy_opts, []))}
  end

  # With `:as`, the named intent supplies both halves and the evaluated
  # intent's own strategy is irrelevant — including when that intent no longer
  # exists, which is why this clause does not look at it. An explicit
  # `:strategy` beside it is only ever a restatement: naming a *different*
  # module would hand one strategy's options to another, which ADR-0085
  # decision 2 already refuses to do by default, so it is refused here loudly
  # rather than resolved to one of the two silently.
  defp resolve(_intent, opts, as_module, as_opts) do
    merged = Keyword.merge(as_opts, Keyword.get(opts, :strategy_opts, []))

    case Keyword.get(opts, :strategy) do
      nil -> {:ok, as_module, merged}
      ^as_module -> {:ok, as_module, merged}
      other -> {:error, {:strategy_mismatch, Keyword.get(opts, :as), as_module, other}}
    end
  end

  ## Offline forecasts (ADR-0091 decision 2)

  # Loaded once for the whole window rather than once per decision: this sits
  # in front of a replay that runs per row, and a per-row read would be a
  # query per line of the report.
  #
  # `nil` for every other strategy, and for the classifier under options that
  # do not name a judge and both documents — a key with a missing half would
  # match nothing anyway, and inventing one would silently answer for a
  # configuration nobody declared.
  defp offline(@classifier, name, opts, rows) do
    case forecast_key(name, opts) do
      nil ->
        nil

      key ->
        sessions =
          rows |> Enum.map(& &1.asserted_session_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()

        %{
          key: key,
          sessions: sessions,
          threshold: Keyword.get(opts, :threshold, Classifier.default_threshold()),
          forecasts: Forecasts.for_sessions(key, sessions)
        }
    end
  end

  defp offline(_module, _name, _opts, _rows), do: nil

  defp forecast_key(name, opts) do
    with model when is_binary(model) <- Keyword.get(opts, :model),
         {:ok, documents} <- Classifier.documents(opts) do
      %{
        intent: name,
        prompt_revision: documents.prompt.revision,
        card_revision: documents.card.revision,
        model: model,
        ask_revision: Ask.ask_revision()
      }
    else
      _no_judge_or_documents -> nil
    end
  end

  ## Reading

  defp decision_rows(intent, since, until, limit, excluded_sessions) do
    base =
      from r in "gateway_requests",
        where: r.requested_at >= ^since and r.requested_at < ^until,
        where: fragment("?->>'intent'", r.routing_decision) == ^intent,
        where: not is_nil(fragment("?->'selected'->>'backend'", r.routing_decision))

    excluded_decisions =
      case excluded_sessions do
        [] ->
          0

        session_ids ->
          Repo.one(
            from r in base,
              where: r.session_id in ^session_ids,
              select: count(r.id)
          )
      end

    query =
      from r in base,
        where: is_nil(r.session_id) or r.session_id not in ^excluded_sessions,
        select: %{
          id: type(r.id, Ecto.UUID),
          requested_at: type(r.requested_at, :utc_datetime_usec),
          session: type(r.derived_session_id, Ecto.UUID),
          virtual_key_id: type(r.virtual_key_id, Ecto.UUID),
          project_id: type(r.project_id, Ecto.UUID),
          egress_path: r.egress_path,
          cost_basis: r.cost_basis,
          asserted_session_id: r.session_id,
          dialect: r.ingress_dialect,
          usage: r.usage,
          cost_usd: type(r.cost_usd, :decimal),
          decision: r.routing_decision
        }

    rows =
      case limit do
        # The most recent `last`, read newest first and returned in the
        # window's order like every other read.
        {:last, last} ->
          from(r in query, order_by: [desc: r.requested_at, desc: r.id], limit: ^last)
          |> Repo.all()
          |> Enum.reverse()

        nil ->
          Repo.all(from(r in query, order_by: [asc: r.requested_at, asc: r.id]))

        limit ->
          Repo.all(from(r in query, order_by: [asc: r.requested_at, asc: r.id], limit: ^limit))
      end

    {rows, excluded_decisions}
  end

  # ADR-0085 decision 4: the session tier's own vocabulary, joined by the
  # request's derived session. `labeled_sessions` holds one current label per
  # session (a unique index says so), so this is a map and not a ranking.
  defp session_outcomes([]), do: %{}

  defp session_outcomes(sessions) do
    Repo.all(
      from ls in "labeled_sessions",
        join: si in "session_insights",
        on: si.id == ls.session_insight_id,
        where: ls.session_id in type(^sessions, {:array, Ecto.UUID}),
        select: {type(ls.session_id, Ecto.UUID), si.outcome}
    )
    |> Map.new()
  end

  ## Replaying one decision

  defp evaluate(row, %{intent: nil}),
    do: %{row: row, head: nil, skip: :intent_missing, widened: false, forecast: nil}

  defp evaluate(row, settings) do
    decision = row.decision
    {candidates, states, widened?, estimated} = draft_pool(decision, settings)
    context = context(row, decision, settings.intent, candidates, states)
    base = %{row: row, widened: widened?, pool: candidates, estimated: estimated}

    case replay_map(decision, row, settings) do
      {:ok, recorded, forecast} ->
        outcome =
          invoke(
            settings.module,
            recorded,
            context,
            candidates,
            settings.opts,
            settings.replayable?
          )

        base = Map.put(base, :forecast, forecast)

        case outcome do
          {:ranked, [head | _rest] = ranked, replay} ->
            Map.merge(base, %{head: head, skip: nil, ranked: ranked, replay: replay})

          {:ranked, [], _replay} ->
            Map.merge(base, %{head: nil, skip: {:fallback, :no_candidates}})

          skip ->
            Map.merge(base, %{head: nil, skip: skip})
        end

      :no_forecast ->
        Map.merge(base, %{head: nil, skip: :no_offline_forecast, forecast: nil})
    end
  end

  # ADR-0091 decision 2. The strategy is still handed a replay and still does
  # not know where it came from — what changes is that a record the classifier
  # never ranked can now carry one. `source: "offline"` is on the map so a
  # reader of the strategy's own output can tell a forecast made after the
  # fact from one the decision recorded, and a record with no forecast is
  # named rather than scored.
  defp replay_map(decision, row, settings) do
    case recorded(decision, settings.module) do
      recorded when map_size(recorded) > 0 -> {:ok, recorded, nil}
      _no_replay_of_its_own -> offline_replay(row, settings.offline)
    end
  end

  defp offline_replay(_row, nil), do: {:ok, %{}, nil}

  defp offline_replay(row, offline) do
    case Map.get(offline.forecasts, row.asserted_session_id) do
      nil ->
        :no_forecast

      forecast ->
        {:ok, Forecasts.replay_map(forecast, offline.threshold), forecast}
    end
  end

  ## The pool a decision is replayed over (ADR-0091 decision 3)

  defp draft_pool(decision, %{draft?: true, intent: draft}), do: draft_candidates(decision, draft)

  defp draft_pool(decision, settings) do
    {candidates, states, widened?} = pool(decision, settings)

    reserved =
      Map.values(get_in(decision, ["feature_values", "conditional_fallbacks"]) || %{})
      |> targets()

    {Enum.reject(candidates, &(&1 in reserved)), states, widened?, []}
  end

  # ADR-0249 decision 5: the draft's models, in the draft's order, under the
  # draft's own constraints as this decision would have met them — the
  # requested model's floor and a header's class come off the record, the
  # rest off the draft (`Ixway.Gateway.Intent.constraints/4`, the router's
  # own function). A model the decision never saw joins with its class from
  # the capability table and is listed as estimated; one the record excluded
  # for something the draft cannot change (a deployment's context window, a
  # retired model) stays out.
  defp draft_candidates(decision, draft) do
    recorded = targets(decision["candidates"])
    states = decision["candidate_states"] || []
    constraints = draft_constraints(decision, draft)

    standing =
      for %{"target" => target, "reason" => reason} <- List.wrap(decision["excluded"]),
          reason not in @constraint_reasons,
          do: target(target)

    pool =
      for %{backend: backend, model: model} <- Fallback.primary_targets(draft),
          target = %{backend: backend, model: model},
          target not in standing,
          Router.intent_exclusion(target, constraints) == nil,
          uniq: true,
          do: target

    estimated = Enum.reject(pool, &(&1 in recorded))
    {pool, states ++ Enum.map(estimated, &candidate_state/1), false, estimated}
  end

  defp draft_constraints(decision, draft) do
    recorded = constraints(decision["constraints"])

    overrides = %{
      capability: if(recorded[:capability_source] == :header, do: recorded[:capability]),
      residency: nil,
      slo_ms: nil,
      max_cost_per_mtok: nil,
      required_capabilities: List.wrap(recorded[:required_capabilities])
    }

    requested =
      case requested_class(decision["constraints"]) do
        nil -> nil
        class -> Enum.find(Capability.class_order(), &(Atom.to_string(&1) == class))
      end

    Intent.constraints(draft, overrides, [], requested)
  end

  # Default: the recorded candidate list and the states captured beside it,
  # which is what actually ran.
  defp pool(decision, %{waive_floor?: false}),
    do: {targets(decision["candidates"]), decision["candidate_states"] || [], false}

  # `--waive-floor`: exactly the exclusions ADR-0083's floor produced go back,
  # in the intent's declared order. A residency, cost, missing-capability or
  # unknown-backend exclusion stands — those are not the floor, and
  # re-admitting them would replay a pool the router would refuse to dispatch
  # from.
  defp pool(decision, %{waive_floor?: true, intent: intent}) do
    recorded = targets(decision["candidates"])
    states = decision["candidate_states"] || []

    case waived(decision, recorded) do
      [] ->
        {recorded, states, false}

      readmitted ->
        {declared_order(recorded ++ readmitted, intent),
         states ++ Enum.map(readmitted, &candidate_state/1), true}
    end
  end

  defp waived(decision, recorded) do
    case requested_class(decision["constraints"]) do
      nil ->
        []

      class ->
        for %{"reason" => "capability_class", "detail" => ^class, "target" => recorded_target} <-
              List.wrap(decision["excluded"]),
            readmit = target(recorded_target),
            readmit not in recorded,
            uniq: true,
            do: readmit
    end
  end

  # ADR-0088 decision 3 writes `requested_class` beside `requested_tier:
  # hint`. Every decision recorded before it — which on any real corpus is
  # most of them — says the same thing in ADR-0083's older spelling: the floor
  # *is* the requested model's class, and `capability_source` says so.
  defp requested_class(%{"requested_class" => class}) when is_binary(class), do: class

  defp requested_class(%{"capability_source" => "requested_model", "capability" => class})
       when is_binary(class),
       do: class

  defp requested_class(_no_requested_class), do: nil

  defp declared_order(targets, intent) do
    order =
      Fallback.primary_targets(intent)
      |> Enum.with_index()
      |> Map.new(fn {target, index} -> {{target.backend, target.model}, index} end)

    last = length(Fallback.primary_targets(intent))

    targets
    |> Enum.uniq()
    |> Enum.sort_by(&Map.get(order, {&1.backend, &1.model}, last))
  end

  # A re-admitted target was excluded *before* the snapshot was taken — the
  # floor filters when the pool is assembled, and `candidate_states` is
  # captured over what survived — so there is nothing recorded to hand back.
  # The class comes from the capability table as it stands now, which is the
  # same latitude `Ixway.Gateway.Routing.Capability`'s own `replay/4` takes
  # and for the same reason: a strategy that partitions by tier cannot rank a
  # candidate whose tier is unknown, and a waiver that produced only
  # `tier_not_in_candidates` fallbacks would measure nothing. The synthesised
  # state says where it came from.
  defp candidate_state(%{backend: backend, model: model}) do
    descriptor = Capability.describe(backend, model)

    %{
      "backend" => backend,
      "model" => model,
      "capability_class" => class_string(descriptor.class),
      "capability_provenance" => to_string(descriptor.provenance),
      "state_source" => "current_capability_table"
    }
  end

  defp class_string(nil), do: nil
  defp class_string(class) when is_atom(class), do: Atom.to_string(class)

  # The evaluator's boundary is the router's, moved: a strategy that raises,
  # exits, throws, or returns a non-permutation leaves the decision
  # unevaluated and the reason counted, exactly as it would have left declared
  # order in force on the request path. A strategy bug can no more take down a
  # report than it can take down a proxied request.
  defp invoke(module, recorded, context, candidates, opts, replayable?) do
    outcome =
      if replayable? do
        module.replay(recorded, context, candidates, opts)
      else
        module.rank(context, candidates, opts)
      end

    case outcome do
      {:ranked, ranked, replay} when is_list(ranked) and is_map(replay) ->
        if permutation?(ranked, candidates),
          do: {:ranked, ranked, replay},
          else: {:fallback, :not_a_permutation}

      # A `replay/4` that declines said the decision is not re-derivable from
      # what was written down — `External`'s answer, and `Stage`'s on a
      # decision some other strategy ranked. A `rank/3` that declines simply
      # had nothing to say. Different findings, counted apart.
      :fallback ->
        if replayable?, do: :not_replayable, else: {:fallback, :declined}

      _other ->
        {:fallback, :invalid_return}
    end
  rescue
    exception -> {:fallback, {:raised, exception.__struct__}}
  catch
    :exit, reason -> {:fallback, {:exited, reason}}
    :throw, value -> {:fallback, {:threw, value}}
  end

  # The strategy is handed its *own* replay, or nothing. A decision another
  # strategy ranked carries a replay in a vocabulary this module never wrote,
  # and feeding it across would be a re-derivation from a stranger's notes.
  defp recorded(decision, module) do
    name = inspect(module)

    case decision["strategy"] do
      %{"module" => ^name, "replay" => replay} when is_map(replay) -> replay
      _other -> %{}
    end
  end

  defp permutation?(ranked, candidates),
    do: length(ranked) == length(candidates) and Enum.sort(ranked) == Enum.sort(candidates)

  # ADR-0085 decision 2. Everything here comes off the record or off the
  # current configuration; `parsed_body` is `nil` because it was never
  # recorded, and `request` is empty because the on-path feature bundle was
  # not either.
  defp context(row, decision, intent, candidates, candidate_states) do
    %{
      requested_model: decision["requested_model"],
      intent: %{intent | targets: Fallback.primary_targets(intent)},
      constraints: constraints(decision["constraints"]),
      dialect: dialect(row.dialect),
      session_id: row.asserted_session_id,
      request: %{},
      parsed_body: nil,
      candidate_states: candidate_states,
      prices: fn -> prices(candidates, row.requested_at) end
    }
  end

  defp targets(candidates) when is_list(candidates) do
    for %{"backend" => backend, "model" => model} <- candidates,
        do: %{backend: backend, model: model}
  end

  defp targets(_absent), do: []

  defp target(%{"backend" => backend, "model" => model}), do: %{backend: backend, model: model}
  defp target(_absent), do: nil

  defp dialect(value) do
    Enum.find(@dialects, &(Atom.to_string(&1) == value))
  end

  defp constraints(constraints) when is_map(constraints) do
    Map.new(constraints, fn {key, value} ->
      {constraint_key(key), constraint_value(key, value)}
    end)
  end

  defp constraints(_absent), do: %{}

  defp constraint_key(key) do
    if key in (@constraint_atoms ++
                 @constraint_atom_lists ++
                 @constraint_integers ++
                 @constraint_decimals),
       do: String.to_existing_atom(key),
       else: key
  end

  defp constraint_value(key, value) when key in @constraint_atoms, do: safe_atom(value)

  defp constraint_value(key, value) when key in @constraint_atom_lists and is_list(value),
    do: Enum.map(value, &safe_atom/1)

  defp constraint_value(key, value) when key in @constraint_decimals and is_binary(value) do
    case Decimal.parse(value) do
      {decimal, ""} -> decimal
      _unparseable -> value
    end
  end

  defp constraint_value(_key, value), do: value

  # A constraint value ixway itself wrote resolves to the atom it was; one it
  # did not stays a string rather than growing the atom table.
  defp safe_atom(value) when is_binary(value) do
    String.to_existing_atom(value)
  rescue
    ArgumentError -> value
  end

  defp safe_atom(value), do: value

  defp prices(candidates, at) do
    Map.new(candidates, fn %{backend: backend, model: model} = candidate ->
      with {:ok, %{usd_per_million: input}} <- PricingTable.resolve(model, "input", at, backend),
           {:ok, %{usd_per_million: output}} <-
             PricingTable.resolve(model, "output", at, backend) do
        {candidate, %{input_per_mtok: input, output_per_mtok: output}}
      else
        :unpriced -> {candidate, nil}
      end
    end)
  end

  ## The report

  defp report(results, settings, header) do
    {replayed, skipped} = Enum.split_with(results, &(&1.head != nil))
    {outcomes, label_coverage} = outcomes(replayed)

    header
    |> Map.merge(%{
      decisions: length(results),
      replayed: length(replayed),
      widened: Enum.count(results, & &1.widened),
      skipped: skipped(skipped),
      agreement_with_dispatched: agreement(replayed, &dispatched_head/1),
      agreement_with_recorded_head: agreement(replayed, &recorded_head/1),
      session_weighted_agreement_with_dispatched:
        session_weighted_agreement(replayed, &dispatched_head/1),
      session_weighted_agreement_with_recorded_head:
        session_weighted_agreement(replayed, &recorded_head/1),
      switches_per_session: switches(replayed),
      cost: cost(replayed) |> forecast_cost(results),
      outcomes: outcomes,
      label_coverage: label_coverage,
      caveats: @caveats
    })
    |> corpus(settings.offline)
  end

  defp skipped(results) do
    Enum.reduce(
      results,
      %{intent_missing: 0, not_replayable: 0, no_offline_forecast: 0, fallback: %{}},
      fn
        %{skip: :intent_missing}, acc -> Map.update!(acc, :intent_missing, &(&1 + 1))
        %{skip: :not_replayable}, acc -> Map.update!(acc, :not_replayable, &(&1 + 1))
        %{skip: :no_offline_forecast}, acc -> Map.update!(acc, :no_offline_forecast, &(&1 + 1))
        %{skip: {:fallback, reason}}, acc -> update_in(acc.fallback, &bump(&1, reason))
      end
    )
  end

  # ADR-0091 decision 4, which is ADR-0089 decision 8 applied to this report:
  # "would have saved X" is read next to "and forecasting cost Y". The rows
  # counted are the ones actually used — a session forecast but never replayed
  # is not a bill this evaluation ran up — and each is counted once however
  # many of its decisions read it.
  #
  # Absent entirely for every other strategy, so no other report's shape
  # moves.
  defp forecast_cost(cost, results) do
    case Enum.uniq_by(for(%{forecast: f} when not is_nil(f) <- results, do: f), & &1.id) do
      [] ->
        cost

      used ->
        billed = Forecasts.cost(used)

        Map.merge(cost, %{
          forecast_rows: billed.rows,
          forecast_unpriced: billed.unpriced,
          forecast_cost_usd: billed.usd
        })
    end
  end

  # ADR-0091 decision 5: the corpus, stated beside the numbers. A session with
  # no forecast is not an absence to be passed over — on real
  # traffic most of them have no readable opening ask at all — so each is
  # asked why, through the same projection the forecast task uses.
  #
  # One projection per un-forecast session, and none at all for any other
  # strategy.
  defp corpus(report, nil), do: report

  defp corpus(report, offline) do
    {held, missing} = Enum.split_with(offline.sessions, &Map.has_key?(offline.forecasts, &1))
    reasons = Enum.frequencies_by(missing, &missing_reason/1)

    Map.put(report, :corpus, %{
      sessions: length(offline.sessions),
      with_forecast: length(held),
      without_forecast: length(missing),
      no_turn: Map.get(reasons, :no_turn, 0),
      content_unavailable: Map.get(reasons, :content_unavailable, 0),
      not_forecast: Map.get(reasons, :not_forecast, 0)
    })
  end

  defp missing_reason(session_id) do
    case SessionAsk.project(session_id) do
      {:ok, _ask} -> :not_forecast
      {:error, reason} -> reason
    end
  end

  defp bump(counts, key), do: Map.update(counts, key, 1, &(&1 + 1))

  # Only decisions where the comparison target actually exists are in the
  # denominator: a decision no strategy ranked has no recorded head, and
  # counting it as a disagreement would report a gap in the record as a
  # difference of opinion.
  defp agreement(replayed, against) do
    considered =
      for result <- replayed,
          other = against.(result),
          not is_nil(other),
          do: {result.head, other}

    count = Enum.count(considered, fn {head, other} -> head == other end)
    %{count: count, considered: length(considered), rate: rate(count, length(considered))}
  end

  # The denominator remains visible in decisions, but the rate is deliberately
  # not derived from it: each session contributes one per-session rate. Prefer
  # the durable derived identity because accretion may stitch requests across
  # a client-header break. The asserted id is only a fallback for legacy rows
  # that have not acquired a derived session. Truly sessionless rows cannot
  # contribute.
  defp session_weighted_agreement(replayed, against) do
    {grouped, count, considered} =
      Enum.reduce(replayed, {%{}, 0, 0}, fn result, acc ->
        accumulate_session_agreement(result, against.(result), acc)
      end)

    session_rates =
      Enum.map(grouped, fn {_session, {matches, total}} -> matches / total end)

    %{
      sessions: map_size(grouped),
      count: count,
      considered: considered,
      rate: if(session_rates == [], do: nil, else: mean(session_rates))
    }
  end

  defp session_identity(%{session: session}) when not is_nil(session), do: {:derived, session}

  defp session_identity(%{asserted_session_id: session}) when not is_nil(session),
    do: {:asserted, session}

  defp session_identity(_row), do: nil

  defp accumulate_session_agreement(result, other, {grouped, count, considered} = acc) do
    case {other, session_identity(result.row)} do
      {nil, _session} ->
        acc

      {_other, nil} ->
        acc

      {other, session} ->
        match_count = if result.head == other, do: 1, else: 0

        grouped =
          Map.update(grouped, session, {match_count, 1}, fn {matches, total} ->
            {matches + match_count, total + 1}
          end)

        {grouped, count + match_count, considered + 1}
    end
  end

  defp dispatched_head(%{row: row}), do: target(row.decision["selected"])

  defp recorded_head(%{row: row}) do
    case row.decision["strategy"] do
      %{"ranked" => [head | _rest]} -> target(head)
      _absent -> nil
    end
  end

  # The pin cost ADR-0081 decision 5 makes explicit: how often the replayed
  # ranking would have moved a conversation onto a different target, which is
  # a prompt-cache miss paid in full each time. Rows with no derived session
  # are dropped rather than lumped together — a switch is a fact about one
  # conversation.
  defp switches(replayed) do
    grouped =
      replayed
      |> Enum.reject(&is_nil(&1.row.session))
      |> Enum.group_by(& &1.row.session)

    switches =
      Enum.reduce(grouped, 0, fn {_session, results}, total ->
        # On the clock, not the struct: Erlang compares DateTime structs field
        # by field and `microsecond` sorts before `minute`, so a tuple of the
        # struct itself put an hour's requests in microsecond order.
        heads =
          results
          |> Enum.sort_by(&{DateTime.to_unix(&1.row.requested_at, :microsecond), &1.row.id})
          |> Enum.map(& &1.head)

        total + Enum.count(Enum.zip(heads, tl(heads ++ [nil])), fn {a, b} -> b && a != b end)
      end)

    %{sessions: map_size(grouped), switches: switches}
  end

  defp cost(replayed) do
    Enum.reduce(
      replayed,
      %{priced: 0, unpriced: 0, recorded_usd: Decimal.new(0), replayed_usd: Decimal.new(0)},
      fn %{row: row, head: head}, acc ->
        costing = Pricing.cost(head.model, row.usage, row.requested_at, head.backend)

        if is_nil(row.cost_usd) or costing.unpriced do
          Map.update!(acc, :unpriced, &(&1 + 1))
        else
          %{
            acc
            | priced: acc.priced + 1,
              recorded_usd: Decimal.add(acc.recorded_usd, row.cost_usd),
              replayed_usd: Decimal.add(acc.replayed_usd, costing.cost_usd)
          }
        end
      end
    )
    |> then(&Map.put(&1, :delta_usd, Decimal.sub(&1.replayed_usd, &1.recorded_usd)))
  end

  ## Outcomes, conditioned on agreement and never averaged

  # Three sources, each counted in its own vocabulary, and beside them how
  # many of the replayed decisions each one labels at all — a distribution
  # over a handful of labeled decisions reads very differently from one over
  # the whole window, and the counts alone cannot say which it is.
  defp outcomes(replayed) do
    agreement =
      Map.new(replayed, fn result -> {result.row.id, result.head == dispatched_head(result)} end)

    {feedback, feedback_labeled} = feedback_outcomes(replayed, agreement)
    {session, session_labeled} = session_outcome_counts(replayed, agreement)
    {work_products, work_product_coverage} = work_product_counts(replayed, agreement)

    {%{feedback: feedback, session: session, work_products: work_products},
     %{
       replayed: length(replayed),
       feedback: feedback_labeled,
       session: session_labeled,
       work_products: work_product_coverage
     }}
  end

  defp feedback_outcomes(replayed, agreement) do
    by_pair =
      Map.new(replayed, fn %{row: row} ->
        {{row.decision["decision_id"], row.virtual_key_id}, row.id}
      end)

    # Only well-formed ids reach the query: a decision id is ixway's own, but
    # a report is not the place a malformed one becomes a cast exception.
    ids =
      for %{row: row} <- replayed,
          {:ok, id} <- [Ecto.UUID.cast(row.decision["decision_id"] || "")],
          do: id

    {counts, labeled} =
      Enum.reduce(
        RoutingFeedback.for_decisions(Enum.uniq(ids), []),
        {%{
           agree: zeroed(@feedback_outcomes),
           disagree: zeroed(@feedback_outcomes),
           unmatched: 0
         }, MapSet.new()},
        fn feedback, {acc, labeled} ->
          # ADR-0085 decision 5: both halves, always. A key's feedback on
          # another key's decision is inert — counted, never attributed.
          case Map.get(by_pair, {feedback.decision_id, feedback.virtual_key_id}) do
            nil ->
              {Map.update!(acc, :unmatched, &(&1 + 1)), labeled}

            id ->
              {count_into(acc, Map.fetch!(agreement, id), feedback.outcome),
               MapSet.put(labeled, id)}
          end
        end
      )

    {counts, MapSet.size(labeled)}
  end

  defp session_outcome_counts(replayed, agreement) do
    sessions = replayed |> Enum.map(& &1.row.session) |> Enum.reject(&is_nil/1) |> Enum.uniq()
    labels = session_outcomes(sessions)

    Enum.reduce(
      replayed,
      {%{agree: zeroed(@session_outcomes), disagree: zeroed(@session_outcomes)}, 0},
      fn %{row: row}, {acc, labeled} ->
        case Map.get(labels, row.session) do
          nil -> {acc, labeled}
          outcome -> {count_into(acc, Map.fetch!(agreement, row.id), outcome), labeled + 1}
        end
      end
    )
  end

  # ADR-0139: the third label source, joined through the turn each request
  # was serving (`Insights.served_products/1` — the stored boundary where
  # one was carried, ADR-0074's run inference otherwise). Every decision in
  # a turn carries that turn's label, because the work is the turn's and not
  # any one request's; a turn split across both sides of a disagreement is
  # therefore on both, and `turns.mixed` says how often. Within a decision
  # each hard kind counts once, so kinds overlap and `decisions` states the
  # denominator each side's counts are over.
  defp work_product_counts(replayed, agreement) do
    served = Insights.served_products(Enum.map(replayed, & &1.row.id))
    zero = zeroed(work_product_labels())

    initial = %{
      counts: %{agree: zero, disagree: zero, decisions: %{agree: 0, disagree: 0}},
      turns: %{},
      coverage: %{
        labeled: 0,
        by_tier: %{stored: 0, ephemeral: 0},
        turn_unlabeled: 0,
        unplaced: 0
      }
    }

    acc =
      Enum.reduce(replayed, initial, fn %{row: row}, acc ->
        count_work_products(acc, Map.get(served, row.id), side(Map.fetch!(agreement, row.id)))
      end)

    {Map.put(acc.counts, :turns, turn_sides(acc.turns)), acc.coverage}
  end

  defp count_work_products(acc, nil, _side),
    do: update_in(acc.coverage.unplaced, &(&1 + 1))

  defp count_work_products(acc, %{labeled: false}, _side),
    do: update_in(acc.coverage.turn_unlabeled, &(&1 + 1))

  defp count_work_products(acc, %{tier: tier, turn: turn, products: products}, side) do
    labels =
      case for(%{kind: kind, source: source} <- products, source in @hard_sources, do: kind) do
        [] -> [@no_product]
        kinds -> Enum.uniq(kinds)
      end

    acc
    |> update_in([:counts, side], fn counts -> Enum.reduce(labels, counts, &bump(&2, &1)) end)
    |> update_in([:counts, :decisions, side], &(&1 + 1))
    |> update_in(
      [:turns],
      &Map.update(&1, {tier, turn}, MapSet.new([side]), fn s -> MapSet.put(s, side) end)
    )
    |> update_in([:coverage, :labeled], &(&1 + 1))
    |> update_in([:coverage, :by_tier, tier], &(&1 + 1))
  end

  defp turn_sides(turns) do
    sides = Map.values(turns)

    %{
      agree: Enum.count(sides, &MapSet.member?(&1, :agree)),
      disagree: Enum.count(sides, &MapSet.member?(&1, :disagree)),
      mixed: Enum.count(sides, &(MapSet.size(&1) == 2))
    }
  end

  # Every kind a detector can back, plus `none`. Read at run time rather than
  # into a module attribute for the reason the two lists above give, and
  # from the taxonomy rather than spelled out because this list — unlike
  # those — is a projection of a vocabulary, not a copy of one.
  defp work_product_labels do
    for(
      %{name: name, evidence: evidence} <- Taxonomy.work_product_kinds(),
      evidence != :soft,
      do: name
    ) ++ [@no_product]
  end

  defp side(true), do: :agree
  defp side(false), do: :disagree

  defp count_into(acc, true, outcome), do: update_in(acc.agree, &bump(&1, outcome))
  defp count_into(acc, false, outcome), do: update_in(acc.disagree, &bump(&1, outcome))

  defp zeroed(vocabulary), do: Map.new(vocabulary, &{&1, 0})

  defp rate(_count, 0), do: 0.0
  defp rate(count, considered), do: count / considered

  defp mean(values), do: Enum.sum(values) / length(values)
end
