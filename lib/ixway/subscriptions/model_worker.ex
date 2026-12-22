defmodule Ixway.Subscriptions.ModelWorker do
  @moduledoc """
  Background model-list refresh for subscriptions that follow all models.
  Oban coordinates per-connection jobs; only connection IDs enter job arguments.
  Complete successful lists replace the enabled IDs. Errors and partial lists
  preserve the last configuration. The checked writer fences connection and
  credential identity after I/O and preserves explicit selection and quality.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [period: 60, fields: [:worker, :args]]

  alias Ixway.Gateway.{Registry, Subscription}
  alias Ixway.Operator.{Connections, ModelDiscovery}

  @impl true
  def perform(%Oban.Job{args: %{"backend" => id}}) do
    with {:ok, %{subscription: %{"model_selection" => "all", "paused" => false}} = backend} <-
           Registry.backend(id),
         identity = Subscription.identity(backend),
         {:ok, models} <- ModelDiscovery.discover_ids(backend) do
      Connections.refresh_subscription_models(backend, models, identity)
    end

    :ok
  end

  def perform(_) do
    for %{subscription: %{"model_selection" => "all", "paused" => false}} = backend <-
          Registry.backends(),
        do: %{"backend" => backend.id} |> new() |> Oban.insert()

    :ok
  end
end
