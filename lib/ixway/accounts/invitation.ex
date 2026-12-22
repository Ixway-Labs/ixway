defmodule Ixway.Accounts.Invitation do
  @moduledoc "A hashed, expiring, single-use admission invitation."
  use Ecto.Schema
  import Ecto.Changeset
  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "account_invitations" do
    field :email, :string
    field :token_hash, :binary, redact: true
    field :inviter_id, :binary_id
    field :project_id, :binary_id
    field :role, :string, default: "member"
    field :grants, :map, default: %{}
    field :expires_at, :utc_datetime
    field :accepted_at, :utc_datetime
    field :revoked_at, :utc_datetime
    timestamps(type: :utc_datetime)
  end

  @type t :: %__MODULE__{}

  @doc "Validates the invitee, single-use token hash, issuer and requested access for a new invitation."
  @spec changeset(invitation :: t(), attrs :: map()) :: Ecto.Changeset.t(t())
  def changeset(invitation, attrs) do
    invitation
    |> cast(attrs, [:email, :token_hash, :inviter_id, :project_id, :role, :grants, :expires_at])
    |> validate_required([:email, :token_hash, :inviter_id, :role, :expires_at])
    |> validate_format(:email, ~r/^[^@,;\s]+@[^@,;\s]+$/)
    |> validate_length(:email, max: 160)
    |> validate_inclusion(
      :role,
      ~w(owner operator project_admin analyst member finance leader security_admin)
    )
    |> validate_project_role()
    |> foreign_key_constraint(:inviter_id)
    |> foreign_key_constraint(:project_id)
    |> unique_constraint(:token_hash)
  end

  defp validate_project_role(changeset) do
    if get_field(changeset, :project_id) &&
         get_field(changeset, :role) in ~w(owner operator finance leader security_admin),
       do: add_error(changeset, :role, "requires an organization invitation without a project"),
       else: changeset
  end
end
