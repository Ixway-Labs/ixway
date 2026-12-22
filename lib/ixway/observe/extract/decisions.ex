defmodule Ixway.Observe.Extract.Decisions do
  @moduledoc """
  Background hybrid extraction (ADR-0180). The existing backend owns prose;
  a System One connection owns categorical fields when it can answer, for the
  client keys the policy covers (`DecisionConfig.covers?/2`: every client key,
  or a listed few).

  Plans separate classification memo identities from ordinary labels, per
  generation (`DecisionConfig.generation/1`: the connection and the epoch), so
  a scope or key change keeps earlier answers and a retry discards them. A durable claim
  fences each paid call across retries and nodes; timeouts and abandoned claims
  never dispatch again. Limits and declared-cost reservations are shared with
  the connection's other System One work. Credentials and state stay out of rows.
  """
  import Ecto.Query
  alias Ixway.{Access, Repo}
  alias Ixway.Gateway.{Budget, Key, Keys}
  alias Ixway.Observe.{Agent, Message, RequestRecord, Session}
  alias Ixway.Observe.Extract.{DecisionConfig, DecisionQuestions, Digest}
  alias Ixway.Operator.Settings
  alias Ixway.Routing.Intelligence.{Admission, Billing, Client, Config, Judgment}

  @setting "extract.decisions"
  @doc "Names the policy controlling hybrid classification."
  @spec setting() :: String.t()
  def setting, do: @setting

  @doc "Returns a revisioned plan for covered turns and sessions with an eligible profile, or nil."
  @spec plan(kind :: String.t(), id :: String.t() | nil, digest :: String.t()) :: map() | nil
  def plan(kind, id, digest) when kind in ~w(turn session) and is_binary(id) do
    policy = Settings.value!(@setting)

    with true <- policy["enabled"],
         {:ok, context} <- context(kind, id),
         true <- DecisionConfig.covers?(policy, context.session.virtual_key_id),
         {:ok, profile} <- Config.fetch(policy["profile"]),
         true <- profile["enabled"],
         :ok <- eligible(context, profile) do
      revision =
        Config.fingerprint(
          {"extraction-hybrid@1", DecisionConfig.generation(policy), profile,
           questions_revision(kind)}
        )

      hash = Digest.hash(digest)

      %{
        kind: kind,
        context: context,
        policy: policy,
        profile: profile,
        revision: revision,
        profile_revision: Config.fingerprint(profile),
        source_hash: hash,
        memo_hash:
          Digest.hash(Config.fingerprint({revision, context.session.virtual_key_id, hash}))
      }
    else
      _ -> nil
    end
  end

  def plan(_kind, _id, _digest), do: nil

  @doc "Binds memoized labels to the decision plan when one applies."
  @spec memo_hash(digest :: String.t(), plan :: map() | nil) :: binary()
  def memo_hash(digest, nil), do: Digest.hash(digest)
  def memo_hash(_digest, plan), do: plan.memo_hash

  @doc "Applies available decisions after rechecking authority and reports which answers changed the label."
  @spec classify(raw :: map(), state :: String.t(), plan :: map() | nil, authorize :: function()) ::
          {:ok, map(), map()} | {:error, term()}
  def classify(raw, _state, nil, _authorize), do: {:ok, raw, %{}}

  def classify(raw, state, plan, authorize) do
    with :ok <- authorize.() do
      row = evaluate(state, plan, authorize)
      answers = if row.verdict == "ready", do: row.answers, else: %{}
      {label, applied} = apply_answers(raw, answers, plan.kind)

      metadata = %{
        "revision" => plan.revision,
        "profile" => plan.policy["profile"],
        "profile_revision" => plan.profile_revision,
        "question_revision" => questions_revision(plan.kind),
        "judgment_id" => row.id,
        "ledger_request_id" => row.judge_request_id,
        "requested_model" => row.requested_model,
        "returned_model" => row.returned_model,
        "status" => row.verdict,
        "reason" => row.reason,
        "answers" => row.answers,
        "usage" => row.usage,
        "applied_axes" => applied,
        "fallback_axes" => Map.keys(fields(plan.kind)) -- applied,
        "latency_ms" => row.latency_ms
      }

      {:ok, label, metadata}
    end
  end

  defp evaluate(state, plan, authorize) do
    attrs = claim_attrs(state, plan)
    claim = struct!(Judgment, attrs)

    {:ok, inserted} =
      Repo.insert(claim, on_conflict: :nothing, conflict_target: [:claim_key], returning: true)

    row = Repo.get_by!(Judgment, claim_key: attrs.claim_key)

    if row.id == inserted.id do
      execute(row, state, plan, authorize)
    else
      row
    end
  end

  defp claim_attrs(state, plan) do
    request = plan.context.request

    %{
      claim_key: Config.fingerprint({"extraction", plan.memo_hash}),
      request_id: request.id,
      virtual_key_id: request.virtual_key_id,
      project_id: request.project_id,
      session_id: request.session_id,
      intent: "extraction",
      generation: plan.revision,
      source: "extraction",
      purpose: "extraction_" <> plan.kind,
      profile: plan.policy["profile"],
      profile_revision: plan.profile_revision,
      question_revision: questions_revision(plan.kind),
      ask_hash: Base.encode16(plan.source_hash, case: :lower),
      input_hash: Config.fingerprint(state),
      provider: plan.profile["provider"],
      requested_model: plan.profile["model"],
      source_requested_at: request.requested_at
    }
  end

  defp execute(row, state, plan, authorize) do
    questions = DecisionQuestions.questions(plan.kind, DecisionQuestions.default())

    with true <-
           byte_size(
             Jason.encode!(%{
               "state" => state,
               "model" => plan.profile["model"],
               "questions" => questions
             })
           ) <= plan.profile["max_request_bytes"],
         # ReqLLM resolves even inline models against the packaged catalog. A
         # short inference deadline must not repeatedly kill its first load.
         :ok <- LLMDB.Catalog.ensure_loaded(),
         {:ok, key} <- admit(row, plan, authorize) do
      billing =
        Billing.capture(
          %{
            key: key,
            project_id: row.project_id,
            profile: row.profile,
            profile_revision: row.profile_revision,
            request_id: row.request_id,
            judgment_id: row.id,
            purpose: row.purpose,
            input_hash: row.input_hash
          },
          plan.profile
        )

      started = DateTime.utc_now()
      clock = System.monotonic_time(:millisecond)
      result = attempt(plan.profile, state, questions)
      ledger = Billing.emit(billing, plan.profile, result, started)
      attrs = result_attrs(result)

      finish(
        row,
        Map.merge(attrs, Admission.settled_reservation(result, plan.profile))
        |> Map.merge(%{
          judge_request_id: ledger,
          latency_ms: System.monotonic_time(:millisecond) - clock
        })
      )
    else
      false -> finish(row, %{verdict: "excluded", reason: "request_too_large"})
      {:error, reason} -> finish(row, %{verdict: "excluded", reason: safe_reason(reason)})
    end
  end

  defp admit(row, plan, authorize) do
    Repo.transact(fn ->
      Access.lock!()
      Repo.query!("SELECT pg_advisory_xact_lock(29092026, hashtext($1))", [@setting])

      with :ok <- authorize.(),
           policy <- Settings.current_values([@setting])[@setting],
           true <- current_generation?(policy, plan.policy),
           {:ok, profile} <- Config.fetch_current(row.profile),
           true <- profile["enabled"] and Config.fingerprint(profile) == plan.profile_revision,
           {:ok, current} <- context(plan.kind, source_id(plan)),
           true <- DecisionConfig.covers?(policy, current.session.virtual_key_id),
           :ok <- eligible(current, profile),
           {:ok, key} <- active_key(current),
           :ok <- Budget.check(key),
           :ok <- sampled(plan, profile),
           :ok <- Admission.reserve(row, profile),
           do: {:ok, key},
           else: (
             {:error, reason} -> {:error, reason}
             _ -> {:error, :inactive_or_restricted}
           )
    end)
  end

  # The policy in force still takes classification, in the round the plan was
  # made for. Scope and keys are re-checked against the source itself.
  defp current_generation?(policy, planned),
    do:
      policy["enabled"] == true and
        DecisionConfig.generation(policy) == DecisionConfig.generation(planned)

  defp source_id(%{kind: "turn", context: %{turn_id: id}}), do: id
  defp source_id(%{context: %{session: session}}), do: session.id

  defp sampled(plan, profile) do
    <<bucket::unsigned-32, _::binary>> = :crypto.hash(:sha256, plan.memo_hash)
    if bucket / 4_294_967_296 < profile["sample_rate"], do: :ok, else: {:error, :sampled_out}
  end

  defp attempt(profile, state, questions) do
    task =
      Task.Supervisor.async_nolink(
        Ixway.Agents.Supervisor.TaskSupervisor,
        fn -> Client.evaluate(profile, state, questions) end
      )

    case Task.yield(task, profile["timeout_ms"]) do
      {:ok, result} ->
        result

      {:exit, _} ->
        {:error, :client_failure}

      nil ->
        Task.shutdown(task, :brutal_kill)
        {:error, :timeout}
    end
  end

  defp result_attrs({:ok, response}),
    do: %{
      verdict: "ready",
      answers: response["answers"],
      usage: response["usage"],
      returned_model: response["model"]
    }

  defp result_attrs({:error, reason}), do: %{verdict: "error", reason: safe_reason(reason)}
  defp safe_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp safe_reason(_), do: "evaluation_refused"

  defp finish(row, attrs) do
    Repo.update_all(from(j in Judgment, where: j.id == ^row.id),
      set:
        Map.to_list(
          Map.merge(attrs, %{judged_at: DateTime.utc_now(), updated_at: DateTime.utc_now()})
        )
    )

    Repo.get!(Judgment, row.id)
  end

  defp apply_answers(raw, answers, kind) do
    Enum.reduce(fields(kind), {raw, []}, fn {axis, field}, {label, applied} ->
      case answers[axis] do
        %{"choice" => choice} when choice != "__insufficient__" ->
          {Map.put(label, field, choice), [axis | applied]}

        _ ->
          {label, applied}
      end
    end)
  end

  defp fields("turn"), do: %{"activity" => "activity", "domain" => "domain"}

  defp fields("session"),
    do: %{
      "activity" => "primary_activity",
      "domain" => "primary_domain",
      "archetype" => "archetype",
      "outcome" => "outcome"
    }

  defp questions_revision(kind),
    do:
      Config.fingerprint(
        {"extraction-questions@1",
         DecisionQuestions.revision_material(kind, DecisionQuestions.default())}
      )

  defp context("turn", id) do
    case Repo.one(
           from m in Message,
             join: a in Agent,
             on: a.id == m.agent_id,
             join: s in Session,
             on: s.id == a.session_id,
             join: r in RequestRecord,
             on: r.id == m.first_request_id,
             where: m.id == ^id and m.turn_boundary,
             select: {s, r}
         ) do
      {session, request} -> {:ok, %{session: session, request: request, turn_id: id}}
      nil -> {:error, :source_missing}
    end
  end

  defp context("session", id) do
    with %Session{} = session <- Repo.get(Session, id),
         %RequestRecord{} = request <-
           Repo.one(
             from r in RequestRecord,
               where: r.derived_session_id == ^id,
               order_by: [asc: r.requested_at, asc: r.id],
               limit: 1
           ),
         do: {:ok, %{session: session, request: request}},
         else: (_ -> {:error, :source_missing})
  end

  defp eligible(
         %{session: %{virtual_key_id: key_id, project_scope_state: "verified"}} = context,
         profile
       )
       when is_binary(key_id) do
    session = context.session

    mixed =
      Repo.exists?(
        from r in RequestRecord,
          where: r.derived_session_id == ^session.id,
          where: is_nil(r.virtual_key_id) or r.virtual_key_id != ^key_id
      )

    local_only =
      Repo.exists?(
        from r in RequestRecord,
          where: r.derived_session_id == ^session.id,
          where: fragment("? #>> '{constraints,residency}' = 'local_only'", r.routing_decision)
      )

    with false <- mixed,
         true <- context.request.virtual_key_id == key_id,
         true <- Config.allowed?(profile, if(local_only, do: "local_only", else: nil)),
         {:ok, _key} <- active_key(context),
         do: :ok,
         else: (_ -> {:error, :restricted_source})
  end

  defp eligible(_context, _profile), do: {:error, :restricted_source}

  # Never takes the authority lock itself. `plan/3` is provisional and also
  # runs inside long read-only transactions (the session anchor audit), where
  # the lock would be held until that transaction ends; `admit/3` re-checks
  # this key with the lock already held.
  defp active_key(%{session: session}) do
    case Keys.load_projection([session.virtual_key_id], lock: false) do
      {[{%Key{status: "active", role: nil, project_id: project} = key, true}], _}
      when project == session.project_id ->
        if is_nil(key.authority_valid_until) or
             DateTime.after?(key.authority_valid_until, DateTime.utc_now()),
           do: {:ok, key},
           else: {:error, :inactive_key}

      _ ->
        {:error, :inactive_key}
    end
  end
end
