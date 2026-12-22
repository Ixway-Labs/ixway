defmodule Ixway.Execution.Trace do
  @moduledoc "One application-reported run, distinct from an ixway reconstructed session."

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "app_traces" do
    belongs_to :project, Ixway.Execution.Project
    belongs_to :application, Ixway.Execution.App
    field :trace_id, :binary
    field :root_span_id, :binary
    field :name, :string
    field :environment, :string
    field :release, :string
    field :workflow_name, :string
    field :workflow_version, :string
    field :conversation_id, :string
    field :experiment_name, :string
    field :experiment_variant, :string
    field :cohort, :string
    field :path_fingerprint, :binary
    field :path_revision, :binary
    field :started_at, :utc_datetime_usec
    field :ended_at, :utc_datetime_usec
    field :status_code, :integer
    field :span_count, :integer, default: 0
    field :sampled, :boolean, default: true
    field :detail_sampled, :boolean, default: true
    field :content_sampled, :boolean, default: false
    field :sampling_reason, :string, default: "full"

    timestamps(type: :utc_datetime_usec)
  end
end
