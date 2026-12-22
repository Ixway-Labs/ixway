defmodule Ixway.Routing.Intelligence.Worker do
  @moduledoc """
  Deferred ReqLLM evaluations. Durable, single-attempt claims fence duplicate
  spend across nodes. Abandoned claims remain pending; recovery is an explicit
  new profile epoch, never automatic inference retry. Offline work cannot
  publish live evidence. Only client-named sessions are evaluated, from the
  projection settlement held in memory or, failing that, the stored capture
  (ADR-0283).

  A Task intent profile with a judge schedules `kind` judgments here too
  (ADR-0287): one Choice over the profile's own tasks per ask, under the
  same claims, admission, billing and publication. Its jobs carry
  `strategy: "task_intent"`, so a System One campaign observing the same
  profile keeps its own jobs and configuration.
  """
  use Oban.Worker,
    queue: :system_one,
    max_attempts: 1,
    unique: [
      period: :infinity,
      fields: [:args],
      keys: [:request_id, :intent, :generation, :source],
      states: :incomplete
    ]

  import Ecto.Query
  alias Ixway.{Access, Commands}
  alias Ixway.Accounts.Scope
  alias Ixway.Gateway.{Budget, Fallback, Intent, Key, Keys, Registry}
  alias Ixway.Gateway.Routing.Classifier.Ask
  alias Ixway.Gateway.Routing.{SystemOne, TaskIntent}
  alias Ixway.Gateway.Routing.SystemOne.Observer
  alias Ixway.Observe.Extract.Eligibility
  alias Ixway.Observe.RequestRecord
  alias Ixway.Operator.{GatewayConfig, Settings}
  alias Ixway.Repo

  alias Ixway.Routing.Intelligence.Telemetry

  alias Ixway.Routing.Intelligence.{
    Admission,
    Billing,
    Campaign,
    Campaigns,
    Cards,
    Client,
    Config,
    Judgment,
    Policy,
    Projection,
    Questions,
    State
  }

  @doc "Schedules eligible deferred evaluation from an observed routing decision."
  @spec maybe_schedule(map()) :: non_neg_integer()
  def maybe_schedule(%{routing_decision: %{intent: _} = decision} = request) do
    if get_in(decision, [:feature_values, :system_one_observer]) ||
         get_in(decision, [:strategy, :replay, :strategy]) in ["system_one", "task_intent"] do
      id = if byte_size(request.id) == 16, do: Ecto.UUID.load!(request.id), else: request.id

      maybe_schedule(%{
        request
        | id: id,
          routing_decision: decision |> Jason.encode!() |> Jason.decode!()
      })
    else
      0
    end
  end

  def maybe_schedule(%{session_source: source, routing_decision: %{"intent" => name}} = request)
      when source in ["metadata", "client_header"] do
    if internal?(request),
      do: 0,
      else: system_one_job(request, name) + kind_job(request, name)
  end

  def maybe_schedule(_), do: 0

  defp system_one_job(request, name) do
    with true <- system_one_decision?(request.routing_decision),
         generation when is_binary(generation) <- features(request)["generation"],
         {:ok, _intent, _opts} <- configuration(name) do
      new(%{
        request_id: request.id,
        intent: name,
        generation: generation,
        scheduled_at: DateTime.to_iso8601(DateTime.utc_now())
      })
      |> Oban.insert!()

      1
    else
      _ -> 0
    end
  end

  # Everything a System One job was scheduled for before, less a Task
  # intent decision no System One campaign observed: its generation is the
  # task taxonomy's, never a System One one.
  defp system_one_decision?(decision),
    do:
      is_map(get_in(decision, ["feature_values", "system_one_observer"])) or
        get_in(decision, ["strategy", "replay", "strategy"]) != "task_intent"

  # A Task intent request asks for a judgment only when its judge was
  # consulted and this ask had none (`TaskIntent`'s `judge_wanted`).
  defp kind_job(request, name) do
    features = kind_features(request)

    with true <- features["judge_wanted"] == true,
         generation when is_binary(generation) <- features["evidence_generation"],
         {:ok, _intent, _opts} <- kind_configuration(name) do
      new(%{
        request_id: request.id,
        intent: name,
        generation: generation,
        strategy: "task_intent",
        scheduled_at: DateTime.to_iso8601(DateTime.utc_now())
      })
      |> Oban.insert!()

      1
    else
      _ -> 0
    end
  end

  defp kind_features(request) do
    case get_in(request.routing_decision || %{}, ["strategy", "replay"]) do
      %{"strategy" => "task_intent", "feature_values" => %{} = features} -> features
      _other -> %{}
    end
  end

  @doc "A Task intent profile whose judge is consulted, with its strategy opts."
  @spec kind_configuration(String.t()) :: {:ok, map(), keyword()} | {:error, atom()}
  def kind_configuration(name), do: kind_intent(Registry.intent(name))

  defp kind_intent({:ok, %{strategy: {TaskIntent, opts}} = intent}) do
    if is_binary(opts[:judge]) and to_string(Keyword.get(opts, :discovery, "deferred")) != "off",
      do: {:ok, intent, opts},
      else: {:error, :judge_not_consulted}
  end

  defp kind_intent(_result), do: {:error, :intent_unavailable}

  # The request's own agent partition: a sub-agent's judgment is stored
  # where only sub-agent requests read it.
  defp kind_generation(intent, opts, request) do
    agent = if kind_features(request)["agent"] == "subagent", do: :subagent, else: :main
    TaskIntent.evidence_generation(TaskIntent.generation(intent, opts), agent)
  end

  @doc false
  @spec claim_key(
          source :: String.t(),
          key_id :: term(),
          session :: String.t(),
          intent :: String.t(),
          generation :: String.t(),
          purpose :: String.t(),
          unit :: term()
        ) :: String.t()
  def claim_key(source, key_id, session, intent, generation, purpose, unit),
    do: Config.fingerprint({source, key_id, session, intent, generation, purpose, unit})

  @doc """
  A `kind` judgment's claim unit: one call per ask per carry lifetime, so a
  long agent loop on one ask is judged once, and again only once its label
  could no longer be used.
  """
  @spec kind_unit(ask_hash :: String.t(), at :: DateTime.t()) :: tuple()
  def kind_unit(ask_hash, at),
    do: {ask_hash, div(DateTime.to_unix(at, :millisecond), TaskIntent.carry_ttl_ms())}

  @doc "Queue browser-requested offline work with its initiating persisted session and disclosure authority."
  @spec request(caller :: Ixway.Accounts.Scope.t(), id :: String.t(), name :: String.t()) ::
          {:ok, Oban.Job.t()} | {:error, :forbidden}
  def request(caller, id, name) do
    Repo.transact(fn ->
      Access.lock!()
      actor = Commands.actor(caller)

      with %RequestRecord{} = request <- Repo.get(RequestRecord, id),
           :ok <- offline_authorized(actor, request),
           {:ok, _, _} <- configuration(name),
           {:ok, job} <-
             new(%{
               "request_id" => id,
               "intent" => name,
               "source" => "offline",
               "authority" => actor
             })
             |> Oban.insert(),
           do: {:ok, job},
           else: (_ -> {:error, :forbidden})
    end)
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: args, inserted_at: inserted_at, attempted_at: attempted_at}) do
    source = Map.get(args, "source", "live")

    # Historical unbound offline jobs cannot prove which human authorized
    # them. Automatic live scheduling is a separate bounded system path.
    unless source == "offline" and is_nil(args["authority"]) do
      evaluate(args["request_id"], args["intent"],
        source: source,
        strategy: args["strategy"],
        generation: args["generation"],
        authority: args["authority"],
        queued_at: inserted_at,
        attempted_at: attempted_at
      )
    end

    :ok
  end

  @doc "Explicit offline reevaluation by default. It records evidence but cannot warm live routing."
  @spec evaluate(String.t(), String.t(), keyword()) :: {:ok, [Judgment.t()]} | {:error, atom()}
  def evaluate(id, name, options \\ [])

  def evaluate(id, name, options) do
    if Keyword.get(options, :strategy) == "task_intent",
      do: evaluate_kind(id, name, options),
      else: evaluate_system_one(id, name, options)
  end

  # Live only: an offline `kind` reevaluation is not offered (no report
  # reads one), and a live one is scheduled only by `maybe_schedule/1`.
  defp evaluate_kind(id, name, options) do
    with false <- Repo.in_transaction?(),
         "live" <- Keyword.get(options, :source, "live"),
         {:ok, intent, opts} <- kind_configuration(name),
         {:ok, profile} <- Config.fetch(opts[:judge]),
         true <- profile["enabled"] and Config.allowed?(profile, intent.residency),
         %RequestRecord{} = request <- Repo.get(RequestRecord, id),
         true <- request.session_source in ~w(metadata client_header) and not internal?(request),
         false <- Eligibility.private_request?(request.id),
         generation = kind_generation(intent, opts, request),
         true <-
           request.routing_decision["intent"] == name and options[:generation] == generation and
             kind_features(request)["evidence_generation"] == generation,
         {:ok, _key} <- active_key(request, nil) do
      scope = %{
        targets: [],
        tasks: TaskIntent.judgeable_tasks(opts),
        threshold: Keyword.get(opts, :threshold, 0.9) * 1.0,
        generation: generation,
        source: "live",
        timing: job_timings(request, options),
        intent_revision: intent_revision(intent),
        authority: nil,
        deployment_authority: nil
      }

      {:ok,
       completed(evaluate_one(request, intent, [profile: opts[:judge]], profile, scope, "kind"))}
    else
      _ -> {:error, :inactive_or_changed_policy}
    end
  end

  defp evaluate_system_one(id, name, options) do
    source = Keyword.get(options, :source, "offline")

    with false <- Repo.in_transaction?(),
         true <- source in ~w(live offline),
         {:ok, intent, opts} <- configuration(name),
         {:ok, profile} <- Config.fetch(opts[:profile]),
         true <- profile["enabled"] and Config.allowed?(profile, intent.residency),
         %RequestRecord{} = request <- Repo.get(RequestRecord, id),
         true <- request.session_source in ~w(metadata client_header) and not internal?(request),
         targets = targets(request, intent, source),
         true <- targets != [],
         generation = SystemOne.generation(intent, opts, profile, request.virtual_key_id, targets),
         true <- source == "offline" or live?(request, name, generation, options),
         :ok <- initiating_authority(options[:authority], request),
         {:ok, _key} <- active_key(request, options[:deployment_authority]) do
      purposes =
        case Keyword.get(opts, :purpose, "answer") do
          "combined" -> ~w(answer task)
          purpose -> [purpose]
        end

      scope = %{
        targets: targets,
        generation: generation,
        source: source,
        timing: job_timings(request, options),
        intent_revision: intent_revision(intent),
        authority: options[:authority],
        deployment_authority: options[:deployment_authority]
      }

      rows =
        Enum.flat_map(
          purposes,
          &completed(evaluate_one(request, intent, opts, profile, scope, &1))
        )

      {:ok, rows}
    else
      _ -> {:error, :inactive_or_changed_policy}
    end
  end

  defp job_timings(request, options) do
    queued = options[:queued_at]
    attempted = options[:attempted_at]

    %{
      "queue_wait_ms" => elapsed(queued, attempted),
      "settlement_delay_ms" => elapsed(request.completed_at, queued)
    }
  end

  defp elapsed(%DateTime{} = a, %DateTime{} = b), do: max(DateTime.diff(b, a, :millisecond), 0)
  defp elapsed(_, _), do: nil

  defp completed({:ok, row}), do: [row]
  defp completed(:already_claimed), do: []

  defp evaluate_one(
         request,
         intent,
         opts,
         profile,
         %{targets: targets, generation: generation, source: source} = scope,
         purpose
       ) do
    preparation_started = System.monotonic_time(:millisecond)
    projection = project(request, intent, opts, generation, source, purpose)
    ask_hash = projection_hash(projection, request)
    # One task call per ask/generation/age window, across requests and nodes.
    # Answers are judged once per settled response. Offline has a separate claim.
    unit =
      case purpose do
        "task" ->
          {ask_hash,
           div(DateTime.to_unix(request.requested_at, :millisecond), profile["max_age_ms"])}

        "kind" ->
          kind_unit(ask_hash, request.requested_at)

        _answer ->
          request.id
      end

    claim_key =
      claim_key(
        source,
        request.virtual_key_id,
        request.session_id,
        intent.name,
        generation,
        purpose,
        unit
      )

    attrs = %{
      claim_key: claim_key,
      campaign_id: opts[:campaign_id],
      timings: scope.timing,
      request_id: request.id,
      virtual_key_id: request.virtual_key_id,
      project_id: request.project_id,
      session_id: request.session_id,
      intent: intent.name,
      generation: generation,
      source: source,
      purpose: purpose,
      profile: opts[:profile],
      profile_revision: Config.fingerprint(profile),
      question_revision: Questions.revision(purpose),
      ask_hash: ask_hash,
      provider: profile["provider"],
      requested_model: profile["model"],
      source_requested_at: request.requested_at
    }

    with {:ok, claim} <- claim(attrs) do
      eligible = Admission.eligible(request, profile, ask_hash, source)
      projection = if eligible == :ok, do: projection, else: eligible
      execute(claim, projection, profile, targets, scope, preparation_started)
    end
  end

  defp project(request, _intent, _opts, _generation, _source, purpose)
       when purpose in ["task", "kind"],
       do: Projection.task(request.id)

  defp project(request, intent, opts, generation, source, "answer") do
    efficient = to_string(Keyword.get(opts, :efficient, :standard))

    cond do
      response_class(request) != efficient -> {:error, :not_efficient_response}
      latched?(request, intent, generation, source) -> {:error, :already_escalated}
      true -> Projection.answer(request.id)
    end
  end

  defp response_class(request) do
    Enum.find_value((request.routing_decision || %{})["candidate_states"] || [], fn state ->
      if state["backend"] == request.backend_id and state["model"] == request.resolved_model,
        do: state["capability_class"]
    end)
  end

  defp latched?(request, intent, generation, "live") do
    Repo.exists?(
      from j in Judgment,
        where: j.source == "live" and j.verdict == "escalate" and j.intent == ^intent.name,
        where:
          j.generation == ^generation and j.session_id == ^request.session_id and
            j.ask_hash == ^features(request)["ask_hash"]
    )
  end

  defp latched?(_request, _intent, _generation, _source), do: false

  @doc false
  @spec claim(map()) :: {:ok, Judgment.t()} | :already_claimed
  def claim(attrs) do
    row = struct!(Judgment, attrs)

    {:ok, inserted} =
      Repo.insert(row, on_conflict: :nothing, conflict_target: [:claim_key], returning: true)

    persisted = Repo.one!(from j in Judgment, where: j.claim_key == ^row.claim_key, select: j.id)
    if persisted == inserted.id, do: {:ok, inserted}, else: :already_claimed
  end

  defp execute(claim, projection, profile, targets, scope, preparation_started) do
    with {:ok, state} <- projection,
         {:ok, questions} <- questions(claim.purpose, targets, profile, scope),
         {:ok, key} <- admit_call(claim, scope) do
      input_hash = input_hash(claim.purpose, state, profile, targets, scope)

      context = %{
        key: key,
        project_id: claim.project_id,
        profile_revision: claim.profile_revision,
        profile: claim.profile,
        request_id: claim.request_id,
        judgment_id: claim.id,
        purpose: claim.purpose,
        input_hash: input_hash
      }

      context = Billing.capture(context, profile)

      preparation_ms = System.monotonic_time(:millisecond) - preparation_started
      started = DateTime.utc_now()
      clock = System.monotonic_time(:millisecond)
      result = Client.evaluate(profile, state, questions)
      latency = System.monotonic_time(:millisecond) - clock
      ledger_id = Billing.emit(context, profile, result, started)

      complete(
        claim,
        result_attrs(result, claim.purpose, profile, scope)
        |> Map.merge(%{
          input_hash: input_hash,
          timings:
            Map.merge(claim.timings, %{"preparation_ms" => preparation_ms, "judge_ms" => latency}),
          latency_ms: latency,
          judge_request_id: ledger_id
        })
        |> Map.merge(Admission.settled_reservation(result, profile))
      )
    else
      {:error, reason} -> complete(claim, %{verdict: "excluded", reason: reason_name(reason)})
    end
  end

  defp questions("kind", _targets, profile, scope),
    do: Questions.prepare("kind", scope.tasks, profile)

  defp questions(purpose, targets, profile, _scope),
    do: Questions.prepare(purpose, targets, profile)

  defp input_hash("kind", state, _profile, _targets, scope),
    do: Config.fingerprint({state, Questions.revision("kind"), scope.tasks})

  defp input_hash(purpose, state, profile, targets, _scope),
    do:
      Config.fingerprint(
        {state, Questions.revision(purpose), Cards.descriptions(profile, targets)}
      )

  defp result_attrs({:ok, response}, purpose, profile, scope) do
    {verdict, reason} = verdict(purpose, response, profile, scope)

    %{
      verdict: verdict,
      reason: reason,
      answers: response["answers"],
      usage: response["usage"],
      returned_model: response["model"],
      runtime_meta: response["runtime_meta"] || %{}
    }
  end

  defp result_attrs({:error, %{} = reason}, _purpose, _profile, _scope),
    do: %{verdict: "error", reason: Client.reason(reason), runtime_meta: %{"error" => reason}}

  defp result_attrs({:error, reason}, _purpose, _profile, _scope),
    do: %{verdict: "error", reason: reason_name(reason)}

  defp verdict("answer", response, profile, _scope),
    do: Policy.answer(response, profile["answer_threshold"])

  # Read once, here, against the profile's tasks and threshold: a nil reason
  # is an accepted label, which `State` carries for the session.
  defp verdict("kind", response, _profile, scope) do
    case Policy.kind(response["answers"], Enum.map(scope.tasks, & &1.name), scope.threshold) do
      {:label, _label, _p} -> {"ready", nil}
      {:other, _p} -> {"ready", "outside_tasks"}
      {:uncertain, reason, _p} -> {"ready", reason}
    end
  end

  defp verdict(_purpose, _response, _profile, _scope), do: {"ready", nil}

  defp complete(claim, attrs) do
    now = DateTime.utc_now()

    timings =
      Map.get(attrs, :timings, claim.timings)
      |> Map.put(
        "source_to_judgment_ms",
        max(DateTime.diff(now, claim.source_requested_at, :millisecond), 0)
      )

    changes = Map.merge(attrs, %{judged_at: now, updated_at: now, timings: timings})
    persisted_at = System.monotonic_time(:millisecond)

    {1, _} =
      Repo.update_all(from(j in Judgment, where: j.id == ^claim.id and j.verdict == "pending"),
        set: Map.to_list(changes)
      )

    row = Repo.get!(Judgment, claim.id)

    timings =
      Map.put(row.timings, "persistence_ms", System.monotonic_time(:millisecond) - persisted_at)

    {1, _} = Repo.update_all(from(j in Judgment, where: j.id == ^row.id), set: [timings: timings])
    row = %{row | timings: timings}
    State.publish(row)
    Telemetry.judgment(row)
    {:ok, row}
  end

  defp projection_hash({:ok, state}, _request),
    do: Config.fingerprint({Ask.ask_revision(), state["opening"], state["latest"]})

  defp projection_hash(_, request),
    do: features(request)["ask_hash"] || Config.fingerprint({:unavailable, request.id})

  defp features(request) do
    decision = request.routing_decision || %{}

    get_in(decision, ["feature_values", "system_one_observer", "replay", "feature_values"]) ||
      get_in(decision, ["strategy", "replay", "feature_values"]) || %{}
  end

  @doc "Resolves either a native System One intent or its separately configured observer."
  @spec configuration(String.t()) :: {:ok, map(), keyword()} | {:error, atom()}
  def configuration(name) do
    configured_intent(Registry.intent(name), name)
  end

  defp configured_intent(result, name) do
    case result do
      {:ok, %{strategy: {SystemOne, opts}} = intent} ->
        {:ok, intent, opts}

      {:ok, intent} ->
        campaign = Repo.one(from c in Campaign, where: c.intent == ^name and c.phase != "stopped")

        if campaign && Campaigns.current?(campaign) do
          {candidate, opts} = Observer.candidate(intent, campaign)
          {:ok, candidate, opts}
        else
          {:error, :inactive_campaign}
        end

      _ ->
        {:error, :intent_unavailable}
    end
  end

  defp current_intent(name) do
    Repo.query!("SELECT pg_advisory_xact_lock(81473, 1)")

    config =
      case Settings.current_values(["gateway.topology"])["gateway.topology"] do
        document when map_size(document) > 0 ->
          GatewayConfig.to_runtime!(document)

        _ ->
          GatewayConfig.configured()
      end

    case Enum.find(Keyword.get(config, :intents, []), &(&1.name == name)) do
      nil -> :error
      intent -> {:ok, Intent.from_config!(intent)}
    end
  end

  defp current_policy(%{purpose: "kind"} = claim, request, scope) do
    Repo.query!("SELECT pg_advisory_xact_lock(81473, 123)")

    with {:ok, intent} <- current_intent(claim.intent),
         {:ok, intent, opts} <- kind_intent({:ok, intent}),
         true <- opts[:judge] == claim.profile,
         true <- intent_revision(intent) == scope.intent_revision,
         {:ok, profile} <- Config.fetch_current(claim.profile),
         true <- profile["enabled"] and Config.allowed?(profile, intent.residency),
         true <- Config.fingerprint(profile) == claim.profile_revision,
         true <- kind_generation(intent, opts, request) == claim.generation,
         do: {:ok, profile},
         else: (_ -> {:error, :inactive_or_changed_policy})
  end

  defp current_policy(claim, request, scope) do
    Repo.query!("SELECT pg_advisory_xact_lock(81473, 123)")

    with {:ok, intent, opts} <- configured_intent(current_intent(claim.intent), claim.intent),
         true <- opts[:profile] == claim.profile,
         true <- intent_revision(intent) == scope.intent_revision,
         {:ok, profile} <- Config.fetch_current(claim.profile),
         true <- profile["enabled"] and Config.allowed?(profile, intent.residency),
         true <- Config.fingerprint(profile) == claim.profile_revision,
         true <-
           SystemOne.generation(intent, opts, profile, request.virtual_key_id, scope.targets) ==
             claim.generation,
         do: {:ok, profile},
         else: (_ -> {:error, :inactive_or_changed_policy})
  end

  defp intent_revision(intent) do
    intent
    |> Map.from_struct()
    |> Map.update!(:strategy, fn
      {module, opts} -> {module, Map.new(opts)}
      strategy -> strategy
    end)
    |> Config.fingerprint()
  end

  defp live?(request, name, generation, options),
    do:
      request.routing_decision["intent"] == name and options[:generation] == generation and
        features(request)["generation"] == generation

  defp targets(request, _intent, "live"),
    do:
      Enum.map(features(request)["targets"] || [], &%{backend: &1["backend"], model: &1["model"]})

  defp targets(_request, intent, "offline"), do: Fallback.primary_targets(intent)

  defp internal?(request),
    do: String.starts_with?(Map.get(request, :request_class) || "", "ixway_")

  defp initiating_authority(nil, _request), do: :ok
  defp initiating_authority(actor, request), do: offline_authorized(actor, request)

  defp offline_authorized(actor, request) do
    caller = Commands.actor_scope(actor)

    with true <- is_binary(request.project_id),
         :ok <- Access.authorize(caller, :operator_manage),
         :ok <- Access.authorize(caller, :query_read, request.project_id),
         :ok <- Access.authorize(caller, :people_read, request.project_id),
         :ok <- Access.authorize(caller, :content_read, request.project_id),
         do: :ok,
         else: (_ -> {:error, :authority_revoked})
  end

  defp active_key(
         %{virtual_key_id: nil, project_id: project},
         %Scope{actor_type: :system, role: "deployment_operator"} = trusted
       ) do
    if Access.allowed?(trusted, :maintenance_run, project),
      do: {:ok, nil},
      else: {:error, :inactive_key}
  end

  defp active_key(%{virtual_key_id: id, project_id: project}, _trusted) when is_binary(id) do
    case Keys.load_projection([id]) do
      {[{%Key{status: "active", role: nil, project_id: ^project} = key, true}], _started} ->
        if is_nil(key.authority_valid_until) or
             DateTime.after?(key.authority_valid_until, DateTime.utc_now()),
           do: {:ok, key},
           else: {:error, :inactive_key}

      _ ->
        {:error, :inactive_key}
    end
  end

  defp active_key(_request, _trusted), do: {:error, :inactive_key}

  # Authorization and the paid reservation commit together. Provider I/O runs
  # only afterwards; financial settlement of an accepted call remains allowed.
  defp admit_call(claim, scope) do
    Repo.transact(fn ->
      Access.lock!()
      request = Repo.get!(RequestRecord, claim.request_id)

      with :ok <- initiating_authority(scope.authority, request),
           {:ok, current_profile} <- current_policy(claim, request, scope),
           {:ok, key} <- active_key(request, scope.deployment_authority),
           :ok <- intent_authority(key, claim.intent),
           :ok <- budget(key),
           :ok <- Admission.reserve(claim, current_profile),
           do: {:ok, key}
    end)
  end

  defp budget(nil), do: :ok
  defp budget(key), do: Budget.check(key)
  defp intent_authority(nil, _intent), do: :ok
  defp intent_authority(%{allowed_intents: nil}, _intent), do: :ok

  defp intent_authority(%{allowed_intents: allowed}, intent),
    do: if(intent in allowed, do: :ok, else: {:error, :intent_not_allowed})

  defp reason_name(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_name(_), do: "evaluation_refused"
end
