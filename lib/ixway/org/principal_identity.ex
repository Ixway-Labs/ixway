defmodule Ixway.Org.PrincipalIdentity do
  @moduledoc """
  One way a principal shows up on the wire.

  `kind` names the claim — a virtual key id, Claude Code's `account_uuid`,
  an asserted user id, an application name, a device id — and `value` is the
  exact string the ledger records for it. `source` says who bound it:
  `manual` (an operator, in Settings or the admin API), `key_default` (the
  boot-time principal-per-key seed), `application_default` (its twin for
  application names), and the two importers this seam is designed for,
  `scim` and `naming_rule`, which write the same rows. A SCIM or CSV
  importer is not built; it would insert rows here with its own `source`
  and everything that reads the mapping would follow without change.

  A `(project_id, source_key_id, kind, value)` can be bound to one principal at a time.
  A nil source key is a project-wide reporting claim; an authenticated source
  key gives colliding client assertions separate namespaces. The indexes are
  partial on `valid_until IS NULL`. Releasing a claim retains its record and
  removes it from current reporting resolution; correcting a claim may
  reattribute history within its project. Reporting claims never establish
  authorization or change a stored request's project custody.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @kinds ~w(virtual_key account_uuid asserted_user application device)
  @sources ~w(manual key_default application_default scim naming_rule)

  @type t :: %__MODULE__{}

  schema "principal_identities" do
    field :principal_id, :binary_id
    field :project_id, :binary_id
    field :source_key_id, :binary_id
    field :kind, :string
    field :value, :string
    field :source, :string, default: "manual"
    field :valid_from, :utc_datetime_usec
    field :valid_until, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec)
  end

  @doc "The identity kinds, in display order."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc false
  @spec changeset(identity :: t(), attrs :: map()) :: Ecto.Changeset.t()
  def changeset(identity, attrs) do
    identity
    |> cast(attrs, [
      :principal_id,
      :project_id,
      :source_key_id,
      :kind,
      :value,
      :source,
      :valid_from,
      :valid_until
    ])
    |> validate_required([:principal_id, :project_id, :kind, :value, :source, :valid_from])
    |> validate_inclusion(:kind, @kinds)
    |> validate_inclusion(:source, @sources)
    |> validate_length(:value, min: 1, max: 255)
    |> validate_source_key()
    |> foreign_key_constraint(:principal_id)
    |> foreign_key_constraint(:principal_id, name: :principal_identities_principal_project_fkey)
    |> foreign_key_constraint(:source_key_id, name: :principal_identities_source_key_project_fkey)
    |> unique_constraint([:project_id, :kind, :value],
      name: :principal_identities_valid_project_claim_idx,
      error_key: :value,
      message: "is already claimed by another principal"
    )
    |> unique_constraint([:project_id, :source_key_id, :kind, :value],
      name: :principal_identities_valid_source_claim_idx,
      error_key: :value,
      message: "is already claimed by another principal"
    )
    |> check_constraint(:kind, name: :principal_identities_kind_check)
    |> check_constraint(:source, name: :principal_identities_source_check)
  end

  defp validate_source_key(changeset) do
    if get_field(changeset, :kind) == "virtual_key" and get_field(changeset, :source_key_id),
      do: add_error(changeset, :source_key_id, "virtual keys already identify their source"),
      else: changeset
  end
end
