defmodule Ixway.MCP.CredentialEntry do
  @moduledoc """
  A single-use page where a person pastes a provider key that their harness
  asked for (ADR-0281 decision 6).

  The row holds a hash of the URL's random part, the secret name the key
  will be stored under, and the holder. It never holds the key.
  """
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "mcp_credential_entries" do
    belongs_to :user, Ixway.Accounts.User
    belongs_to :token, Ixway.MCP.Token
    field :entry_hash, :binary, redact: true
    field :secret_name, :string
    field :purpose, :string
    field :label, :string
    field :expires_at, :utc_datetime
    field :consumed_at, :utc_datetime
    field :revoked_at, :utc_datetime
    timestamps(type: :utc_datetime)
  end
end
