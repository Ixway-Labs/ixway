defmodule Ixway.LocalInference.Runs do
  @moduledoc """
  Administrative lifecycle for bounded serving trials. A proposed plan performs
  no inference. Checked approval and an explicit start precede work; each send
  has a durable one-use step and the gateway still enforces physical custody.
  Trial results cannot become a production grant by changing a model class.
  """
  import Ecto.Query
  alias Ixway.{Access, Commands, Repo}
  alias Ixway.Gateway.{Backend, Key, Keys, Registry}
  alias Ixway.Gateway.Qualification.{Authority, Contract, Identity, Work}

  alias Ixway.LocalInference.{
    Control,
    Deployment,
    Deployments,
    Helper,
    Resource,
    Run,
    Runner,
    Step
  }

  @doc "Records a time-limited plan for a reviewed deployment without dispatching requests."
  @spec propose(term(), String.t(), map(), binary()) :: tuple()
  def propose(scope, deployment_id, params, gateway_revision) do
    issued = System.monotonic_time(:millisecond)

    result =
      transaction(scope, fn ->
        Repo.query!("SELECT pg_advisory_xact_lock(109004)")

        active =
          Repo.exists?(
            from r in Run,
              where:
                r.state in ["proposed", "approved", "running"] and
                  r.expires_at > ^DateTime.utc_now()
          )

        if active, do: Repo.rollback(:trial_already_pending)
        deployment = Repo.get(Deployment, deployment_id)

        if is_nil(deployment) or is_nil(deployment.reviewed_at),
          do: Repo.rollback(:reviewed_observation_required)

        require_ok!(Deployments.current(deployment, gateway_revision))
        {:ok, backend} = Registry.backend(deployment.backend)
        resource = leased_resource!(backend)
        plan = plan!(backend, deployment, resource, params, gateway_revision)
        now = DateTime.utc_now()
        expires = DateTime.add(now, plan["max_seconds"], :second)

        {:ok, key, _discarded_token} =
          Keys.create_key_system(%{
            name: "local-trial-" <> Ecto.UUID.generate(),
            status: "qualified",
            role: "qualification",
            expires_at: DateTime.truncate(expires, :second),
            raw_capture: true,
            issued_by_user_id: scope.user.id
          })

        run =
          Repo.insert!(%Run{
            approved_by_id: scope.user.id,
            key_id: key.id,
            project_id: key.project_id,
            deployment_id: deployment.id,
            resource_key: resource.key,
            resource_generation: resource.generation,
            actor: Commands.actor(scope),
            payload: plan,
            state: "proposed",
            expires_at: expires
          })

        {run, resource.boot_id}
      end)

    case result do
      {:ok, {run, boot}} ->
        case Authority.register_issued(run.id, boot, issued + run.payload["max_seconds"] * 1000) do
          :ok -> {:ok, run}
          error -> error
        end

      error ->
        error
    end
  end

  @doc "Identifies the exact plan presented for approval."
  @spec fingerprint(map()) :: String.t()
  def fingerprint(run),
    do:
      Contract.digest(
        Map.take(run, [:id, :payload, :state, :expires_at, :resource_generation, :deployment_id])
      )

  @doc "Approves a current proposal only when its fingerprint still matches the owner’s review."
  @spec approve(term(), String.t(), String.t(), binary()) :: tuple()
  def approve(scope, id, expected, revision) do
    transaction(scope, fn ->
      run = locked!(id)

      if run.state != "proposed" or fingerprint(run) != expected,
        do: Repo.rollback(:stale_revision)

      require_ok!(current(run, revision))
      Repo.update!(Ecto.Changeset.change(run, state: "approved"))
    end)
  end

  @doc "Moves an approved, current trial into the running state and refreshes admission after commit."
  @spec start(term(), String.t()) :: tuple()
  def start(scope, id) do
    result =
      transaction(scope, fn ->
        run = locked!(id)
        if run.state != "approved", do: Repo.rollback(:trial_not_approved)
        require_ok!(current(run))
        Repo.update!(Ecto.Changeset.change(run, state: "running", started_at: DateTime.utc_now()))
      end)

    case result do
      {:ok, run} ->
        Commands.after_commit(fn ->
          Keys.refresh_key(run.key_id)
          Authority.refresh()
        end)

      _ ->
        :ok
    end

    result
  end

  @doc "Revokes the trial key and cancels an unfinished trial."
  @spec cancel(term(), String.t()) :: tuple()
  def cancel(scope, id) do
    result =
      transaction(scope, fn ->
        run = locked!(id)

        if run.state in ["completed", "incomplete", "cancelled"],
          do: Repo.rollback(:trial_finished)

        revoke_trial_key!(run)

        Repo.update!(
          Ecto.Changeset.change(run, state: "cancelled", completed_at: DateTime.utc_now())
        )
      end)

    case result do
      {:ok, run} ->
        Commands.after_commit(fn ->
          Authority.withdraw(run.id)
          Authority.refresh()
        end)

      _ ->
        :ok
    end

    result
  end

  @doc "Retires only an unchanged proposal; an approved or started trial is never discarded."
  @spec discard_proposal(term(), String.t(), String.t()) :: tuple()
  def discard_proposal(scope, id, expected) do
    result =
      transaction(scope, fn ->
        run = Repo.one(from r in Run, where: r.id == ^id, lock: "FOR UPDATE")

        if is_struct(run, Run) and run.state == "proposed" and fingerprint(run) == expected and
             run.approved_by_id == scope.user.id do
          revoke_trial_key!(run)

          Repo.update!(
            Ecto.Changeset.change(run, state: "cancelled", completed_at: DateTime.utc_now())
          )
        else
          :unchanged
        end
      end)

    case result do
      {:ok, %Run{} = run} ->
        Commands.after_commit(fn ->
          Authority.withdraw(run.id)
          Authority.refresh()
        end)

      _ ->
        :ok
    end

    result
  end

  @doc "Checks a case request against the running trial and publishes its prepared step before dispatch."
  @spec authorize_step(String.t(), String.t(), map()) :: tuple()
  def authorize_step(id, case_id, body) do
    result =
      Repo.transaction(fn -> authorize_step_locked(id, case_id, body) end)

    case result do
      {:ok, step} ->
        with :ok <- Authority.refresh_sync(), do: {:ok, step}

      error ->
        error
    end
  end

  defp authorize_step_locked(id, case_id, body) do
    Access.lock!()
    run = locked!(id)
    require_ok!(authorized(run))
    require_ok!(current(run))

    if run.state != "running" or case_id not in Helper.cases(run.payload["split"]) or
         not Helper.allowed?(case_id, body, run.payload["model"]),
       do: Repo.rollback(:trial_request_not_granted)

    count =
      Repo.aggregate(
        from(s in Step, where: s.run_id == ^id and s.case_id == ^case_id),
        :count
      )

    if count >= 2, do: Repo.rollback(:trial_turn_budget)
    pending = Repo.exists?(from s in Step, where: s.run_id == ^id and s.state == "prepared")
    if pending, do: Repo.rollback(:trial_work_unresolved)

    Repo.insert!(%Step{
      run_id: id,
      case_id: case_id,
      request_digest: Contract.request_digest(body)
    })
  end

  @doc "Verifies that the trial’s pinned deployment and treatment remain current."
  @spec current(map(), binary() | nil) :: :ok | {:error, atom()}
  def current(run, revision \\ nil) do
    revision = revision || Base.decode16!(run.payload["gateway_code"], case: :lower)

    with true <- DateTime.compare(DateTime.utc_now(), run.expires_at) == :lt,
         true <- run.payload["workflow_revision"] == Helper.revision(),
         true <- run.payload["harness_revision"] == Runner.revision(),
         {:ok, backend} <- Registry.backend(run.payload["backend"]),
         true <-
           Identity.deployment(backend, run.payload["model"]) ==
             run.payload["deployment_fingerprint"],
         true <-
           Identity.treatment(:openai_chat, revision) == run.payload["treatment_fingerprint"],
         {:ok, resource} <- Authority.resource(run.resource_key),
         true <- resource.generation == run.resource_generation do
      :ok
    else
      _ -> {:error, :trial_dependencies_unavailable}
    end
  end

  @doc "Rechecks standalone owner authority for the actor recorded on the trial."
  @spec authorized(map()) :: :ok | {:error, atom()}
  def authorized(run), do: Control.owner(Commands.actor_scope(run.actor))

  @doc "Records the request identifier and observed facts for a prepared step."
  @spec complete_step(String.t(), String.t() | nil, map()) :: tuple()
  def complete_step(id, request_id, facts) do
    Repo.transaction(fn ->
      step = Repo.get!(Step, id)
      if step.state != "prepared", do: Repo.rollback(:trial_step_finished)

      Repo.update!(
        Ecto.Changeset.change(step,
          state: "recorded",
          gateway_request_id: request_id,
          facts: facts
        )
      )
    end)
  end

  @doc "Stores the final trial outcomes and revokes the key for a completed or incomplete run."
  @spec finish(String.t(), String.t(), map()) :: tuple()
  def finish(id, state, outcomes) when state in ["completed", "incomplete"] do
    result =
      Repo.transaction(fn ->
        run = locked!(id)
        if run.state != "running", do: Repo.rollback(:trial_finished)
        revoke_trial_key!(run)

        Repo.update!(
          Ecto.Changeset.change(run,
            state: state,
            outcomes: outcomes,
            completed_at: DateTime.utc_now()
          )
        )
      end)

    Authority.withdraw(id)
    Authority.refresh()
    result
  end

  @doc "Returns bounded lists of unexpired authorized runs and their prepared steps."
  @spec active() :: {[map()], [map()]}
  def active do
    runs =
      Repo.all(
        from r in Run,
          where: r.state == "running" and r.expires_at > ^DateTime.utc_now(),
          limit: 129
      )

    if length(runs) > 128, do: Repo.rollback(:trial_capacity)
    runs = Enum.filter(runs, &(authorized(&1) == :ok))
    ids = Enum.map(runs, & &1.id)

    steps =
      Repo.all(from s in Step, where: s.run_id in ^ids and s.state == "prepared", limit: 129)

    if length(steps) > 128, do: Repo.rollback(:trial_step_capacity)
    {runs, steps}
  end

  defp revoke_trial_key!(run) do
    key = Repo.get!(Key, run.key_id)

    case Keys.revoke_key_system(key.name) do
      {:ok, _} -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp transaction(scope, fun) do
    Repo.transaction(fn ->
      Access.lock!()
      require_ok!(Control.owner(scope))
      fun.()
    end)
  end

  defp require_ok!(:ok), do: :ok
  defp require_ok!({:error, reason}), do: Repo.rollback(reason)

  defp locked!(id) do
    case Repo.one(from r in Run, where: r.id == ^id, lock: "FOR UPDATE") do
      nil -> Repo.rollback(:not_found)
      run -> run
    end
  end

  defp leased_resource!(backend) do
    unless Backend.local?(backend) and Work.native_backend?(backend) and
             backend.dialect == :openai_chat and Work.protected?(backend),
           do: Repo.rollback(:native_local_resource_required)

    case Repo.get(Resource, Backend.capacity_key(backend)) do
      %{state: "leased", boot_id: boot} = resource ->
        if boot == Authority.boot_id(), do: resource, else: Repo.rollback(:resource_not_qualified)

      _ ->
        Repo.rollback(:resource_not_qualified)
    end
  end

  defp validate_plan!(params, seconds) do
    unless params["split"] in ["development", "confirmation"] and is_integer(seconds) and
             seconds in 1..300 and
             params["retain_artifacts"] == true and
             params["assurance_basis"] == "immutable_deployment" and
             is_binary(params["assurance_ref"]) and byte_size(params["assurance_ref"]) in 1..512,
           do: Repo.rollback(:trial_plan_required)
  end

  defp plan!(backend, deployment, resource, params, revision) do
    split = params["split"]
    seconds = params["max_seconds"] || 240

    validate_plan!(params, seconds)

    unless is_integer(resource.payload["max_output_tokens"]) and
             resource.payload["max_output_tokens"] >= 256 and
             is_integer(resource.payload["context_tokens"]) and
             resource.payload["context_tokens"] >= 4096,
           do: Repo.rollback(:trial_envelope_too_small)

    %{
      "contract" => 1,
      "split" => split,
      "max_seconds" => seconds,
      "max_requests" => 4,
      "per_task_seconds" => 120,
      "max_output_tokens" => 256,
      "workflow_revision" => Helper.revision(),
      "harness_revision" => Runner.revision(),
      "backend" => backend.id,
      "model" => deployment.model,
      "deployment_fingerprint" => Identity.deployment(backend, deployment.model),
      "treatment_fingerprint" => Identity.treatment(:openai_chat, revision),
      "gateway_code" => Base.encode16(revision, case: :lower),
      "protocol_headers_fingerprint" =>
        Contract.digest(
          Enum.sort([
            {"accept", "application/json"},
            {"content-type", "application/json"},
            {"accept-encoding", "identity"}
          ])
        ),
      "assurance_basis" => "immutable_deployment",
      "assurance_ref" => params["assurance_ref"],
      "retention" => "prompts_and_artifacts",
      "residency" => "local_only",
      "subject" => "local_model_trial"
    }
  end
end
