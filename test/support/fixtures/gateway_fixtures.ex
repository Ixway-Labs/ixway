defmodule Ixway.GatewayFixtures do
  @moduledoc "Database fixtures for readers that never authenticate a request."

  alias Ixway.Gateway.{Key, Keys}
  alias Ixway.Repo

  @doc """
  Inserts a key with the normal custody and capture defaults inside the caller's sandbox.

  Publishing a rolled-back key to the node's authority snapshot leaks state
  across async tests. Use real issuance in a shared sandbox to test that path.
  """
  @spec stored_key!(attrs :: map()) :: Key.t()
  def stored_key!(attrs) do
    {changeset, _token} = Keys.prepare_key(attrs)
    Repo.insert!(changeset)
  end
end
