defmodule IxwayWeb.Configure.CodexKeyChange do
  @moduledoc "Key issuance from a ChatGPT connection, committed through Configure's review."
  @behaviour IxwayWeb.Configure.ReviewObject

  alias Ixway.Admin
  alias Ixway.Commands

  @doc "Stages key issuance for review under the requested display name."
  @spec change(name :: String.t()) :: map()
  def change(name),
    do: %{key: "codex:new-key", object: __MODULE__, payload: %{name: name}}

  @impl true
  def review_entry(%{payload: %{name: name}}) do
    %{
      label: "Create client key",
      scope: "Credentials",
      before: "No key",
      after: name,
      consequences: [
        "The token is shown once after saving, and selected in the connection form.",
        "Connect the account to apply its allowed keys. Edit budgets and routing defaults in Access."
      ]
    }
  end

  @impl true
  def commit(scope, %{payload: %{name: name}}) do
    # Checked issuance rechecks current credential authority. The unique name
    # constraint also refuses replay of a carried draft after it has saved.
    with {:ok, key, token} <- Admin.create_key(scope, %{name: name, status: "active"}) do
      recipient = self()
      Commands.after_commit(fn -> send(recipient, {:codex_key_minted, key, token}) end)
      {:ok, key}
    end
  end
end
