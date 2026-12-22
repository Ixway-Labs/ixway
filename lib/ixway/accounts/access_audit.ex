defmodule Ixway.Accounts.AccessAudit do
  @moduledoc "Secret-free authority change and sensitive action audit."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "account_access_audits" do
    field :actor_type, :string
    field :actor_id, :binary_id
    field :action, :string
    field :resource_id, :string
    field :outcome, :string
    field :access_version, :integer
    field :metadata, :map, default: %{}
    field :event_version, :integer, default: 1
    field :correlation_id, :binary_id
    field :resource_type, :string
    field :occurred_at, :utc_datetime_usec
    timestamps(type: :utc_datetime, updated_at: false)
  end

  @type t :: %__MODULE__{}
end
