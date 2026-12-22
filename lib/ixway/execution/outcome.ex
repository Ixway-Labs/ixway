defmodule Ixway.Execution.Outcome do
  @moduledoc "A named, rubric-scoped run outcome reported by an accountable source."

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "outcome_annotations" do
    belongs_to :project, Ixway.Execution.Project
    field :trace_id, :binary
    field :name, :string
    field :value_type, :string
    field :value_number, :decimal
    field :value_text, :string
    field :value_boolean, :boolean
    field :value_json, :map
    field :unit, :string
    field :eligible, :boolean
    field :source_kind, :string
    field :rubric_name, :string
    field :rubric_version, :string
    field :evidence_ref, :string
    field :observed_at, :utc_datetime_usec
    field :idempotency_key, :binary
    field :inserted_at, :utc_datetime_usec
  end

  @type t :: %__MODULE__{}
end
