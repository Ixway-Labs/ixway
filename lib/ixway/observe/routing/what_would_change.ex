defmodule Ixway.Observe.Routing.WhatWouldChange do
  @moduledoc """
  "What would change": a routing profile's unsaved draft, replayed over the
  requests the profile served (ADR-0249 decision 5).

  The replay is `Ixway.Observe.Routing.Eval`'s, given the draft
  (`Eval.load/1`'s `:draft`). This module reads one window once, and then
  answers from it without reading Postgres again: the summary the board
  draws, the same summary under another threshold while a slider moves, and
  one request explained.

  ## Where a request would have gone

  The draft's destination for a request is what the router would have
  dispatched under it. Enforced, that is the strategy's head; when the
  strategy cannot re-derive the decision from what was recorded, the request
  could not be replayed and is counted with its reason, never guessed. In
  Shadow the strategy only records, so the destination is the first model in
  the draft's own order, for every request.

  Session pins, cooldowns and failover are not replayed: each request is
  replayed on its own, as the record holds it.

  ## What it can and cannot say

  It shows where requests would have gone and what they would have cost,
  never whether the answers would have been as good (ADR-0085). A model the
  live profile never used has no record: it is placed by its class from the
  capability table, and the result says it is an estimate.

  Cost compares only requests priced from the price table on both sides,
  chosen by `Ixway.Pricing.Basis.choose/1` as settlement chooses: hardware,
  subscriptions and route tariffs are not per-token prices, and an unpriced
  model is never charged as zero. Either side's basis being something else
  puts the request outside the comparison, and the count says how many.

  Off the request path: it reads recorded decisions, and ETS for prices,
  backends and capability classes.
  """

  import Ecto.Query

  alias Ixway.Economics.Tariffs
  alias Ixway.Gateway.{Backend, Capability, Intent, Registry}
  alias Ixway.Gateway.Routing.{Catalog, Classifier, External, Stage, SystemOne}
  alias Ixway.Observe.Routing.Eval
  alias Ixway.Operator.{GatewayConfig, SettingChange, Settings}
  alias Ixway.Pricing
  alias Ixway.Pricing.Basis
  alias Ixway.Repo

  @windows [100, 500, :since_change]

  # The strategies whose recorded number is compared against a threshold, so
  # a replay under another threshold is a sweep over what was recorded.
  @thresholds %{
    Stage => :confidence_threshold,
    Classifier => :threshold,
    SystemOne => :threshold
  }

  # A gateway-wide setting that beats the profile's own threshold on the
  # request path (`IxwayWeb.RoutingStrategies`' overrides).
  @threshold_settings %{
    Stage => "routing.stage.confidence_threshold",
    Classifier => "routing.classifier.threshold"
  }

  @bins 20
  @lookback_days 30

  @caveat "A replay re-runs recorded decisions under the draft. It shows where requests " <>
            "would have gone and what they would have cost. It cannot say whether answers " <>
            "would have been as good. Failover is not replayed; estimates exclude other attempts' charges."

  @type window :: 100 | 500 | :since_change

  @typedoc "A window read under a draft, ready to summarize."
  @type t :: %{
          name: String.t(),
          draft: Intent.t(),
          live: Intent.t() | nil,
          module: module(),
          window: window(),
          since: DateTime.t() | nil,
          eval: Eval.window(),
          threshold: map() | nil,
          results: [Eval.result()]
        }

  @doc "The windows the board offers."
  @spec windows() :: [window()]
  def windows, do: @windows

  @doc "The sentence the board leads with."
  @spec caveat() :: String.t()
  def caveat, do: @caveat

  @doc """
  Whether `module`'s decisions can be replayed from the record at all.

  `External`'s ranking came from a service, in both its modes, so it never
  replays (its `replay/4` always declines).
  """
  @spec replayable?(module :: module()) :: boolean()
  def replayable?(External), do: false
  def replayable?(module), do: Catalog.shipped?(module)

  @doc """
  Reads `window` of profile `name`'s recorded requests under `draft`, a
  profile as the topology document spells it.

  `{:error, reason}` when the draft is not a valid profile, or names a
  strategy whose decisions cannot be replayed.
  """
  @spec load(name :: String.t(), draft :: map(), window :: window()) ::
          {:ok, t()} | {:error, String.t()}
  def load(name, draft, window) when window in @windows do
    with {:ok, intent} <- draft_intent(name, draft) do
      {module, _opts} = intent.strategy
      live = live(name)
      since = if window == :since_change, do: last_change(name)
      opts = threshold_override(module, intent)

      eval_opts =
        [intent: name, draft: %{intent | strategy: {module, opts}}] ++
          window_opts(window, since)

      {:ok, eval} = Eval.load(eval_opts)

      prepared = %{
        name: name,
        draft: intent,
        live: live,
        module: module,
        window: window,
        since: since,
        eval: eval,
        threshold: threshold(module, opts, live)
      }

      {:ok, Map.put(prepared, :results, Eval.replay(eval))}
    end
  end

  @doc """
  Replays the window again under another threshold, from what was already
  read. A strategy with no threshold, or one a gateway-wide setting fixes,
  keeps its results.
  """
  @spec rethreshold(prepared :: t(), value :: number()) :: t()
  def rethreshold(%{threshold: %{key: key, locked: false} = threshold} = prepared, value)
      when is_number(value) do
    value = value |> max(threshold.min) |> min(threshold.max)

    %{
      prepared
      | threshold: %{threshold | draft: value},
        results: Eval.replay(prepared.eval, strategy_opts: [{key, value}])
    }
  end

  def rethreshold(prepared, _value), do: prepared

  ## The summary

  @doc """
  The board's numbers: how many requests would switch, the cost change on
  priced requests, the local share before and after, and the requests that
  could not be replayed, by reason. `switches` is one row per live → draft
  pair; `estimated` the draft's models the live profile never used.
  """
  @spec summary(prepared :: t()) :: map()
  def summary(prepared) do
    rows = Enum.map(prepared.results, &outcome(&1, prepared.draft))
    {replayed, skipped} = Enum.split_with(rows, &(&1.draft != nil))
    switched = Enum.filter(replayed, & &1.switched?)

    %{
      decisions: length(rows),
      replayed: length(replayed),
      switched: length(switched),
      unreplayed: skipped |> Enum.frequencies_by(& &1.reason) |> Enum.sort_by(&(-elem(&1, 1))),
      cost: cost(replayed),
      local: local(replayed),
      switches: switch_rows(switched),
      estimated:
        prepared.results
        |> Enum.flat_map(&Map.get(&1, :estimated, []))
        |> Enum.uniq()
        |> Enum.map(&estimated_class/1),
      scores: scores(prepared),
      mode: prepared.draft.mode
    }
  end

  @doc """
  The requests a reader can pick for "Try one request": the switched ones
  first, newest first within each group, at most `limit`.
  """
  @spec requests(prepared :: t(), limit :: pos_integer()) :: [map()]
  def requests(prepared, limit \\ 50) do
    prepared.results
    |> Enum.map(&outcome(&1, prepared.draft))
    |> Enum.sort_by(&{not &1.switched?, -DateTime.to_unix(&1.requested_at, :microsecond)})
    |> Enum.take(limit)
  end

  @doc """
  One recorded request under the draft: where the live profile sent it,
  where the draft would, and why, in the editor's words. `nil` for a request
  not in the window.
  """
  @spec explain(prepared :: t(), request_id :: String.t()) :: map() | nil
  def explain(prepared, request_id) do
    case Enum.find(prepared.results, &(&1.row.id == request_id)) do
      nil ->
        nil

      result ->
        outcome = outcome(result, prepared.draft)
        Map.put(outcome, :why, why(result, outcome, prepared))
    end
  end

  # One result as the board reads it.
  defp outcome(result, draft) do
    live = target(result.row.decision["selected"])
    draft_target = destination(result, draft)

    %{
      id: result.row.id,
      requested_at: result.row.requested_at,
      live: live,
      draft: draft_target,
      switched?: draft_target != nil and draft_target != live,
      estimated?: draft_target != nil and draft_target in Map.get(result, :estimated, []),
      reason: if(is_nil(draft_target), do: reason(result)),
      live_usd: live_cost(result.row, live),
      draft_usd: draft_target && draft_cost(result.row, live, draft_target, draft)
    }
  end

  # Enforced, the strategy's head; Shadow dispatches declared order, which is
  # the draft's own pool order whatever the strategy would have ranked.
  defp destination(%{skip: :intent_missing}, _draft), do: nil

  defp destination(result, %Intent{mode: :enforce}), do: result.head

  defp destination(result, _shadow) do
    case Map.get(result, :pool, []) do
      [first | _rest] -> first
      [] -> nil
    end
  end

  # Why a request has no destination. A strategy declining over a pool that
  # holds a model the record never saw is a draft adding a model the
  # strategy keeps no record for (Live, Pool, Economic and Cache shadow rank
  # from per-model facts the record holds only for the models it had).
  defp reason(%{skip: :not_replayable, estimated: [_ | _]}), do: :new_model_unrecorded
  defp reason(%{skip: :not_replayable}), do: :not_replayable
  defp reason(%{skip: :no_offline_forecast}), do: :no_offline_forecast
  defp reason(%{skip: {:fallback, :no_candidates}}), do: :no_candidates
  defp reason(%{skip: {:fallback, reason}}), do: {:strategy, reason}
  defp reason(%{pool: []}), do: :no_candidates
  defp reason(_other), do: :not_replayable

  ## Cost (through Ixway.Pricing.Basis)

  defp cost(replayed) do
    {priced, excluded} =
      Enum.split_with(
        replayed,
        &(is_struct(&1.live_usd, Decimal) and is_struct(&1.draft_usd, Decimal))
      )

    live = sum(priced, & &1.live_usd)
    draft = sum(priced, & &1.draft_usd)
    delta = Decimal.sub(draft, live)

    %{
      priced: length(priced),
      excluded: length(excluded),
      live_usd: live,
      draft_usd: draft,
      delta_usd: delta,
      delta_pct:
        if(Decimal.gt?(live, 0),
          do: delta |> Decimal.div(live) |> Decimal.mult(100) |> Decimal.to_float()
        )
    }
  end

  defp sum(rows, fun), do: Enum.reduce(rows, Decimal.new(0), &Decimal.add(fun.(&1), &2))

  # What the request settled at, when settlement priced it from the price
  # table. Anything else is not a per-token price to compare against.
  defp live_cost(row, live) do
    if live &&
         price_table?(live.backend, recorded_features(row.decision), Map.get(row, :egress_path)),
       do: row.cost_usd
  end

  # A tariff on any draft candidate changes the cloud basis, even when the
  # selected target has no tariff. Use the same scope-bound capture as serving.
  defp draft_cost(row, live, target, draft) do
    decision =
      Tariffs.capture(%{candidates: draft.targets, reason: :replay, feature_values: %{}}, %{}, %{
        project_id: Map.get(row, :project_id)
      })

    features = decision.feature_values

    if price_table?(target.backend, features, nil) do
      if target == live do
        live_cost(row, live)
      else
        costing = Pricing.cost(target.model, row.usage, row.requested_at, target.backend)
        if costing.unpriced, do: nil, else: costing.cost_usd
      end
    end
  end

  # `Basis.choose/1` with the facts a recorded decision and its backend
  # supply. A subscription backend has no per-request price on either side;
  # the basis learns that from a request's own features, which a model the
  # request never reached does not have, so its backend says so instead.
  defp price_table?(backend_id, features, path) do
    facts = %{
      backend_id: backend_id,
      egress_path:
        case path do
          "native_batch" -> :native_batch
          "system_one" -> :system_one
          _ -> nil
        end,
      routing_decision: %{feature_values: features}
    }

    Basis.choose(facts) == :price_table and not subscription?(backend_id)
  end

  defp subscription?(backend_id) do
    case Registry.backend(backend_id) do
      {:ok, %{subscription: config}} when is_map(config) -> true
      {:ok, %{codex_account_id: id}} when is_binary(id) -> true
      _priced_or_unknown -> false
    end
  end

  # The recorded features the basis reads, back in the terms it matches on:
  # a decision round-trips JSON, so its atoms arrive as strings.
  defp recorded_features(decision) do
    features = decision["feature_values"] || %{}

    Map.new(
      for name <- ~w(local_resource_usage native_batch system_one billing),
          is_map(features[name]),
          do: {String.to_existing_atom(name), features[name]}
    )
    |> put_if(features["subscription_cost_basis"] == "subscription", :subscription_cost_basis)
    |> put_if(features["codex_cost_basis"] == "subscription", :codex_cost_basis)
    |> then(fn acc ->
      case features["economics"] do
        economics when is_map(economics) -> Map.put(acc, :economics, economics)
        _none -> acc
      end
    end)
  end

  defp put_if(acc, true, key), do: Map.put(acc, key, :subscription)
  defp put_if(acc, false, _key), do: acc

  ## Local share

  defp local(replayed) do
    live = Enum.count(replayed, &local?(&1.live))
    draft = Enum.count(replayed, &local?(&1.draft))
    %{of: length(replayed), live: live, draft: draft, moved: draft - live}
  end

  defp local?(nil), do: false

  defp local?(%{backend: backend}) do
    case Registry.backend(backend) do
      {:ok, config} -> Backend.local?(config)
      :error -> false
    end
  end

  defp switch_rows(switched) do
    switched
    |> Enum.group_by(&{&1.live, &1.draft})
    |> Enum.map(fn {{live, draft}, rows} ->
      priced =
        Enum.filter(rows, &(is_struct(&1.live_usd, Decimal) and is_struct(&1.draft_usd, Decimal)))

      %{
        live: live,
        draft: draft,
        requests: length(rows),
        estimated?: Enum.any?(rows, & &1.estimated?),
        delta_usd:
          if(priced != [],
            do: Decimal.sub(sum(priced, & &1.draft_usd), sum(priced, & &1.live_usd))
          )
      }
    end)
    |> Enum.sort_by(&{-&1.requests, label(&1.live), label(&1.draft)})
  end

  defp estimated_class(target) do
    descriptor = Capability.describe(target.backend, target.model)
    Map.put(target, :class, descriptor.class)
  end

  ## Thresholds

  @doc """
  The threshold `module` compares a recorded score against, or nil for a
  strategy that records none: the option key, its range, the live and the
  draft value, and whether a gateway-wide setting fixes it.
  """
  @spec threshold(module :: module(), opts :: keyword(), live :: Intent.t() | nil) :: map() | nil
  def threshold(module, opts, live) do
    with key when not is_nil(key) <- Map.get(@thresholds, module),
         %{type: {:number, min, max}} = option <-
           Enum.find(Catalog.options(module), &(&1.key == key)) do
      %{
        key: key,
        min: min,
        max: max,
        draft: number(Keyword.get(opts, key), option.default),
        live: live_threshold(live, module, key, option.default),
        locked: override(module) != nil
      }
    else
      _none -> nil
    end
  end

  defp live_threshold(%Intent{strategy: {module, opts}}, module, key, default),
    do: number(Keyword.get(opts, key), default)

  defp live_threshold(_live, _module, _key, _default), do: nil

  defp number(value, _default) when is_number(value), do: value * 1.0
  defp number(_value, default) when is_number(default), do: default * 1.0
  defp number(_value, _default), do: nil

  # A gateway-wide threshold beats the profile's on the request path, so the
  # replay runs at it: `Stage.replay/4` reads it itself, `Classifier`'s is
  # handed it here, since its replay is otherwise an explicit sweep.
  defp threshold_override(module, %Intent{strategy: {_module, opts}}) do
    case override(module) do
      nil -> opts
      value -> Keyword.put(opts, Map.fetch!(@thresholds, module), value)
    end
  end

  defp override(module) do
    with key when is_binary(key) <- Map.get(@threshold_settings, module),
         {:ok, %{value: value, source: source}} when source in [:environment, :store] <-
           Settings.resolve(key),
         true <- is_number(value) do
      value * 1.0
    else
      _none -> nil
    end
  end

  # Each recorded score the threshold is compared against, for the
  # distribution under the slider. A Stage decision a rule settled (a
  # critical error, compaction, a settled turn) was not read against the
  # threshold and is left out.
  defp scores(%{threshold: nil}), do: nil

  defp scores(%{threshold: threshold, module: module} = prepared) do
    values = Enum.flat_map(prepared.results, &recorded_scores(module, &1.row.decision))
    width = (threshold.max - threshold.min) / @bins

    counts =
      Enum.frequencies_by(values, fn value ->
        min(trunc((value - threshold.min) / width), @bins - 1)
      end)

    %{
      count: length(values),
      bins: for(i <- 0..(@bins - 1), do: Map.get(counts, i, 0)),
      min: threshold.min,
      max: threshold.max
    }
  end

  # Only the decisions the strategy recorded itself carry its scores.
  defp recorded_scores(module, decision) do
    if inspect(module) == get_in(decision, ["strategy", "module"]),
      do: scores_of(module, get_in(decision, ["strategy", "replay"]) || %{}),
      else: []
  end

  defp scores_of(Stage, %{"decision_source" => source, "feature_values" => %{"score" => score}})
       when source in ["signals", "default_tier"] and is_number(score),
       do: [abs(score)]

  defp scores_of(Classifier, %{"feature_values" => %{"p_solve" => p_solve}})
       when is_number(p_solve),
       do: [p_solve]

  defp scores_of(SystemOne, replay) do
    for {_target, %{"noul" => value}} <- get_in(replay, ["evidence", "task", "answers"]) || %{},
        is_number(value),
        do: value
  end

  defp scores_of(_module, _replay), do: []

  ## Explaining one request

  defp why(result, outcome, prepared) do
    module_label = inspect(prepared.module) |> String.split(".") |> List.last()

    cond do
      is_nil(outcome.draft) ->
        unreplayed(outcome.reason)

      prepared.draft.mode != :enforce ->
        "Shadow: requests go to the first model in the draft's order."

      true ->
        [strategy_why(prepared.module, result, module_label), estimate_why(outcome)]
        |> Enum.reject(&is_nil/1)
        |> Enum.join(" ")
    end
  end

  defp strategy_why(Stage, %{replay: replay}, _label) do
    features = replay[:feature_values] || %{}
    class = tier_class(replay[:verdict], features)

    case {replay[:decision_source], features[:confidence]} do
      {:critical_override, _confidence} ->
        "A critical error or a compaction sends it to #{class} whatever the score."

      {:signals, confidence} when confidence == 0.0 ->
        "A settled turn starts on #{class}."

      {:signals, _confidence} ->
        "Score #{fmt(features[:confidence])} is over #{fmt(features[:threshold])}, " <>
          "so it goes to #{class}."

      {_default_tier, _confidence} ->
        "Score #{fmt(abs(features[:score] || 0.0))} is not over #{fmt(features[:threshold])}, " <>
          "so it starts on #{class}."
    end
  end

  defp strategy_why(Classifier, %{replay: replay}, _label) do
    features = replay[:feature_values] || %{}

    "The judge's forecast #{fmt(features[:p_solve])} against #{fmt(features[:threshold])} " <>
      "puts it on the #{humanize(replay[:verdict] || "declared")} tier."
  end

  defp strategy_why(_module, %{replay: replay}, label) when is_map(replay) do
    case replay[:verdict] do
      nil -> "#{label} ranked it first."
      verdict -> "#{label} ranked it first (#{humanize(verdict)})."
    end
  end

  defp strategy_why(_module, _result, label), do: "#{label} ranked it first."

  # Stage names a tier; the board names the class the tier is.
  defp tier_class(:capable, _features), do: "its capable class"
  defp tier_class(:efficient, _features), do: "its efficient class"
  defp tier_class(_other, _features), do: "declared order"

  defp estimate_why(%{estimated?: true, draft: target}) do
    class = Capability.describe(target.backend, target.model).class

    "#{label(target)} is new in the draft, so its place comes from its class " <>
      "(#{class || "unclassified"}), not from a record."
  end

  defp estimate_why(_outcome), do: nil

  @doc "The board's words for a reason a request could not be replayed."
  @spec unreplayed(reason :: term()) :: String.t()
  def unreplayed(:new_model_unrecorded),
    do: "The draft adds a model this strategy keeps no record for."

  def unreplayed(:not_replayable),
    do: "The strategy cannot re-derive this decision from what was recorded."

  def unreplayed(:no_offline_forecast), do: "No forecast was recorded for this session."
  def unreplayed(:no_candidates), do: "No model in the draft could serve it."
  def unreplayed({:strategy, reason}), do: "The strategy declined (#{humanize(reason)})."
  def unreplayed(other), do: humanize(other)

  defp target(%{"backend" => backend, "model" => model}), do: %{backend: backend, model: model}
  defp target(_absent), do: nil

  @doc "A target as the board writes it."
  @spec label(target :: map() | nil) :: String.t()
  def label(nil), do: "—"
  def label(%{backend: backend, model: model}), do: "#{backend} / #{model}"

  defp fmt(value) when is_number(value), do: :erlang.float_to_binary(value * 1.0, decimals: 2)
  defp fmt(_value), do: "—"

  defp humanize(value), do: value |> inspect_atom() |> String.replace("_", " ")

  defp inspect_atom(value) when is_atom(value), do: Atom.to_string(value)
  defp inspect_atom(value) when is_binary(value), do: value
  defp inspect_atom(value), do: inspect(value)

  ## Reading

  defp draft_intent(name, draft) do
    document = Map.put(draft, "name", name)

    {:ok, document |> GatewayConfig.runtime_intent!() |> Intent.from_config!()}
  rescue
    error in [ArgumentError, KeyError] -> {:error, Exception.message(error)}
  end

  defp live(name) do
    case Registry.intent(name) do
      {:ok, intent} -> intent
      :error -> nil
    end
  end

  defp window_opts(:since_change, %DateTime{} = change) do
    floor = DateTime.add(DateTime.utc_now(), -@lookback_days, :day)
    [last: 500, since: Enum.max([change, floor], DateTime)]
  end

  defp window_opts(:since_change, nil), do: [last: 500]

  defp window_opts(last, _since),
    do: [last: last, since: DateTime.add(DateTime.utc_now(), -@lookback_days, :day)]

  @doc "The longest history the replay board reads, in days."
  @spec lookback_days() :: pos_integer()
  def lookback_days, do: @lookback_days

  @doc """
  Searches the latest 200 topology edits for the newest one that changed
  profile `name`. Returns nil when none of those edits changed the profile.
  """
  @spec last_change(name :: String.t()) :: DateTime.t() | nil
  def last_change(name) do
    from(c in SettingChange,
      where: c.setting_key == "gateway.topology",
      order_by: [desc: c.inserted_at, desc: c.id],
      limit: 200,
      select: {c.inserted_at, c.old_value, c.new_value}
    )
    |> Repo.all()
    |> Enum.find_value(fn {at, old, new} ->
      if profile(old, name) != profile(new, name), do: at
    end)
  end

  defp profile(%{"value" => %{"intents" => intents}}, name) when is_list(intents),
    do: Enum.find(intents, &(&1["name"] == name))

  defp profile(_value, _name), do: nil
end
