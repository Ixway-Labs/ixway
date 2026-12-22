defmodule Ixway.Efficiency.Issue do
  @moduledoc "A consolidated recommendation with independent review and custody-scoped examples (ADR-0203)."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  @type t :: %__MODULE__{}
  schema "efficiency_issues" do
    field :project_id, :binary_id
    field :type_id, :string
    field :recommendation_key, :string
    field :scope_kind, :string
    field :scope_subject_id, :binary_id
    field :review_state, :string
    field :review_revision, :integer, default: 0
    timestamps(type: :utc_datetime_usec)
  end
end
