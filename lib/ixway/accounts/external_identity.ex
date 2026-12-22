defmodule Ixway.Accounts.ExternalIdentity do
  @moduledoc "Permanent issuer/subject/client binding; contact email never establishes membership."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "external_identities" do
    field :directory_id, :string
    field :issuer, :string
    field :subject, :string
    field :client_id, :string
    field :revision, :integer, default: 1
    field :status, :string, default: "active"
    belongs_to :user, Ixway.Accounts.User
    timestamps(type: :utc_datetime)
  end

  @type t :: %__MODULE__{}
end
