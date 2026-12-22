defmodule Ixway.Accounts.AccessGrant do
  @moduledoc "An explicit, versioned project grant, independent of reporting membership."
  use Ecto.Schema

  @type t :: %__MODULE__{}
  import Ecto.Changeset
  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "account_access_grants" do
    field :user_id, :binary_id
    field :project_id, :binary_id
    field :role, :string, default: "member"
    field :people_read, :boolean, default: false
    field :content_read, :boolean, default: false
    field :export_aggregate, :boolean, default: false
    field :export_content, :boolean, default: false
    field :expires_at, :utc_datetime
    field :lock_version, :integer, default: 1
    timestamps(type: :utc_datetime)
  end

  @doc "Validates a user’s explicit role and disclosure rights on one project."
  @spec changeset(grant :: t(), attrs :: map()) :: Ecto.Changeset.t(t())
  def changeset(grant, attrs) do
    grant
    |> cast(attrs, [
      :user_id,
      :project_id,
      :role,
      :people_read,
      :content_read,
      :export_aggregate,
      :export_content,
      :expires_at
    ])
    |> validate_required([:user_id, :project_id, :role])
    |> validate_inclusion(:role, ~w(project_admin analyst member))
    |> unique_constraint([:user_id, :project_id])
    |> foreign_key_constraint(:user_id)
    |> foreign_key_constraint(:project_id)
  end
end
