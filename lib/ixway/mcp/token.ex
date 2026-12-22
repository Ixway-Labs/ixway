defmodule Ixway.MCP.Token do
  @moduledoc """
  A persisted personal MCP token (ADR-0281 decision 3).

  A personal token stores its immutable hash. OAuth stores the consumed
  authorization's hash in that slot and keeps a separate rotating access hash.
  `revision` fences revocation and saved plans. OAuth refresh keeps the grant
  stable and advances its own generation. Use `Ixway.MCP.Tokens` for checked
  changes and safe metadata.
  """
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "mcp_tokens" do
    field :user_id, :binary_id
    field :name, :string
    field :token_hash, :binary, redact: true
    field :scopes, {:array, :string}, default: []
    field :project_ids, {:array, :binary_id}, default: []
    field :all_projects, :boolean, default: false
    field :status, :string, default: "active"
    field :expires_at, :utc_datetime
    field :revision, :integer, default: 1
    field :last_used_at, :utc_datetime
    field :revoked_at, :utc_datetime
    field :oauth_client_id, :string
    field :oauth_resource, :string
    field :oauth_access_hash, :binary, redact: true
    field :oauth_access_expires_at, :utc_datetime
    field :oauth_generation, :integer, redact: true
    timestamps(type: :utc_datetime)
  end
end
