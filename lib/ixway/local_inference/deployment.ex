defmodule Ixway.LocalInference.Deployment do
  @moduledoc "Immutable engine observation; review records acceptance without rewriting detected facts."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "local_inference_deployments" do
    field :backend, :string
    field :model, :string
    field :deployment_fingerprint, :string
    field :treatment_fingerprint, :string
    field :source_revision, :string
    field :facts, :map
    field :observed_at, :utc_datetime_usec
    field :reviewed_at, :utc_datetime_usec
    field :reviewed_by_id, :binary_id
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @type t :: %__MODULE__{}
end
