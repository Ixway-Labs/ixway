defmodule Ixway.Batches.Item do
  @moduledoc "Lifecycle and encrypted work/result storage for one durable batch request."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "inference_batch_items" do
    field :batch_id, Ecto.UUID
    field :custom_id, :string
    field :requested_model, :string
    field :position, :integer
    field :state, :string, default: "pending"
    field :payload, :binary, redact: true
    field :result, :binary, redact: true
    field :error, :string
    field :job_id, :integer
    field :scheduled_at, :utc_datetime
    field :schedule, :map
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}
end
