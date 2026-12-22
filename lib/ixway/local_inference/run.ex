defmodule Ixway.LocalInference.Run do
  @moduledoc "A frozen serving-trial plan and its durable, independently checked outcomes."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "local_inference_runs" do
    field :approved_by_id, :binary_id
    field :key_id, :binary_id
    field :project_id, :binary_id
    field :deployment_id, :binary_id
    field :resource_key, :string
    field :resource_generation, :integer
    field :actor, :map
    field :payload, :map
    field :state, :string, default: "proposed"
    field :outcomes, :map, default: %{}
    field :expires_at, :utc_datetime_usec
    field :started_at, :utc_datetime_usec
    field :completed_at, :utc_datetime_usec
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}
end

defmodule Ixway.LocalInference.Step do
  @moduledoc "One durably authorized trial send, joined to the normal gateway ledger after settlement."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "local_inference_steps" do
    field :run_id, :binary_id
    field :case_id, :string
    field :request_digest, :string
    field :state, :string, default: "prepared"
    field :gateway_request_id, :binary_id
    field :facts, :map, default: %{}
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @type t :: %__MODULE__{}
end
