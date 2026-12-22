defmodule Ixway.Gateway.Routing.Classifier do
  @moduledoc """
  Ranks an intent's two declared tiers by a forecast of whether the efficient
  one can finish what the user actually asked for (ADR-0089).

  Every other routing signal ixway has is blind on the first turn.
  `Ixway.Gateway.Routing.Stage` scores tool-result history, which is empty
  before the agent has run a tool; `Ixway.Gateway.Routing.Capability` reads a
  `complexity_level` an operator declared per intent, static for every request
  that intent serves. Neither reads the ask. This does: a judge is prompted
  with the task's opening instruction, the latest user follow-up, and the
  operator's own capability card, and forecasts `p_solve` — the probability
  that the **efficient** tier completes the whole task correctly on a fresh
  run. `p_solve >= threshold` puts the efficient tier's candidate at the head;
  anything less puts the capable tier's there.

  Ported in shape, not in code, from Switchyard's `llm_classifier` in
  `mode="capability"`, whose own benchmark argues against enabling it: 71.2%
  at $79.32 on Terminal-Bench 2.1 against a free deterministic scorer's 72.7%
  at $68.19. ADR-0089 builds it anyway, because it answers a question nothing
  else answers, and ships it **off**: no intent names it, `:blocking` needs the
  operator's on-path consent, and the claim that it beats Stage on this
  deployment's own traffic has to be earned with `mix ixway.routing.eval`
  before anyone enforces it.

  ## The three call modes

    * `:deferred` (the default) — one ETS read,
      `Ixway.Gateway.Routing.Classifier.Cache.lookup/2`. The judge runs off
      the request path: `Ixway.Observe.Routing.Classifier.Advisory` is
      scheduled at settlement from the same accretion hook ADR-0082's
      external advisory uses, projects the accreted thread's opening
      instruction and latest follow-up, and writes the forecast to the cache.
      **A session that ends before its second request is never classified**
      (ADR-0089 decision 6) — that is not a defect hidden behind an average,
      it is why `:blocking` exists.
    * `:blocking` — a synchronous judge call inside `rank/3`, on a session's
      **first** request only. The verdict goes into the same cache, so every
      later turn of that session is the same memory read `:deferred` does
      (ADR-0089 decision 4). This is a model call on the request path, gated
      by the operator's consent `routing.classifier.on_path` (on by
      default): an intent declaring `call: :blocking` refuses at boot while
      it is off, and `rank/3` re-reads it and stands aside if it has since
      been turned off. A setting is live; an intent load is not.
    * `:off` — declines outright, leaving Stage or declared order, so an
      operator can disarm a classifier without editing the intent's target
      list. The router records `declined`.

  ## What it never does

  It **never introduces a candidate**: it reorders the list the router already
  filtered, and a chosen tier with no candidate in that list is a recorded
  fallback rather than an invented target (ADR-0053, ADR-0081 decision 2).

  It **never classifies its own traffic.** The judge call is itself a gateway
  request, on a `role: routing` key; classifying it would recurse. Any request
  authenticated by any ixway-role key falls back with `:ixway_role_key`
  recorded, whichever role it carries.

  It **never reads private traffic.** A key or project in privacy mode keeps
  its requests from every judge, so neither call sends the ask nor reads a
  cached verdict for it: the request ranks in declared order with
  `:privacy_mode` recorded, the same rule Task intent and the background
  handoff keep.

  Any client error, timeout, unparseable forecast, cold cache or missing tier
  is a fallback that still ranks — declared order, with the specific reason
  recorded, exactly as `Ixway.Gateway.Routing.External` does. Ranking is not
  deciding, and the `fallback` on the replay is what says so: under
  `requested_tier: :hint` the router reads it and reinstates the requested
  model's floor before dispatch (ADR-0088's correction), so a cold
  cache or a failed judge routes at the tier the client asked for rather than
  at whatever heads the declared order.

  ## Options

  Declared on the intent as `strategy: {#{inspect(__MODULE__)}, opts}` and
  validated at intent load:

    * `model` — **required**. The judge's model, named explicitly and never
      through an intent. A judge routed through a routed intent is how a
      classifier ends up classifying itself.
    * `prompt_file` / `card_file` — **required**, both paths. Read at intent
      load and refused there if unreadable; their `sha256` is the revision
      recorded on every decision (ADR-0089 decision 2). A documented starting
      pair ships under `priv/routing/classifier/`, marked as a starting point
      the operator must rewrite for their own pool.
    * `call` — `:deferred` (default), `:blocking`, or `:off`.
    * `capable` / `efficient` — the two-tier capability-class vocabulary
      `Ixway.Gateway.Routing.Stage` and `Ixway.Gateway.Routing.External`
      declare. Defaults `:frontier` and `:standard`.
    * `threshold` — `0.0..1.0`, default `0.5`. Overridden globally by
      `routing.classifier.threshold` when an operator has actually set one,
      the way Stage reads its own.
    * `client` — a module implementing
      `Ixway.Gateway.Routing.Classifier.Client`. Default `Client.Loopback`.

  ## The tier interacts with the session pin

  `:deferred` changes tier at the second request by construction, and a tier
  change mid-session costs the provider prefix cache. `pin: true` keeps the
  first tier and leaves the verdict advisory in practice; `pin: false` acts on
  it and pays the miss (ADR-0089 decision 7). Neither is defaulted on the
  operator's behalf.
  """

  @behaviour Ixway.Gateway.Routing.Strategy

  alias Ixway.Gateway.Routing.Classifier.{Ask, Cache, Client, Document}
  alias Ixway.Operator.Settings

  @version "classifier@1"

  @classes [:light, :standard, :frontier]
  @call_modes [:deferred, :blocking, :off]

  @default_client Client.Loopback
  @default_capable :frontier
  @default_efficient :standard
  @default_call :deferred
  @default_threshold 0.5

  @known_opts [:model, :prompt_file, :card_file, :call, :capable, :efficient, :threshold, :client]

  @on_path_setting "routing.classifier.on_path"
  @threshold_setting "routing.classifier.threshold"
  @blocking_timeout_setting "routing.classifier.timeout_blocking_ms"
  @deferred_timeout_setting "routing.classifier.timeout_deferred_ms"

  @default_blocking_timeout_ms 2_000
  @default_deferred_timeout_ms 10_000

  @doc "The identity this strategy stamps on every replay it records."
  @spec version() :: String.t()
  def version, do: @version

  @doc """
  The threshold an intent that declares none is ranked at.

  Public so a reader that has to state the verdict rule — ADR-0091's offline
  forecast records the threshold beside `p_solve` — states the one actually
  in force rather than `nil`. It is the declared default only: an operator's
  own `routing.classifier.threshold` still outranks it at ranking time.
  """
  @spec default_threshold() :: float()
  def default_threshold, do: @default_threshold

  @doc "The setting that consents to a judge call on the request path."
  @spec on_path_setting() :: String.t()
  def on_path_setting, do: @on_path_setting

  @doc "Whether the operator has consented to a judge call on the request path."
  @spec on_path?() :: boolean()
  def on_path?, do: Settings.value!(@on_path_setting) == true

  @doc """
  The receive timeout a judge call gets, by call mode.

  `:blocking` is a request the client is waiting on and stays short;
  `:deferred` runs on an Oban worker with nothing waiting on it and can afford
  to be patient. Only an operator's own value overrides the compiled default,
  the rule `Ixway.Gateway.Routing.Stage`'s threshold override follows.
  """
  @spec timeout_ms(call :: :blocking | :deferred) :: pos_integer()
  def timeout_ms(:blocking),
    do: resolved_timeout(@blocking_timeout_setting, @default_blocking_timeout_ms)

  def timeout_ms(:deferred),
    do: resolved_timeout(@deferred_timeout_setting, @default_deferred_timeout_ms)

  @impl true
  def options do
    [
      %{key: :model, label: "Judge model", type: :text, default: nil, required: true},
      %{key: :prompt_file, label: "Prompt file", type: :text, default: nil, required: true},
      %{
        key: :card_file,
        label: "Capability card file",
        type: :text,
        default: nil,
        required: true
      },
      %{
        key: :call,
        label: "Call",
        type:
          {:enum,
           [
             {"Deferred: after a request", "deferred"},
             {"Blocking: inside the first request", "blocking"},
             {"Off", "off"}
           ]},
        default: "deferred"
      },
      %{key: :capable, label: "Escalates to", type: :class, default: "frontier"},
      %{key: :efficient, label: "Starts on", type: :class, default: "standard"},
      %{
        key: :threshold,
        label: "Forecast threshold",
        type: {:number, 0, 1},
        default: @default_threshold
      }
    ]
  end

  @impl true
  @spec validate_opts(keyword()) :: :ok | {:error, String.t()}
  def validate_opts(opts) when is_list(opts) do
    with :ok <- known_keys(opts),
         {:ok, _model} <- model_opt(opts),
         {:ok, client} <- client_opt(opts),
         :ok <- client_config(client),
         {:ok, capable} <- class_opt(opts, :capable, @default_capable),
         {:ok, efficient} <- class_opt(opts, :efficient, @default_efficient),
         :ok <- distinct(capable, efficient),
         {:ok, _threshold} <- threshold_opt(opts),
         {:ok, call} <- call_opt(opts),
         :ok <- consented?(call),
         {:ok, _prompt} <- document_opt(opts, :prompt_file),
         {:ok, _card} <- document_opt(opts, :card_file) do
      :ok
    end
  end

  def validate_opts(opts), do: {:error, "expected a keyword list, got #{inspect(opts)}"}

  @impl true
  def rank(context, candidates, opts) do
    case Keyword.get(opts, :call, @default_call) do
      :off -> :fallback
      call -> ranked(call, context, candidates, opts)
    end
  end

  defp ranked(call, context, candidates, opts) do
    case forecast(call, context, opts) do
      {:ok, p_solve, features} ->
        decide(context, candidates, opts, p_solve, features, resolved_threshold(opts))

      {:error, reason, features} ->
        fallback(candidates, opts, features, reason)
    end
  end

  # --- the two call paths ---------------------------------------------------

  defp forecast(_call, %{key_role: role}, _opts) when is_binary(role) and role != "" do
    # The judge call is itself a gateway request on a role key. Classifying it
    # would ask the judge whether the efficient tier can answer the judge —
    # and then ask that question about *that* request, and so on. Every role,
    # not only `routing`: extraction, classification and Ask all loop back
    # through the same front door and none of them is a task to forecast.
    {:error, {:ixway_role_key, role}, %{key_role: role}}
  end

  defp forecast(_call, %{task_signals: %{private: true}}, _opts),
    do: {:error, :privacy_mode, %{}}

  defp forecast(_call, %{session_id: nil}, _opts), do: {:error, :no_session_id, %{}}

  defp forecast(:deferred, context, _opts) do
    case Cache.lookup(context.session_id, context.intent.name) do
      {:ok, verdict, written_at_ms, source} -> cached(verdict, written_at_ms, source)
      :none -> {:error, :no_cached_verdict, %{}}
    end
  end

  defp forecast(:blocking, context, opts) do
    case Cache.lookup(context.session_id, context.intent.name) do
      {:ok, verdict, written_at_ms, source} -> cached(verdict, written_at_ms, source)
      :none -> first_request(context, opts)
    end
  end

  defp cached(verdict, written_at_ms, source) do
    features = %{
      source: source,
      cache_age_ms: age_ms(written_at_ms),
      decision_source: :cached_forecast
    }

    case verdict do
      {:ok, p_solve} -> {:ok, p_solve, features}
      {:error, reason} -> {:error, {:cached_error, reason}, features}
    end
  end

  # ADR-0089 decision 5 and the second half of decision 4's consent: the
  # setting is re-read here rather than trusted from intent load, because an
  # operator turning consent off wants it off now, on live sessions, not at
  # the next reload.
  defp first_request(context, opts) do
    if on_path?() do
      call_judge(context, opts)
    else
      {:error, {:consent_withdrawn, @on_path_setting}, %{}}
    end
  end

  defp call_judge(context, opts) do
    with {:ok, documents} <- documents(opts),
         {:ok, ask} <- ask_from_body(context.parsed_body) do
      client = Keyword.get(opts, :client, @default_client)
      features = %{source: :blocking, cache_age_ms: 0, decision_source: :blocking_forecast}

      ask
      |> client.forecast(judge_opts(opts, documents, :blocking))
      |> record(context, features)
    else
      {:error, reason} -> {:error, reason, %{}}
    end
  end

  # The one write that makes blocking affordable (ADR-0089 decision 4): a
  # session's first request pays the judge, every later turn reads this back.
  # The failure is written too — a judge that times out must not re-cost that
  # timeout on every turn of the session.
  defp record({:ok, %{p_solve: p_solve} = forecast}, context, features) do
    Cache.put(context.session_id, context.intent.name, {:ok, p_solve}, :blocking)
    {:ok, p_solve, Map.put(features, :crux, forecast.crux)}
  end

  defp record({:error, reason}, context, features) do
    Cache.put(context.session_id, context.intent.name, {:error, reason}, :blocking)
    {:error, {:client_error, reason}, features}
  end

  # `Ask.from_body/1` returns a bare `:error`; every other step in the `with`
  # returns a tagged one, and this is where they meet.
  defp ask_from_body(parsed_body) do
    case Ask.from_body(parsed_body) do
      {:ok, ask} -> {:ok, ask}
      :error -> {:error, :no_ask_in_body}
    end
  end

  # --- the verdict ----------------------------------------------------------

  defp decide(context, candidates, opts, p_solve, features, threshold) do
    capable = Keyword.get(opts, :capable, @default_capable)
    efficient = Keyword.get(opts, :efficient, @default_efficient)

    verdict = if p_solve >= threshold, do: :efficient, else: :capable
    tiers = partition(candidates, classes_by_target(context.candidate_states), capable, efficient)

    case Map.fetch!(tiers, verdict) do
      [] ->
        fallback(candidates, opts, features, {:tier_not_in_candidates, verdict})

      _present ->
        {:ranked, order(tiers, verdict),
         replay_map(features, p_solve, threshold, verdict, opts, tiers)}
    end
  end

  @doc """
  Re-derives the verdict from the forecast this strategy already recorded
  (ADR-0085 decision 1).

  The judge never runs here. What is on the record is `p_solve`, and
  comparing it to a threshold is the whole of this strategy's ranking rule —
  so a replay under the recorded threshold reproduces the recorded verdict,
  and a replay under a different one is a threshold sweep rather than a fresh
  judge call charged to last week's turn. Everything after the verdict is
  `rank/3`'s own code: the tiers come from `context.candidate_states`, which
  *is* recorded.

  A record with no `p_solve` on it — one some other strategy ranked, one this
  strategy fell back on, or the router's own fallback replay — declines, and
  `mix ixway.routing.eval` counts that rather than scoring it as declared
  order.
  """
  @impl true
  def replay(recorded, context, candidates, opts) when is_map(recorded) do
    with {:ok, p_solve} <- recorded_p_solve(recorded),
         {:ok, threshold} <- threshold_opt(opts) do
      # A tier the recorded decision had and this candidate list does not is
      # not this strategy declining; it is the evaluator handing it a
      # different pool, and `decide/6` records the same fallback `rank/3`
      # would have.
      decide(
        context,
        candidates,
        opts,
        p_solve,
        %{
          replayed: true,
          source: recorded_source(recorded),
          decision_source: :replayed_forecast
        },
        # Replay is an offline experiment. Its explicitly merged options
        # are the experiment, so a live operator override must not silently
        # change a threshold sweep. `rank/3` still resolves the live layer.
        threshold
      )
    else
      _missing_or_invalid ->
        :fallback
    end
  end

  def replay(_recorded, _context, _candidates, _opts), do: :fallback

  defp recorded_p_solve(recorded) do
    case recorded |> Map.get("feature_values", %{}) |> feature("p_solve") do
      value when is_number(value) and value >= 0 and value <= 1 -> {:ok, value * 1.0}
      _absent_or_malformed -> :error
    end
  end

  defp recorded_source(recorded),
    do: recorded |> Map.get("feature_values", %{}) |> feature("source")

  defp feature(features, key) when is_map(features), do: Map.get(features, key)
  defp feature(_features, _key), do: nil

  # --- tiers (the same partition Stage makes, for the same reason) -----------

  defp classes_by_target(states) when is_list(states) do
    Map.new(states, fn state ->
      {{state["backend"], state["model"]}, class_atom(state["capability_class"])}
    end)
  end

  defp classes_by_target(_states), do: %{}

  defp class_atom(class) when class in @classes, do: class
  defp class_atom("light"), do: :light
  defp class_atom("standard"), do: :standard
  defp class_atom("frontier"), do: :frontier
  defp class_atom(_other), do: nil

  defp partition(candidates, classes, capable, efficient) do
    Enum.reduce(candidates, %{capable: [], efficient: [], unclassed: []}, fn target, acc ->
      case Map.get(classes, {target.backend, target.model}) do
        ^capable -> %{acc | capable: [target | acc.capable]}
        ^efficient -> %{acc | efficient: [target | acc.efficient]}
        _neither -> %{acc | unclassed: [target | acc.unclassed]}
      end
    end)
    |> Map.new(fn {tier, targets} -> {tier, Enum.reverse(targets)} end)
  end

  defp order(tiers, :capable), do: tiers.capable ++ tiers.efficient ++ tiers.unclassed
  defp order(tiers, :efficient), do: tiers.efficient ++ tiers.capable ++ tiers.unclassed

  # --- replay ---------------------------------------------------------------

  defp replay_map(features, p_solve, threshold, verdict, opts, tiers) do
    %{
      strategy: "classifier",
      version: @version,
      feature_values:
        features
        |> Map.delete(:decision_source)
        |> Map.merge(common_features(opts))
        |> Map.merge(%{
          p_solve: p_solve,
          threshold: threshold,
          capable_candidates: length(tiers.capable),
          efficient_candidates: length(tiers.efficient),
          unclassed_candidates: length(tiers.unclassed)
        }),
      scores: scores(tiers, p_solve),
      verdict: verdict,
      # Where the forecast this decision ranked on came from — the distinction
      # `mix ixway.routing.eval` needs to tell a judge call apart from a memory
      # read of one, since both rank identically and only one of them cost
      # money.
      decision_source: Map.get(features, :decision_source, :forecast),
      fallback: nil
    }
  end

  defp fallback(candidates, opts, features, reason) do
    {:ranked, candidates,
     %{
       strategy: "classifier",
       version: @version,
       feature_values:
         features
         |> Map.delete(:decision_source)
         |> Map.merge(common_features(opts))
         |> Map.merge(%{p_solve: nil, threshold: nil}),
       scores: [],
       verdict: nil,
       decision_source: nil,
       fallback: reason
     }}
  end

  # On every decision this strategy records, ranked or fallen back: the judge
  # that was configured, the mode it was asked in, the revisions of the two
  # files that would have prompted it, and the revision of the projection that
  # produced the text it read (ADR-0089 decision 2 — a changed card must be a
  # visible change in the evidence — and that record's correction,
  # which makes a corrected projection one too).
  defp common_features(opts) do
    %{
      call: Keyword.get(opts, :call, @default_call),
      model: Keyword.get(opts, :model),
      ask_revision: Ask.ask_revision()
    }
    |> Map.merge(document_revisions(opts))
  end

  # Signed on the efficient tier's own axis: a high `p_solve` is a high score
  # for the efficient candidates and its complement for the capable ones, so a
  # reader sees the forecast rather than the ranking it produced.
  defp scores(tiers, p_solve) do
    Enum.map(tiers.efficient, &%{target: &1, score: p_solve}) ++
      Enum.map(tiers.capable, &%{target: &1, score: 1.0 - p_solve}) ++
      Enum.map(tiers.unclassed, &%{target: &1, score: 0.0})
  end

  # --- documents ------------------------------------------------------------

  @doc false
  @spec documents(keyword()) ::
          {:ok, %{prompt: Document.t(), card: Document.t()}} | {:error, term()}
  def documents(opts) do
    with {:ok, prompt} <- loaded(opts, :prompt_file),
         {:ok, card} <- loaded(opts, :card_file) do
      {:ok, %{prompt: prompt, card: card}}
    end
  end

  defp loaded(opts, key) do
    case Document.fetch(Keyword.get(opts, key, "")) do
      {:ok, document} -> {:ok, document}
      :error -> {:error, {:document_not_loaded, key}}
    end
  end

  # The revisions belong on every decision, including one ranked from a cache
  # read that never touched a file. A miss records `nil` rather than raising:
  # this is a replay field, not a routing input.
  defp document_revisions(opts) do
    case documents(opts) do
      {:ok, %{prompt: prompt, card: card}} ->
        %{prompt_revision: prompt.revision, card_revision: card.revision}

      {:error, _not_loaded} ->
        %{prompt_revision: nil, card_revision: nil}
    end
  end

  defp judge_opts(opts, documents, call) do
    opts
    |> Keyword.put(:prompt, documents.prompt)
    |> Keyword.put(:card, documents.card)
    |> Keyword.put(:timeout_ms, timeout_ms(call))
  end

  # --- settings -------------------------------------------------------------

  # Only an operator's own value overrides the intent: the store and the
  # environment are choices somebody made, the default is this module's own
  # and would silently outrank the intent's declared opts if it counted.
  defp resolved_threshold(opts) do
    {:ok, declared} = threshold_opt(opts)

    case Settings.resolve(@threshold_setting) do
      {:ok, %{value: value, source: source}}
      when source in [:environment, :store] and is_number(value) and value >= 0 and value <= 1 ->
        value * 1.0

      _default_or_unset ->
        declared
    end
  end

  defp resolved_timeout(setting_key, default) do
    case Settings.resolve(setting_key) do
      {:ok, %{value: value, source: source}}
      when source in [:environment, :store] and is_integer(value) and value > 0 ->
        value

      _default_or_unset ->
        default
    end
  end

  defp age_ms(written_at_ms), do: max(System.system_time(:millisecond) - written_at_ms, 0)

  # --- opt validation -------------------------------------------------------

  defp known_keys(opts) do
    case Enum.reject(Keyword.keys(opts), &(&1 in @known_opts)) do
      [] -> :ok
      unknown -> {:error, "unknown option(s) #{inspect(unknown)}"}
    end
  end

  defp model_opt(opts) do
    case Keyword.get(opts, :model) do
      model when is_binary(model) and model != "" ->
        {:ok, model}

      other ->
        {:error, "model is required and must be a non-empty string, got #{inspect(other)}"}
    end
  end

  defp client_opt(opts) do
    case Keyword.get(opts, :client, @default_client) do
      module when is_atom(module) ->
        if Code.ensure_loaded?(module) and function_exported?(module, :forecast, 2) do
          {:ok, module}
        else
          {:error,
           "client #{inspect(module)} does not implement Ixway.Gateway.Routing.Classifier.Client"}
        end

      other ->
        {:error, "client must be a module atom, got #{inspect(other)}"}
    end
  end

  # The default client is a same-node authenticated call. Its explicit URL
  # therefore belongs to intent-load validation, not a recurring fallback on
  # every classified request. Alternate clients own their own configuration.
  defp client_config(Client.Loopback), do: Client.Loopback.validate_config()
  defp client_config(_client), do: :ok

  defp class_opt(opts, key, default) do
    case Keyword.get(opts, key, default) do
      class when class in @classes -> {:ok, class}
      other -> {:error, "#{key} must be one of #{inspect(@classes)}, got #{inspect(other)}"}
    end
  end

  defp distinct(class, class), do: {:error, "capable and efficient must name different classes"}
  defp distinct(_capable, _efficient), do: :ok

  defp threshold_opt(opts) do
    case Keyword.get(opts, :threshold, @default_threshold) do
      value when is_number(value) and value >= 0 and value <= 1 ->
        {:ok, value * 1.0}

      other ->
        {:error, "threshold must be a number in 0.0..1.0, got #{inspect(other)}"}
    end
  end

  defp call_opt(opts) do
    case Keyword.get(opts, :call, @default_call) do
      call when call in @call_modes -> {:ok, call}
      other -> {:error, "call must be one of #{inspect(@call_modes)}, got #{inspect(other)}"}
    end
  end

  # ADR-0089 decision 5, the boot half. A model call on the request path is
  # the operator's decision to make and it defaults to no, so an intent
  # declaring `:blocking` while the setting is false is a misconfiguration
  # that must fail where the operator can see it — naming the setting, because
  # a refusal that does not say what to turn on is a puzzle.
  defp consented?(:blocking) do
    if on_path?() do
      :ok
    else
      {:error,
       "call: :blocking puts a model call on the request path and #{@on_path_setting} is false; " <>
         "set #{@on_path_setting} to true to consent to it (ADR-0089)"}
    end
  end

  defp consented?(_call), do: :ok

  defp document_opt(opts, key) do
    case Document.load(Keyword.get(opts, key)) do
      {:ok, document} -> {:ok, document}
      {:error, message} -> {:error, "#{key}: #{message}"}
    end
  end
end
