defmodule Ixway.Execution.Feedback do
  @moduledoc "Append-only human, application, or evaluator feedback for a run or span."

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "app_feedback" do
    belongs_to :project, Ixway.Execution.Project
    field :trace_id, :binary
    field :span_id, :binary
    field :name, :string
    field :score, :decimal
    field :label, :string
    field :comment, :string
    field :source_kind, :string
    field :rubric_version, :string
    field :observed_at, :utc_datetime_usec
    field :idempotency_key, :binary
    field :inserted_at, :utc_datetime_usec
  end

  @type t :: %__MODULE__{}
end
