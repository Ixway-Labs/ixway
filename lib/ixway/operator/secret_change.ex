defmodule Ixway.Operator.SecretChange do
  @moduledoc false
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "operator_secret_changes" do
    field :secret_name, :string
    field :purpose, :string
    field :action, :string
    field :source, :string
    field :correlation_id, :binary_id
    field :plan_id, :binary_id
    belongs_to :changed_by, Ixway.Accounts.User, type: :binary_id
    timestamps(updated_at: false, type: :utc_datetime)
  end

  @type t :: %__MODULE__{}
end
