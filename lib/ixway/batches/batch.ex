defmodule Ixway.Batches.Batch do
  @moduledoc "Metadata and encrypted credential for a durable, key-owned inference batch."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "inference_batches" do
    field :key_id, Ecto.UUID
    field :idempotency_key, :string
    field :name, :string
    field :digest, :string
    field :execution, :map, default: %{}
    field :native_config, :binary, redact: true
    field :credential, :binary, redact: true
    field :expires_at, :utc_datetime
    field :cancelled_at, :utc_datetime
    field :queue_policy, :map, default: %{}
    field :collection_key, :string
    field :collect_until, :utc_datetime_usec
    field :released_at, :utc_datetime_usec
    field :paused_at, :utc_datetime_usec
    field :dispatch_now_at, :utc_datetime_usec
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}
end
