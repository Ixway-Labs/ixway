defmodule Ixway.LocalInference.Grant do
  @moduledoc false
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "local_inference_grants" do
    belongs_to :key, Ixway.Gateway.Key, type: :binary_id
    belongs_to :project, Ixway.Execution.Project, type: :binary_id
    belongs_to :approved_by, Ixway.Accounts.User, type: :binary_id
    field :resource_key, :string
    field :resource_generation, :integer
    field :payload, :map
    field :expires_at, :utc_datetime_usec
    field :withdrawn_at, :utc_datetime_usec
    field :withdrawal_reason, :string
    timestamps(updated_at: false, type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}
end
