defmodule IxwayWeb.ReviewObjectFixture do
  @moduledoc """
  A test-only `IxwayWeb.Configure.ReviewObject`: an object change whose
  commit re-checks authority, fences on a revision, and writes one row so a
  rolled-back review is observable.

  The payload is `%{name: String.t(), revision: integer()}`; the stored row's
  current revision lives in `:persistent_term` under `{__MODULE__, name}`.
  """

  @behaviour IxwayWeb.Configure.ReviewObject

  alias Ixway.Operator.Setting
  alias Ixway.Repo

  @doc "The row a committed change writes, keyed by the change's name."
  @spec row_key(name :: String.t()) :: String.t()
  def row_key(name), do: "test.review_object." <> name

  @doc "Moves the revision a change must have been staged against."
  @spec put_revision(name :: String.t(), revision :: integer()) :: :ok
  def put_revision(name, revision), do: :persistent_term.put({__MODULE__, name}, revision)

  @impl true
  def review_entry(%{payload: payload}) do
    %{
      label: "Object " <> payload.name,
      scope: "Instance",
      before: "none",
      after: payload.name,
      consequences: ["Writes one test row."]
    }
  end

  @impl true
  def commit(scope, %{payload: payload, revision: revision}) do
    cond do
      Ixway.Access.authorize(scope, :configure_privacy) != :ok ->
        {:error, :forbidden}

      revision != :persistent_term.get({__MODULE__, payload.name}, 0) ->
        {:error, :stale_revision}

      true ->
        Repo.insert(%Setting{key: row_key(payload.name), value: %{"value" => payload.name}})
    end
  end
end
