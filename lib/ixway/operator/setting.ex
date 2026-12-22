defmodule Ixway.Operator.Setting do
  @moduledoc false
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:key, :string, autogenerate: false}

  schema "operator_settings" do
    field :value, :map
    belongs_to :updated_by, Ixway.Accounts.User, type: :binary_id
    timestamps(type: :utc_datetime)
  end

  @type t :: %__MODULE__{}

  @doc "Checks the setting key and value and records the optional editor ID."
  @spec changeset(setting :: t(), attrs :: map()) :: Ecto.Changeset.t(t())
  def changeset(setting, attrs) do
    setting
    |> cast(attrs, [:key, :value, :updated_by_id])
    |> validate_required([:key, :value])
  end
end
