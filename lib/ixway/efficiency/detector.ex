defmodule Ixway.Efficiency.Detector do
  @moduledoc """
  A source-independent, bounded analysis contract. Sources receive an authorized
  metadata snapshot; they cannot grant authority or change a user's disposition.
  No source in this contract sends content to an external service.
  """

  @callback candidates(snapshot :: map(), config :: map()) :: [map()]

  alias Ixway.Efficiency.{Method, Reader}

  @doc "Read one authorized bounded window and measure one type's rule (`:type_id`, replay by default)."
  @spec detect(Ixway.Query.Scope.t(), Ecto.UUID.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def detect(scope, project_id, opts \\ []) do
    with {:ok, snapshot} <- Reader.read(scope, project_id, opts) do
      method = Method.for_config(snapshot.config)
      {:ok, Map.put(snapshot, :candidates, method.candidates(snapshot, snapshot.config))}
    end
  end
end
