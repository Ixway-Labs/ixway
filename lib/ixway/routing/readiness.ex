defmodule Ixway.Routing.Readiness do
  @moduledoc """
  Whether a routing strategy can decide for a profile on this gateway today
  (ADR-0249 decision 3), and what each of the profile's models has going for
  it.

  It reads what the router itself would read, never Postgres and never a
  model: the capability, latency, score, cooldown and price tables in ETS,
  settings through their cache, the strategies' caches, and the compiled
  economic plans. It runs for the profile editor, off the request path, and
  works on a *draft*: the profile as the topology document spells it
  (string keys), saved or not. So it can say "cannot decide yet" for a
  latency objective before anyone saves one.

  ## The four answers

    * `:ready` — the strategy has what it needs to decide.
    * `:limited` — it decides, but not on every request: a session's first
      request has no cached verdict yet, or one class has no model, so the
      requests that would go to it do not.
    * `:needs_options` — a required option is unset, so readiness cannot be
      read until it is chosen.
    * `:cannot_decide` — it declines or falls back on every request until the
      named condition holds. An Enforced profile in this state decides
      nothing.

  Each reason carries a code, a sentence, the `Ixway.Docs` section that
  explains it, and `fix`: where the missing thing is configured, which the
  editor turns into a link. The sentences describe this node's state:
  latency samples, caches and pins are per node.
  """

  alias Ixway.Gateway.{
    Backend,
    CapabilityScores,
    ModelCatalog,
    Registry,
    RollingLatency,
    SpeedEstimate
  }

  alias Ixway.Gateway.Capability, as: Classes

  alias Ixway.Gateway.Routing.{
    CacheShadow,
    Capability,
    Catalog,
    Classifier,
    Declared,
    Economic,
    Escalation,
    External,
    Live,
    PlanCache,
    Pool,
    Stage,
    SystemOne,
    TaskIntent
  }

  alias Ixway.Gateway.Intent
  alias Ixway.Gateway.Routing.Classifier.Document
  alias Ixway.Gateway.Routing.External.Client.HTTP, as: ExternalClient
  alias Ixway.Operator.{GatewayConfig, Settings}
  alias Ixway.Pricing.Table, as: PricingTable
  alias Ixway.Routing.{Compiler, Planner}
  alias Ixway.Routing.Intelligence.Cards, as: JudgeCards
  alias Ixway.Routing.Intelligence.Config, as: JudgeConfig

  @type status :: :ready | :limited | :needs_options | :cannot_decide

  @typedoc """
  `fix` names where the missing thing is configured: `:pricing`,
  `:model_specs`, `:judges`, `:routing_policy` (the classifier's consent),
  `:task_intent_consent` (Task intent's), `:options`, or `nil` when
  only the guide can help (application configuration, a `mix` task, or
  traffic that has not arrived yet).
  """
  @type reason :: %{code: atom(), text: String.t(), doc: String.t(), fix: atom() | nil}

  @type t :: %{status: status(), reasons: [reason()], notes: [reason()]}

  @type target :: %{
          backend: String.t(),
          model: String.t(),
          class: :light | :standard | :frontier | nil,
          local: boolean(),
          enabled: boolean(),
          price: :priced | :subscription | :unpriced,
          cooling_ms: non_neg_integer(),
          latency: map() | nil,
          speed: SpeedEstimate.t()
        }

  @classes ~w(light standard frontier)
  @per_turn [Stage, Pool, Live, Economic, Capability, External, Classifier, Escalation, SystemOne]

  @doc "Readiness of every shipped strategy for `profile`, keyed by module."
  @spec all(profile :: map(), opts_by_module :: %{module() => map()}) :: %{module() => t()}
  def all(profile, opts_by_module \\ %{}) do
    targets = primary_targets(profile)

    Map.new(Catalog.strategies(), fn module ->
      opts = Map.get(opts_by_module, module) || defaults(module)
      {module, evaluate(module, opts, profile, targets)}
    end)
  end

  @doc """
  Readiness of one strategy, `module` with document-form `opts`, for
  `profile`.
  """
  @spec check(module :: module(), opts :: map(), profile :: map()) :: t()
  def check(module, opts, profile), do: evaluate(module, opts, profile, primary_targets(profile))

  defp primary_targets(profile) do
    reserved = Map.values(profile["fallbacks"] || %{})

    for target <- targets(profile),
        %{"backend" => target.backend, "model" => target.model} not in reserved,
        do: target
  end

  @doc "The option values a strategy starts from: its schema's defaults, as the document spells them."
  @spec defaults(module :: module()) :: map()
  def defaults(module) do
    for %{key: key, default: default} <- Catalog.options(module),
        not is_nil(default),
        into: %{},
        do: {Atom.to_string(key), default}
  end

  @doc """
  What the editor shows for each of the profile's models: its declared
  class, location, whether it is enabled, priced and cooling down, and its
  recent latency on this node.
  """
  @spec targets(profile :: map()) :: [target()]
  def targets(profile) do
    served = served()
    now = DateTime.utc_now()

    for %{"backend" => backend, "model" => model} <- List.wrap(profile["targets"]) do
      registered = Registry.backend(backend)

      %{
        backend: backend,
        model: model,
        class: Classes.describe(backend, model).class,
        local: local?(registered),
        enabled: enabled?(registered, model, served),
        price: price(registered, backend, model, now),
        cooling_ms: Registry.cooldown_remaining_ms(backend),
        latency: latency(backend, model),
        speed: SpeedEstimate.lookup(backend, model),
        fallback_for:
          for(
            {trigger, %{"backend" => ^backend, "model" => ^model}} <- profile["fallbacks"] || %{},
            do: trigger
          )
      }
    end
  end

  defp served do
    for {model, backends} <- ModelCatalog.models_by_backend(),
        backend <- backends,
        into: MapSet.new(),
        do: {backend, model}
  end

  defp local?({:ok, backend}), do: Backend.local?(backend)
  defp local?(:error), do: false

  defp enabled?({:ok, %{id: id, lifecycle: :ready}}, model, served),
    do: MapSet.member?(served, {id, model})

  defp enabled?(_registered, _model, _served), do: false

  defp price({:ok, %{subscription: subscription}}, _backend, _model, _now)
       when is_map(subscription),
       do: :subscription

  defp price(_registered, backend, model, now) do
    with {:ok, _} <- PricingTable.resolve(model, "input", now, backend),
         {:ok, _} <- PricingTable.resolve(model, "output", now, backend) do
      :priced
    else
      _ -> :unpriced
    end
  end

  # Live ranks a request on the mode it arrives in; either measured mode is
  # enough for the editor to call a model measured.
  defp latency(backend, model) do
    case RollingLatency.lookup(backend, model, true) do
      {:ok, stats} ->
        Map.put(stats, :stream, true)

      :unknown ->
        case RollingLatency.lookup(backend, model, false) do
          {:ok, stats} -> Map.put(stats, :stream, false)
          :unknown -> nil
        end
    end
  end

  # ── Per strategy ──────────────────────────────────────────────────────

  defp evaluate(module, opts, profile, targets) do
    doc = Catalog.readiness_doc(module)

    case missing(module, opts) do
      [] ->
        # A strategy's own checks can add a note, which never sets the status.
        {noted, reasons} =
          Enum.split_with(reasons(module, opts, profile, targets), &(&1.severity == :note))

        notes = noted ++ notes(module, opts, profile) ++ capture_notes(module, opts)
        %{status: status(reasons), reasons: reasons, notes: notes}

      required ->
        labels = Enum.map_join(required, ", ", &String.downcase(&1.label))

        %{
          status: :needs_options,
          reasons: [reason(:options_missing, :needs, "Choose: #{labels}.", doc, :options)],
          notes: []
        }
    end
  end

  defp missing(module, opts) do
    for %{key: key, required: true} = option <- Catalog.options(module),
        opts[Atom.to_string(key)] in [nil, ""],
        do: option
  end

  defp status(reasons) do
    cond do
      Enum.any?(reasons, &(&1.severity == :cannot)) -> :cannot_decide
      Enum.any?(reasons, &(&1.severity == :limited)) -> :limited
      true -> :ready
    end
  end

  defp latency_reasons(opts, targets) do
    doc = Catalog.readiness_doc(Live)
    unmeasured = Enum.count(targets, &is_nil(&1.latency))

    latency =
      if unmeasured > 0,
        do: [
          reason(
            :no_latency_samples,
            :cannot,
            "#{unmeasured} of #{length(targets)} #{models(length(targets))} " <>
              "#{have(unmeasured)} no recent latency samples here (five, one within two minutes).",
            doc,
            nil
          )
        ],
        else: []

    latency ++
      if opts["objective"] == "cost",
        do: unpriced(Enum.count(targets, &(&1.price != :priced)), "", doc),
        else: []
  end

  # The speed objectives rank on history and declarations too, so a model
  # only blocks them when nothing at all is known about its speed.
  @stale_speed_days 30

  defp speed_reasons(objective, targets) do
    doc = Catalog.readiness_doc(Live)
    total = length(targets)

    {unknown, missing} =
      if objective == "completion",
        do:
          {Enum.count(
             targets,
             &(is_nil(&1.speed.output_tps.value) or
                 is_nil(&1.speed.ttft_ms.value))
           ), "measured or declared output rate and first-byte time"},
        else:
          {Enum.count(targets, &is_nil(&1.speed.output_tps.value)),
           "measured or declared output rate"}

    blocking =
      if unknown > 0,
        do: [
          reason(
            :no_speed_evidence,
            :cannot,
            "#{unknown} of #{total} #{models(total)} #{have(unknown)} no #{missing}.",
            doc,
            :model_specs
          )
        ],
        else: []

    blocking ++ stale_speed(targets, doc)
  end

  defp stale_speed(targets, doc) do
    cutoff = System.system_time(:second) - @stale_speed_days * 86_400

    stale =
      Enum.count(targets, fn %{speed: %{output_tps: metric}} ->
        metric.source == :baseline and is_integer(metric.newest_at) and metric.newest_at < cutoff
      end)

    if stale > 0,
      do: [
        reason(
          :stale_speed_evidence,
          :note,
          "#{stale} #{models(stale)} #{rank_verb(stale)} on output rates measured more than " <>
            "#{@stale_speed_days} days ago.",
          doc,
          nil
        )
      ],
      else: []
  end

  defp rank_verb(1), do: "ranks"
  defp rank_verb(_count), do: "rank"

  defp reason(code, severity, text, doc, fix),
    do: %{code: code, severity: severity, text: text, doc: doc, fix: fix}

  defp reasons(Declared, _opts, _profile, _targets), do: []

  defp reasons(Stage, opts, _profile, targets), do: tier_reasons(opts, targets, Stage)

  defp reasons(Pool, opts, _profile, targets) do
    if opts["objective"] == "remaining_quota" and
         not Enum.any?(targets, &(&1.price == :subscription)),
       do: [
         reason(
           :no_quota,
           :limited,
           "No model reports subscription quota, so it ranks in declared order.",
           Catalog.readiness_doc(Pool),
           nil
         )
       ],
       else: []
  end

  defp reasons(Live, opts, _profile, targets) do
    if opts["objective"] in Live.speed_objectives(),
      do: speed_reasons(opts["objective"], targets),
      else: latency_reasons(opts, targets)
  end

  defp reasons(Economic, _opts, profile, targets) do
    doc = Catalog.readiness_doc(Economic)
    declared = Settings.value!("routing.profiles")
    undeclared = Enum.reject(targets, &Map.has_key?(declared, "#{&1.backend}/#{&1.model}"))

    performance =
      if undeclared == [],
        do: [],
        else: [
          reason(
            :no_declared_performance,
            :cannot,
            "#{length(undeclared)} of #{length(targets)} #{models(length(targets))} " <>
              "#{have(length(undeclared))} no declared performance in Model specs.",
            doc,
            :model_specs
          )
        ]

    now = DateTime.utc_now(:second)

    {local, cloud} =
      targets
      |> Enum.reject(
        &Compiler.cost_known?(
          Planner.cost_fact(&1, Map.get(declared, "#{&1.backend}/#{&1.model}", %{}), now)
        )
      )
      |> Enum.split_with(& &1.local)

    performance ++
      unpriced(length(cloud), "cloud ", doc) ++ uncosted(local, doc) ++ plan(profile, doc)
  end

  defp reasons(Capability, opts, _profile, targets) do
    unscored =
      Enum.count(targets, fn target ->
        CapabilityScores.lookup(
          target.model,
          opts["task_class"],
          opts["complexity_level"] || "routine"
        ) == :none
      end)

    if unscored > 0,
      do: [
        reason(
          :unscored,
          :cannot,
          "Stands aside: #{unscored} of #{length(targets)} #{models(length(targets))} " <>
            "#{have(unscored)} no benchmark score for this kind of work.",
          Catalog.readiness_doc(Capability),
          nil
        )
      ],
      else: []
  end

  defp reasons(CacheShadow, _opts, profile, _targets) do
    if profile["mode"] == "enforce",
      do: [
        reason(
          :shadow_only,
          :cannot,
          "Cannot be Enforced; it only records.",
          Catalog.readiness_doc(CacheShadow),
          nil
        )
      ],
      else: []
  end

  defp reasons(External, opts, profile, _targets) do
    doc = Catalog.readiness_doc(External)

    configured =
      case ExternalClient.config(:base_url) do
        url when is_binary(url) and url != "" ->
          []

        _unset ->
          [
            reason(
              :router_not_configured,
              :cannot,
              "No router is configured: set its base URL in application configuration.",
              doc,
              nil
            )
          ]
      end

    warm =
      if opts["call"] in [nil, "advisory"] and
           External.Cache.count(profile["name"] || "") == 0,
         do: [
           reason(
             :advisory_cold,
             :limited,
             "No cached verdicts yet: each session's first request falls back.",
             doc,
             nil
           )
         ],
         else: []

    # Its classes feed the router's generated configuration; the strategy
    # follows the router's verdict and never ranks by class itself.
    configured ++ warm
  end

  defp reasons(Classifier, opts, _profile, targets) do
    doc = Catalog.readiness_doc(Classifier)

    call =
      case opts["call"] || "deferred" do
        "off" ->
          [reason(:call_off, :cannot, "Call is off, so it declines.", doc, :options)]

        "blocking" ->
          if Classifier.on_path?(),
            do: [],
            else: [
              reason(
                :blocking_without_consent,
                :cannot,
                "Allow blocking classification is off. Turn it on to let the first request wait for a judge.",
                "judges-and-experiments#classifier-judge",
                :routing_policy
              )
            ]

        _deferred ->
          [
            reason(
              :first_request,
              :limited,
              "Deferred: each session's first request falls back until its forecast is cached.",
              "judges-and-experiments#classifier-judge",
              nil
            )
          ]
      end

    call ++
      documents(opts, ["prompt_file", "card_file"], doc) ++
      judge_model(opts, doc) ++ tier_reasons(opts, targets, Classifier)
  end

  defp reasons(Escalation, opts, _profile, targets) do
    doc = Catalog.readiness_doc(Escalation)

    call =
      if (opts["call"] || "off") == "off",
        do: [reason(:call_off, :cannot, "Call is off, so it declines.", doc, :options)],
        else: [
          reason(
            :first_request,
            :limited,
            "Sessions start on the Starts on class until a judge latches one.",
            "judges-and-experiments#escalation-judge",
            nil
          )
        ]

    call ++
      documents(opts, ["prompt_file"], doc) ++
      judge_model(opts, doc) ++ tier_reasons(opts, targets, Escalation)
  end

  defp reasons(SystemOne, opts, profile, targets) do
    doc = Catalog.readiness_doc(SystemOne)

    judge =
      case JudgeConfig.fetch(opts["profile"]) do
        {:error, _} ->
          [reason(:judge_missing, :cannot, "That judge is not configured.", doc, :judges)]

        {:ok, %{"enabled" => enabled} = judge} ->
          [
            !enabled &&
              reason(:judge_disabled, :cannot, "The judge is turned off.", doc, :judges),
            !JudgeConfig.allowed?(judge, profile["residency"]) &&
              reason(
                :judge_residency,
                :cannot,
                "This profile runs locally only, and the judge is not declared local.",
                doc,
                :judges
              ),
            cards(judge, opts, targets, doc)
          ]
          |> List.flatten()
          |> Enum.filter(& &1)
      end

    judge ++
      [
        reason(
          :first_request,
          :limited,
          "Each session's first request has no judgment yet and falls back.",
          doc,
          nil
        )
      ] ++ tier_reasons(opts, targets, SystemOne)
  end

  # A stated task and the sub-agent signal always decide. A named judge
  # adds judged and carried labels (ADR-0287); what keeps it from deciding
  # is said as plainly as System One's own judge reasons are.
  defp reasons(TaskIntent, opts, profile, targets) do
    doc = Catalog.readiness_doc(TaskIntent)
    tasks = if is_list(opts["tasks"]), do: opts["tasks"], else: []
    pool = MapSet.new(targets, &{&1.backend, &1.model})

    outside =
      for task <- tasks,
          is_map(task),
          target <- List.wrap(task["targets"]),
          is_map(target),
          not MapSet.member?(pool, {target["backend"], target["model"]}),
          do: "#{task["name"]}: #{target["backend"]}/#{target["model"]}"

    ([
       outside != [] &&
         reason(
           :task_target_outside,
           :cannot,
           "A task names a model that is not one of this profile's models: " <>
             Enum.join(outside, ", ") <> ".",
           doc,
           :options
         )
     ] ++
       task_discovery(opts, tasks, profile, doc) ++
       [
         profile["pin"] in [true, "true"] &&
           reason(
             :task_pinned,
             :note,
             "The session pin is on and kept per task: each task's first request in a session " <>
               "chooses that task's model for the rest of it.",
             doc,
             nil
           )
       ])
    |> Enum.filter(& &1)
  end

  defp task_discovery(opts, tasks, profile, doc) do
    judge = opts["judge"]
    discovery = opts["discovery"] || "deferred"

    cond do
      judge in [nil, ""] ->
        [
          task_stated_only(doc),
          discovery == "blocking" &&
            reason(
              :task_blocking_without_judge,
              :note,
              "Discovery is Before the first request, but no judge is named, so nothing is judged.",
              doc,
              :options
            )
        ]

      discovery == "off" ->
        [task_stated_only(doc)]

      true ->
        task_judge(judge, discovery, tasks, profile, doc)
    end
  end

  defp task_stated_only(doc),
    do:
      reason(
        :task_stated_only,
        :limited,
        "Only a request that states its task (x-ixway-task) or comes from a sub-agent " <>
          "takes a task's models; every other request keeps declared order.",
        doc,
        nil
      )

  defp task_judge(judge, discovery, tasks, profile, doc) do
    judgeable =
      Enum.count(tasks, &(is_map(&1) and &1["name"] != TaskIntent.subagent()))

    case JudgeConfig.fetch(judge) do
      {:error, _} ->
        [reason(:judge_missing, :cannot, "That judge is not configured.", doc, :judges)]

      {:ok, %{"enabled" => enabled} = profile_judge} ->
        [
          !enabled && reason(:judge_disabled, :cannot, "The judge is turned off.", doc, :judges),
          !JudgeConfig.allowed?(profile_judge, profile["residency"]) &&
            reason(
              :judge_residency,
              :cannot,
              "This profile runs locally only, and the judge is not declared local.",
              doc,
              :judges
            ),
          judgeable == 0 &&
            reason(
              :task_nothing_to_judge,
              :limited,
              "Every task is the sub-agent lane, so the judge has no task to choose.",
              doc,
              :options
            ),
          task_first_request(discovery, doc)
        ]
    end
  end

  defp task_first_request("blocking", doc) do
    if TaskIntent.on_path?(),
      do:
        reason(
          :task_blocking_latency,
          :note,
          "A session's first request on a new ask waits for the judge, up to " <>
            "#{TaskIntent.blocking_timeout_ms()} ms, and falls back if it does not answer.",
          doc,
          nil
        ),
      else:
        reason(
          :blocking_without_consent,
          :limited,
          "Allow blocking task judging is off. A first request without a judgment uses the fallback.",
          doc,
          :task_intent_consent
        )
  end

  defp task_first_request(_deferred, doc),
    do:
      reason(
        :first_request,
        :limited,
        "A session's first request on a new task has no judgment yet: it keeps declared " <>
          "order, or the session's carried task, until the judge has read it.",
        doc,
        nil
      )

  defp cards(judge, opts, targets, doc) do
    if (opts["purpose"] || "answer") in ["task", "combined"] do
      cards = JudgeCards.resolve(judge, targets)
      ids = Enum.uniq(Enum.map(targets, &JudgeConfig.target_id/1))
      uncarded = Enum.count(ids, &(not Map.has_key?(cards, &1)))
      generated = Enum.count(cards, fn {_id, card} -> card.source != :judge end)

      [
        uncarded > 0 &&
          reason(
            :cards_missing,
            :cannot,
            "#{uncarded} of #{length(ids)} #{models(length(ids))} " <>
              "#{have(uncarded)} no capability card: no card on the judge, the model's " <>
              "spec or the bundled catalogue.",
            doc,
            :judges
          ),
        generated > 0 &&
          reason(
            :cards_generated,
            :note,
            "#{generated} of #{length(ids)} capability #{cards_word(length(ids))} " <>
              "#{are(generated)} generated from the model's spec or the bundled catalogue. " <>
              "A card written on the judge replaces a generated one.",
            doc,
            :judges
          )
      ]
    end
  end

  defp cards_word(1), do: "card"
  defp cards_word(_), do: "cards"
  defp are(1), do: "is"
  defp are(_), do: "are"

  # A two-class strategy with one class empty still decides on some
  # requests. What happens on the others depends on the strategy.
  defp tier_reasons(opts, targets, module) do
    classes = MapSet.new(targets, &(&1.class && Atom.to_string(&1.class)))

    for {key, code, default, role} <- [
          {"efficient", :no_efficient_model, "standard", "Starts on"},
          {"capable", :no_capable_model, "frontier", "Escalates to"}
        ],
        class = opts[key] || default,
        class in @classes,
        not MapSet.member?(classes, class) do
      reason(
        code,
        :limited,
        "No #{String.capitalize(class)} model for #{role}#{empty_class(module, key)}",
        Catalog.readiness_doc(module),
        nil
      )
    end
  end

  # Stage ranks the class that is present. The Classifier falls back when
  # its forecast picks the empty class, and Escalation when a session's class
  # is the empty one. System One judges answers only from Starts on, and an
  # escalation with no Escalates to model falls back.
  defp empty_class(Classifier, _key),
    do: "; when the forecast picks it, the request falls back to declared order."

  defp empty_class(Escalation, "efficient"),
    do: ", so a session not yet escalated falls back to declared order."

  defp empty_class(Escalation, "capable"),
    do: ", so an escalated session falls back to declared order."

  defp empty_class(SystemOne, "efficient"),
    do: ", so no answer is judged and answer escalation never applies."

  defp empty_class(SystemOne, "capable"),
    do: ", so an escalation falls back to the Without evidence order."

  defp empty_class(_module, _key), do: ", so the other class leads."

  defp unpriced(count, qualifier, doc) do
    if count > 0,
      do: [
        reason(
          :unpriced,
          :cannot,
          "#{count} #{qualifier}#{models(count)} " <>
            "#{if count == 1, do: "is", else: "are"} unpriced; an unknown price is never free.",
          doc,
          :pricing
        )
      ],
      else: []
  end

  # Economic reads the plan compiler's own cost check, so readiness names
  # every model the plan would refuse. A local model is costed by its declared
  # cost per second as often as by a price, so its fix is Model specs.
  defp uncosted(local, doc) do
    if local != [],
      do: [
        reason(
          :local_uncosted,
          :cannot,
          "#{length(local)} local #{models(length(local))} #{have(length(local))} no cost: " <>
            "declare a cost per second in Model specs, or price #{if length(local) == 1, do: "it", else: "them"}.",
          doc,
          :model_specs
        )
      ],
      else: []
  end

  # A plan is compiled each minute for a saved profile; a draft has none
  # until it is saved, and its signature changes with every edit.
  defp plan(profile, doc) do
    current =
      with {:ok, intent} <- intent(profile),
           {:ok, plan} <- PlanCache.get(intent.name) do
        plan["signature"] == Compiler.signature(intent)
      else
        _ -> false
      end

    if current,
      do: [],
      else: [
        reason(
          :plan_not_compiled,
          :cannot,
          "No current plan for these models and options; one compiles within a minute of saving.",
          doc,
          nil
        )
      ]
  end

  defp intent(profile) do
    document = %{"intents" => [profile]}

    case GatewayConfig.to_runtime!(document)[:intents] do
      [config] -> {:ok, Intent.from_config!(config)}
      _ -> :error
    end
  rescue
    ArgumentError -> :error
  end

  # A document is loaded when a profile naming it loads; a draft's new path
  # is checked only to see that it exists where a load would read it, never
  # loaded from here.
  defp documents(opts, keys, doc) do
    for key <- keys,
        path = opts[key],
        is_binary(path) and path != "",
        Document.fetch(path) == :error,
        # sobelow_skip ["Traversal.FileModule"]
        not File.regular?(Document.resolve(path)) do
      reason(:document_unreadable, :cannot, "#{path} cannot be read.", doc, :options)
    end
  end

  defp judge_model(opts, doc) do
    model = opts["model"]

    if is_binary(model) and model != "" and
         Registry.intelligence_target(model) == :error and
         not Map.has_key?(ModelCatalog.models_by_backend(), model),
       do: [
         reason(
           :judge_model_unserved,
           :cannot,
           "No provider serves the judge model #{model}.",
           doc,
           :model_specs
         )
       ],
       else: []
  end

  # ── Notes: true whatever the status ──────────────────────────────────

  defp notes(module, opts, profile) do
    cond do
      module not in @per_turn or profile["pin"] not in [true, "true"] ->
        []

      module == Escalation and opts["call"] == "deferred" ->
        [
          reason(
            :pinned_never_escalates,
            :note,
            "The session pin is on, so a session stays on Starts on and never escalates.",
            Catalog.readiness_doc(module),
            nil
          )
        ]

      first_request_falls_back?(module, opts) ->
        [
          reason(
            :pinned_first_request_falls_back,
            :note,
            "The session pin is on, and each session's first request falls back, " <>
              "so it never moves a session.",
            Catalog.readiness_doc(module),
            nil
          )
        ]

      true ->
        [
          reason(
            :pinned,
            :note,
            "The session pin is on, so it decides only each session's first request.",
            "routing-profiles#shadow-and-enforced",
            nil
          )
        ]
    end
  end

  # ADR-0283: a deferred judge reads each request from memory as it settles,
  # so it decides with capture off. What still needs stored bodies is said
  # here, on the profile, rather than discovered as fallbacks.
  defp capture_notes(module, opts) do
    if deferred_judge?(module, opts) and not Settings.value!("gateway.raw_capture") do
      [
        reason(
          :judged_from_memory,
          :note,
          "This installation stores no request bodies, so the judge reads each request " <>
            "from memory as it settles. A judgment still waiting after ten minutes or a " <>
            "restart falls back, and past requests cannot be judged again offline.",
          Catalog.readiness_doc(module),
          nil
        )
      ]
    else
      []
    end
  end

  defp deferred_judge?(SystemOne, _opts), do: true

  defp deferred_judge?(TaskIntent, opts),
    do: opts["judge"] not in [nil, ""] and (opts["discovery"] || "deferred") != "off"

  defp deferred_judge?(Escalation, opts), do: opts["call"] == "deferred"
  defp deferred_judge?(module, opts), do: first_request_falls_back?(module, opts)

  # The pin keeps the model a session's first request used. These never
  # decide a first request: their evidence comes from earlier requests.
  defp first_request_falls_back?(SystemOne, _opts), do: true
  defp first_request_falls_back?(Classifier, opts), do: (opts["call"] || "deferred") == "deferred"
  defp first_request_falls_back?(External, opts), do: (opts["call"] || "advisory") == "advisory"
  defp first_request_falls_back?(_module, _opts), do: false

  defp models(1), do: "model"
  defp models(_), do: "models"

  defp have(1), do: "has"
  defp have(_), do: "have"
end
