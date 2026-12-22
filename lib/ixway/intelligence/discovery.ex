defmodule Ixway.Intelligence.Discovery do
  @moduledoc """
  Lists models at the standalone operator's selected endpoint before a connection
  is saved. This explicit metadata request uses the same endpoint, vault-purpose
  rules and bounded provider model-list reader as serving configuration.
  """

  alias Ixway.{Access, ManagedPolicy}
  alias Ixway.Gateway.Backend
  alias Ixway.Intelligence.Connections
  alias Ixway.Operator.ModelDiscovery

  @doc "Lists models for an authorized operator's proposed connection."
  @spec run(scope :: Ixway.Accounts.Scope.t(), entry :: map()) ::
          {:ok, [String.t()]} | {:error, String.t()}
  def run(scope, entry) when is_map(entry) do
    with :ok <- authorize(scope),
         {:ok, backend} <- Connections.discovery_backend(entry),
         {:headers, _} = auth <- Backend.resolve_auth(backend),
         {:ok, ids} <- ModelDiscovery.discover_ids(backend, auth),
         :ok <- authorize(scope) do
      {:ok, Enum.reject(ids, &String.contains?(&1, ["\n", "\r", "\t"]))}
    else
      {:error, message} when is_binary(message) ->
        {:error, message}

      {:error, {:missing_credential, _, _}} ->
        {:error, "Select an available provider credential."}

      _ ->
        {:error,
         "Could not read the model list. Check the endpoint and credential, or enter a model ID."}
    end
  end

  defp authorize(scope) do
    with :ok <- ManagedPolicy.setting_write(Connections.setting()),
         :ok <- Access.authorize(scope, :configure_intelligence),
         :ok <- Access.authorize(scope, :configure_gateway) do
      :ok
    else
      _ -> {:error, "This account cannot inspect Intelligence connections."}
    end
  end
end
