defmodule Ixway.LocalInference.Deployments do
  @moduledoc """
  Owner-only, read-only engine inspection and checked observation review.
  Capturing an observation never installs a model, runs inference or creates a
  task grant. Re-reviewing a historical observation cannot restore its serving
  authority. Current boot/resource/grant authority is independently required.
  """
  import Ecto.Query
  alias Ixway.{Access, Repo}
  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.Gateway.Qualification.{Authority, Contract, Identity}
  alias Ixway.LocalInference.{Control, Deployment}
  alias Ixway.Operator.{GatewayConfig, ModelDiscovery}

  @doc "Records discovery facts for a served local model together with its deployment and treatment fingerprints."
  @spec capture(term(), String.t(), String.t(), binary()) :: tuple()
  def capture(scope, backend_id, model, revision) do
    with :ok <- Control.owner(scope),
         {:ok, backend} <- Registry.backend(backend_id),
         true <- Backend.local?(backend) and Backend.serves?(backend, model),
         {:ok, facts} <- ModelDiscovery.deployment_facts(backend, model) do
      Repo.insert(
        struct(Deployment,
          backend: backend.id,
          model: model,
          deployment_fingerprint: Identity.deployment(backend, model),
          treatment_fingerprint: Identity.treatment(backend.dialect, revision),
          source_revision: GatewayConfig.current_with_metadata().revision,
          facts: facts,
          observed_at: DateTime.utc_now()
        )
      )
    else
      false -> {:error, :local_deployment_required}
      :error -> {:error, :deployment_unavailable}
      error -> error
    end
  end

  @doc "Marks an unchanged, current observation as reviewed by the installation owner."
  @spec review(term(), String.t(), String.t(), binary()) :: tuple()
  def review(scope, id, expected, revision) do
    Repo.transaction(fn ->
      Access.lock!()

      with :ok <- Control.owner(scope),
           {:ok, id} <- Ecto.UUID.cast(id),
           %Deployment{reviewed_at: nil} = observation <-
             Repo.one(from d in Deployment, where: d.id == ^id, lock: "FOR UPDATE"),
           true <- fingerprint(observation) == expected,
           :ok <- current(observation, revision) do
        Repo.update!(
          Ecto.Changeset.change(observation,
            reviewed_at: DateTime.utc_now(),
            reviewed_by_id: scope.user.id
          )
        )
      else
        {:error, reason} -> Repo.rollback(reason)
        _ -> Repo.rollback(:stale_revision)
      end
    end)
  end

  @doc "Identifies the observation an owner is being asked to review."
  @spec fingerprint(map()) :: String.t()
  def fingerprint(observation),
    do:
      Contract.digest(
        Map.take(
          observation,
          [
            :id,
            :deployment_fingerprint,
            :treatment_fingerprint,
            :source_revision,
            :facts,
            :observed_at,
            :reviewed_at
          ]
        )
      )

  @doc "Checks the model, deployment, gateway treatment and source revision against the observation."
  @spec current(map(), binary()) :: :ok | {:error, atom()}
  def current(observation, revision) do
    with {:ok, backend} <- Registry.backend(observation.backend),
         true <- Backend.serves?(backend, observation.model),
         true <-
           Identity.deployment(backend, observation.model) == observation.deployment_fingerprint,
         true <-
           Identity.treatment(backend.dialect, revision) == observation.treatment_fingerprint,
         true <- GatewayConfig.current_with_metadata().revision == observation.source_revision do
      :ok
    else
      _ -> {:error, :deployment_changed}
    end
  end

  @doc "Lists the most recent observation per backend and model for the current owner."
  @spec latest(term(), binary()) :: map()
  def latest(scope, revision) do
    if Control.owner(scope) == :ok do
      Repo.all(
        from d in Deployment,
          distinct: [d.backend, d.model],
          order_by: [d.backend, d.model, desc: d.inserted_at],
          limit: 128
      )
      |> Map.new(fn observation ->
        {{observation.backend, observation.model}, summary(observation, revision)}
      end)
    else
      %{}
    end
  end

  @doc "Classifies an observation by drift, age and review state."
  @spec summary(map(), binary()) :: map()
  def summary(observation, revision) do
    age = DateTime.diff(DateTime.utc_now(), observation.observed_at, :second)

    state =
      cond do
        current(observation, revision) != :ok -> :drifted
        age < 0 or age > 30 -> :stale
        is_nil(observation.reviewed_at) -> :unreviewed
        true -> :current
      end

    %{
      id: observation.id,
      state: state,
      facts: observation.facts,
      observed_at: observation.observed_at,
      reviewed_at: observation.reviewed_at,
      source_revision: observation.source_revision,
      deployment_fingerprint: observation.deployment_fingerprint,
      treatment_fingerprint: observation.treatment_fingerprint,
      node: Atom.to_string(node()),
      boot: Authority.boot_id(),
      admission_contract: Authority.admission_contract(),
      serving:
        if(current(observation, revision) == :ok,
          do: "Matching local revision",
          else: "Pending or changed revision"
        )
    }
  end
end
