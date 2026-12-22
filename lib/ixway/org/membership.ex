defmodule Ixway.Org.Membership do
  @moduledoc """
  A principal's place in the tree, effective-dated.

  `valid_from` / `valid_until` (nil while current) are what make history
  honest when someone moves: a spend bucket is placed in the unit in force at
  its hour, not the unit the person is in today. The database refuses two
  overlapping *primary* memberships for one principal
  (`memberships_one_primary_at_a_time`); secondary (dotted-line) memberships
  are representable but no reader uses them, so they cannot double-count.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "memberships" do
    field :project_id, :binary_id
    field :principal_id, :binary_id
    field :org_unit_id, :binary_id
    field :valid_from, :utc_datetime_usec
    field :valid_until, :utc_datetime_usec
    field :primary, :boolean, default: true

    timestamps(type: :utc_datetime_usec)
  end

  @doc false
  @spec changeset(membership :: t(), attrs :: map()) :: Ecto.Changeset.t()
  def changeset(membership, attrs) do
    membership
    |> cast(attrs, [:project_id, :principal_id, :org_unit_id, :valid_from, :valid_until, :primary])
    |> validate_required([:project_id, :principal_id, :org_unit_id, :valid_from])
    |> validate_interval()
    |> foreign_key_constraint(:principal_id)
    |> foreign_key_constraint(:org_unit_id)
    |> foreign_key_constraint(:principal_id, name: :memberships_principal_project_fkey)
    |> foreign_key_constraint(:org_unit_id, name: :memberships_unit_project_fkey)
    |> foreign_key_constraint(:project_id)
    |> exclusion_constraint(:org_unit_id,
      name: :memberships_one_primary_at_a_time,
      message: "overlaps another primary membership for this principal"
    )
  end

  defp validate_interval(changeset) do
    from = get_field(changeset, :valid_from)
    until = get_field(changeset, :valid_until)

    if from && until && DateTime.compare(until, from) != :gt do
      add_error(changeset, :valid_until, "must be after valid_from")
    else
      changeset
    end
  end

  @doc "Whether the membership is in force at `at`."
  @spec in_force?(t() | map(), DateTime.t()) :: boolean()
  def in_force?(%{valid_from: from, valid_until: until}, %DateTime{} = at) do
    DateTime.compare(at, from) != :lt and (is_nil(until) or DateTime.compare(at, until) == :lt)
  end
end
