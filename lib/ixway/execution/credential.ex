defmodule Ixway.Execution.Credential do
  @moduledoc "A hashed, project-scoped telemetry credential with no model-spend authority."

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @scopes ~w(traces annotations)

  @type t :: %__MODULE__{}

  schema "telemetry_credentials" do
    belongs_to :project, Ixway.Execution.Project
    belongs_to :owner_user, Ixway.Accounts.User
    belongs_to :service_custodian_user, Ixway.Accounts.User
    field :custody_kind, :string, default: "legacy"
    field :credential_version, :integer, default: 1, read_after_writes: true
    field :expires_at, :utc_datetime
    belongs_to :issued_by_user, Ixway.Accounts.User
    field :name, :string
    field :token_hash, :binary
    field :status, :string, default: "active"
    field :scopes, {:array, :string}, default: @scopes

    timestamps(type: :utc_datetime_usec)
  end

  @doc false
  @spec changeset(credential :: t(), attrs :: map()) :: Ecto.Changeset.t(t())
  def changeset(credential, attrs) do
    credential
    |> cast(attrs, [
      :project_id,
      :name,
      :status,
      :scopes,
      :owner_user_id,
      :service_custodian_user_id,
      :custody_kind,
      :expires_at,
      :issued_by_user_id
    ])
    |> validate_required([:project_id, :name])
    |> validate_length(:name, max: 120)
    |> validate_inclusion(:status, ~w(active revoked))
    |> irrevocable_status()
    |> validate_subset(:scopes, @scopes)
    |> foreign_key_constraint(:project_id)
    |> foreign_key_constraint(:owner_user_id)
    |> foreign_key_constraint(:service_custodian_user_id)
    |> foreign_key_constraint(:issued_by_user_id)
    |> validate_inclusion(:custody_kind, ~w(legacy personal service system))
    |> immutable_authority()
    |> unique_constraint([:project_id, :name])
    |> unique_constraint(:token_hash)
  end

  defp immutable_authority(%Ecto.Changeset{data: %{id: nil}} = changeset), do: changeset

  defp immutable_authority(changeset) do
    Enum.reduce(
      [:project_id, :owner_user_id, :custody_kind, :issued_by_user_id],
      changeset,
      fn field, acc ->
        if Ecto.Changeset.changed?(acc, field),
          do: Ecto.Changeset.add_error(acc, field, "cannot change after issuance"),
          else: acc
      end
    )
  end

  defp irrevocable_status(%Ecto.Changeset{data: %{status: "revoked"}} = changeset) do
    if get_field(changeset, :status) == "revoked",
      do: changeset,
      else: add_error(changeset, :status, "cannot reactivate a revoked credential")
  end

  defp irrevocable_status(changeset), do: changeset
end
