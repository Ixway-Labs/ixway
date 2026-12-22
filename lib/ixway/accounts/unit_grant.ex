defmodule Ixway.Accounts.UnitGrant do
  @moduledoc """
  An explicit read grant on one business unit (ADR-0215).

  It covers the unit and its descendants as resolved at read time, so a
  reorganization moves what a grant covers without rewriting grants. It scopes
  reads only and confers no Configure capability.
  """
  use Ecto.Schema
  import Ecto.Changeset
  @type t :: %__MODULE__{}
  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "account_unit_grants" do
    field :user_id, :binary_id
    field :org_unit_id, :binary_id
    field :expires_at, :utc_datetime
    field :granted_by_id, :binary_id
    timestamps(type: :utc_datetime)
  end

  @doc "Validates the user, business unit and optional future expiry for a unit grant."
  @spec changeset(grant :: t(), attrs :: map()) :: Ecto.Changeset.t(t())
  def changeset(grant, attrs) do
    grant
    |> cast(attrs, [:user_id, :org_unit_id, :expires_at, :granted_by_id])
    |> validate_required([:user_id, :org_unit_id])
    |> validate_change(:expires_at, fn :expires_at, at ->
      if DateTime.compare(at, DateTime.utc_now()) == :gt,
        do: [],
        else: [expires_at: "must be in the future"]
    end)
    |> unique_constraint([:user_id, :org_unit_id])
    |> foreign_key_constraint(:user_id)
    |> foreign_key_constraint(:org_unit_id)
  end
end
