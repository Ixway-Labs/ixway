defmodule Ixway.Operator.Operation do
  @moduledoc "Durable, allowlisted instance-administration operation schema."
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "operator_operations" do
    field :kind, :string
    field :lock_key, :string
    field :status, :string, default: "queued"
    field :params, :map, default: %{}
    field :result, :map
    field :error_code, :string
    field :started_at, :utc_datetime
    field :finished_at, :utc_datetime
    belongs_to :requested_by, Ixway.Accounts.User, type: :binary_id
    timestamps(type: :utc_datetime)
  end

  @type t :: %__MODULE__{}

  @doc "Validates the fields used to persist an administration job and its progress."
  @spec changeset(operation :: t(), attrs :: map()) :: Ecto.Changeset.t(t())
  def changeset(operation, attrs) do
    operation
    |> cast(attrs, [
      :kind,
      :lock_key,
      :status,
      :params,
      :result,
      :error_code,
      :started_at,
      :finished_at,
      :requested_by_id
    ])
    |> validate_required([:kind, :lock_key, :status, :params])
    |> validate_inclusion(:status, ~w(queued running succeeded failed cancelled))
    |> unique_constraint(:lock_key, name: :operator_operations_one_active_per_lock)
  end
end
