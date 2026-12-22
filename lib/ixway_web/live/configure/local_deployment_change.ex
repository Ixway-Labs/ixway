defmodule IxwayWeb.Configure.LocalDeploymentChange do
  @moduledoc "A small observation reference reviewed with the Providers page's atomic draft."
  @behaviour IxwayWeb.Configure.ReviewObject
  alias Ixway.LocalInference.Deployments
  alias IxwayWeb.Plugs.Gateway
  alias IxwayWeb.ProviderManagerComponent

  @doc "Builds a review item referencing the observed local deployment."
  @spec change(map()) :: map()
  def change(observation) do
    %{
      key: "local-deployment:" <> observation.backend <> "/" <> observation.model,
      object: __MODULE__,
      payload: %{id: observation.id, backend: observation.backend, model: observation.model},
      revision: Deployments.fingerprint(observation)
    }
  end

  @impl true
  def review_entry(%{payload: payload}) do
    %{
      label: "Deployment observation for " <> payload.model,
      scope: "Owner",
      before: "Unreviewed observation",
      after: "Reviewed observation",
      consequences: [
        "No inference or automatic routing is enabled. Unknown engine facts stay unknown.",
        "Changed deployment or gateway treatment requires new evidence; History Restore cannot renew a task grant."
      ]
    }
  end

  @impl true
  def commit(scope, %{payload: %{id: id}, revision: expected}) do
    result = Deployments.review(scope, id, expected, Gateway.revision())

    if match?({:ok, _}, result) do
      Ixway.Commands.after_commit(fn ->
        Phoenix.LiveView.send_update(ProviderManagerComponent,
          id: "backend-management",
          local_observation_changed: true
        )
      end)
    end

    result
  end
end
